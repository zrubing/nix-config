# Hermes Agent：jojo 的 CLI + 常驻 gateway（Telegram 等）。
#
# 为什么是 home 模块而不是系统服务：hermes 的会话/凭据/技能都在 `~/.hermes`，
# 它要和 dsh / multica / pi 共用同一个 `jojo` 身份与 home（`~/.codex`、`~/.pi`
# 的运行时也在这里）。系统级跑一个专用用户反而意味着同一台机器两套凭据、两套
# 状态。作为 user service 还顺带拿到三件事：随 linger 开机自启、`systemctl --user`
# 直接管、日志进用户 journal（不再需要 /var/log 的 0700 目录 + polkit 规则）。
#
# 凭据：统一走 sops 模板 `~/.config/hermes.env`（0400）——
#   OPENAI_BASE_URL / OPENAI_API_KEY  = relay 网关（与 dsh 的 deepseek-relay 同一个
#                                       端点、同一把 RELAY_API_KEY，hermes 侧用它的
#                                       "custom" provider 读这两个标准变量）；
#   DSH_MCP_TOKEN                     = dsh-mcp-btwy 端点令牌（dsh-mcp 模块同一份
#                                       clan var）。
#
# 模型与 MCP 配置：`~/.hermes/config.yaml` 是 hermes 的运行时状态（它会写回），
# 不能用 home.file 托管。所以由一个 oneshot user service 在 sops 渲染之后做幂等
# merge（`hermes-config.service`），gateway 排在它后面启动。这样 config 里的
# base_url / token 永远来自解密后的 env，不进 nix store，也不会被 activation 的
# 顺序问题漏掉（home.activation 早于 sops-nix.service，见 dsh 模块的同款注释）。
{
  config,
  lib,
  pkgs,
  inputs,
  namespace,
  ...
}:
let
  cfg = config.${namespace}.modules.hermes;
  system = pkgs.stdenv.hostPlatform.system;

  # 上游 gateway 的进度气泡只渲染 tool.started；MCP 的 tool.progress（长调用内部进度）
  # 在聊天里被直接丢掉。补丁把每条工具行按 tool_call_id 归属：同一调用内的进度更新
  # 改写那一行，多个并发调用各占一行，仍是一条可编辑气泡（drain 自带 1.5s 合流限速）。
  # 只改 gateway/run_turn_progress.py；上游升级时按 0.23.0 重新生成补丁。
  #
  # 第二个补丁补另一个洞：`dsh_run_prompt(wait=false)` 一返回，承载 progressToken 的
  # 那个 tools/call 就结束了，之后没有任何请求挂着——DSH 继续干活，却没有通道把进度
  # 送回来。gateway/dsh_watch.py 接手：短轮询 dsh_wait_session（它本身就是一次带
  # progressToken 的调用）驱动一条可编辑气泡，会话 turn/end 时用 deliver_wake 把最终
  # 文本注入会话；完成消息本身是一次推送，不依赖模型再问一次。
  #
  # 批量调用还有一层，2026-12-14 定位：模型的 `tool_call` 桥把多个工具打进一次调用时，
  # dispatch_connector_batch 逐条走 model_tools.handle_function_call，而那条路径不发
  # 任何进度回调——网关只看得到 wrapper `tool_call`，看不到内层的
  # dsh_continue_session。于是补丁里 dsh_watch 同时拆开 `calls[]`：按内层条目的
  # sessionId 起 watcher、按 `wait` 决定要不要 wake，tool.completed 再从批量结果
  # `{results:[...]}` 里认领 `status: "started"` 的条目（dsh_run_prompt 的 sessionId
  # 只在那里出现）。没有这一步时，批量里的 continue 完全没有气泡：实测该机器最近
  # 400 条助手消息里 67 次走桥、0 次直接调用 dsh_*，46 次 continue 只留下 4 个 watcher。
  #
  # 气泡属于**会话**而不是某一次调用，所以两条路径都要接：
  #   * `wait=false` 的调用在返回后按结果里的 sessionId 起 watcher（run_prompt 只有那时
  #     才知道 id），完成时推 wake；
  #   * `dsh_continue_session` 省略 `wait`（默认）时整个回合都跑在工具调用里面，网关
  #     除了 tool.started 一行什么都看不到——在 tool.started 就按参数里的 sessionId 起
  #     watcher，只更新气泡不推 wake（最终文本已经由调用本身交给模型了）。
  # 同一会话的消息 id 记在 runner 上：下一轮续跑改写同一条气泡，而不是把上一轮的
  # 「✅ DSH 完成」留在聊天里当最后一句。
  hermesBase = inputs.llm-agents.packages.${system}.hermes-agent;
  hermesPackage = hermesBase.override {
    hermes-agent-unwrapped = hermesBase.unwrapped.overrideAttrs (old: {
      postPatch = (old.postPatch or "") + ''
        patch -p1 < ${./patches/hermes-progress-lines.patch}
        patch -p1 < ${./patches/hermes-dsh-watch.patch}
        patch -p1 < ${./patches/hermes-dsh-handoff.patch}
        cp ${./dsh_handoff.py} gateway/dsh_handoff.py
        PYTHONPATH="$PWD:$PWD/plugins/platforms/telegram" \
          ${pkgs.python3.withPackages (ps: [ ps.python-telegram-bot ])}/bin/python -B ${./test_dsh_handoff.py}
      '';
    });
  };

  # hsyvy/dreaming-memory 的 Hermes memory provider：把每次会话写成 transcript，agent
  # 用 mem_write 记 notes，离线 dream pass 按 transcript 校验 notes 并维护 wiki + 短
  # index。插件目录只读放 store，通过 ~/.hermes/plugins/dreaming 软链加载；它自己的
  # 数据全部写 ~/.hermes/dreaming/，不会碰内置 MEMORY.md/USER.md。
  # 固定用 marketplace 审核过的 commit（v0.2.0）；它要求 Hermes >= 0.23.1。
  dreamingSource = pkgs.fetchFromGitHub {
    owner = "hsyvy";
    repo = "dreaming-memory";
    rev = "72387f60c47ea741e32cae265aa1d24c02bd1c48";
    hash = "sha256-zhtAl/RIaJ4GXYoQJth9vWxixOq8kDkrV+EMMYGrSN0=";
  };

  # 模型清单的单一事实源：与 dsh 的 llm-pi-ai、pi 的 models.json 同一个
  # modules/home/llm-routes/routes.nix（同一个 relay 端点、同一把 RELAY_API_KEY）。
  # 这里只取共用端点/key 的两条路由；要加别的路由（opencode-free 等）就加进这个
  # 列表，provider 条目与可选模型自动跟随。
  llmRoutes = import ../llm-routes/routes.nix { inherit lib; };
  routes = [
    llmRoutes.deepseekRelay
    llmRoutes.relay
  ];

  # cfg.model 写作 `<route>/<model-id>`。求值期校验：route 和 model 都必须在
  # routes 清单里，写错直接报错，而不是运行期 404/401。
  modelParts = lib.splitString "/" cfg.model;
  providerName = builtins.head modelParts;
  modelId = lib.concatStringsSep "/" (builtins.tail modelParts);
  selectedRoute = lib.findFirst (r: r.name == providerName)
    (throw "hermes: model '${cfg.model}' 的 provider '${providerName}' 不在 llm-routes 里；可用：${lib.concatStringsSep ", " (map (r: r.name) routes)}")
    routes;
  selectedModel = lib.findFirst (m: m.id == modelId)
    (throw "hermes: ${providerName} 下没有模型 '${modelId}'；可用：${lib.concatStringsSep ", " (map (m: m.id) selectedRoute.models)}")
    selectedRoute.models;

  # hermes-config 与漂移检测共用同一组环境：两边必须渲染出同一份期望值，
  # 否则 --check 会把自己那点配置差异报成 drift。
  configEnv = [
    "HERMES_HOME=%h/.hermes"
    # 求值期已校验过的默认路由/模型（selectedRoute/selectedModel 在这里被
    # 强制求值，写错会在 build 阶段报错而不是运行期 404）。
    "HERMES_PROVIDER=${selectedRoute.name}"
    "HERMES_MODEL=${selectedModel.id}"
  ];

  # gpt-6.3-astra 已从共享 relay route 的 models 移出（dsh 把它改挂 catalog 路由
  # openai，避免选择器出现同名两条；见 llm-routes/routes.nix）。hermes 的自定义
  # provider 仍需要它在清单里：运行期 `/model` 才能选到，context_length 也才有
  # 真值。只加到 hermes 的 provider 条目，不动共享 route —— 否则 dsh 的 relay
  # 路由会再出现一条 chat 协议的 astra。元数据复用 relayModelMeta（与 codex /
  # compaction 同源）。
  extraModels = {
    relay = lib.optional (llmRoutes.relayModelMeta ? "gpt-6.3-astra") (
      let
        m = llmRoutes.relayModelMeta."gpt-6.3-astra";
      in
      {
        id = "gpt-6.3-astra";
        inherit (m) contextWindow maxTokens;
      }
    );
  };

  # Hermes 的 custom_providers 条目（name/base_url/key_env/models）。base_url 由
  # merge 时统一填入 DEEPSEEK_RELAY_BASE_URL（sops 值，不能进 store）；models 的
  # 元数据取 llm-routes 已校验过的 contextWindow/maxTokens，Hermes 用它显示上下文
  # 与容量，而不是回落到默认值或现场探测。
  providerEntries = map (r: {
    name = r.name;
    base_url = "";
    key_env = r.apiKeyEnv;
    models = map (m: {
      id = m.id;
      context_length = m.contextWindow;
      max_tokens = m.maxTokens;
    }) (r.models ++ (extraModels.${r.name} or [ ]));
  }) routes;
  providersFile = pkgs.writeText "hermes-custom-providers.json" (builtins.toJSON providerEntries);

  # 压缩阈值：hermes 的 compression.model_thresholds 只吃比率（值替换全局
  # threshold，触发点 = ratio × 模型窗口），绝对值声明在 routes.nix 的模型元数据
  # 里，与 dsh 的 compaction-basic 共用同一份事实源 —— 否则「astra 压到 250k」
  # 会变成两个仓库两处手改。
  compactionThresholdsFile = pkgs.writeText "hermes-compaction-thresholds.json"
    (builtins.toJSON llmRoutes.compactionRatios);

  # 交互式 CLI 与 gateway 共用：source 一次解密后的 env 再 exec 原二进制。
  # env 文件缺席时不报错（首轮 activation 前 `hermes --version` 仍可用）。
  hermesWrapped = pkgs.writeShellScriptBin "hermes" ''
    if [ -r ${config.sops.templates."hermes.env".path} ]; then
      set -a
      . ${config.sops.templates."hermes.env".path}
      set +a
    fi
    exec ${lib.getExe hermesPackage} "$@"
  '';

  # DSH 的 DeepSeek 服务端搜索包成 MCP 工具，挂到 hermes 的工具表里（`mcp_servers.dsh-search`）。
  #
  # 为什么不直接连 DSH 的 /mcp：那条端点只发布会话编排工具，web_search 是模型侧工具，
  # 不在协议面上。这个包是独立进程：不要求 dsh-web 在跑，也不跟它共端点；协议细节
  # 复用 runtime 里的 DeepSeekSearchProvider（见 pkgs/dsh-search-mcp）。
  searchMcp = import ../../../pkgs/dsh-search-mcp {
    inherit lib inputs system;
  };

  # config.yaml 的幂等 merge：只碰 model / agent.reasoning_overrides /
  # custom_providers / mcp_servers.dsh / mcp_servers.dsh-search /
  # dsh.background_watch / display.platforms.telegram，其它键（channel、
  # approvals、toolsets、…）原样保留。
  #
  # token 直接写进 config.yaml（0600）而不是 `''${DSH_MCP_TOKEN}` 引用：hermes 的
  # `${VAR}` 替换只承诺在 MCP transport 的 command/args/url/headers 上生效，而
  # 模型侧 base_url 没有同名机制。轮换 token 后 `systemctl --user restart
  # hermes-config hermes-gateway` 即可（config 只在启动时 merge 一次）。
  #
  # `dsh-search` 这条反过来**故意**留 `''${...}` 字面量：hermes 给 stdio MCP 子进程的
  # 是过滤后的环境（safe keys + 这里的 env 表），不显式转发就拿不到 relay 端点与 key；
  # 而由 hermes 在 spawn 时展开，意味着 key 永远不落进 config.yaml —— 只活在 0400 的
  # hermes.env 和子进程环境里。
  mergeConfig = pkgs.writeShellApplication {
    name = "hermes-config-merge";
    # diffutils / util-linux 是 --check 与锁需要的，不是原脚本的依赖。
    runtimeInputs = with pkgs; [
      coreutils
      yq-go
      jq
      diffutils
      util-linux
    ];
    text = ''
      mode="''${1:-apply}"
      case "$mode" in
        apply | --check) ;;
        *)
          echo "usage: hermes-config-merge [apply|--check]" >&2
          exit 64
          ;;
      esac
      cfg="''${HERMES_HOME:-$HOME/.hermes}/config.yaml"
      : "''${DEEPSEEK_RELAY_BASE_URL:?DEEPSEEK_RELAY_BASE_URL missing (hermes.env)}"
      : "''${RELAY_API_KEY:?RELAY_API_KEY missing (hermes.env)}"
      : "''${DSH_MCP_TOKEN:?DSH_MCP_TOKEN missing (hermes.env)}"
      mkdir -p "$(dirname "$cfg")"
      [ -f "$cfg" ] || printf '{}\n' > "$cfg"
      # 锁：定时器与 `systemctl --user restart hermes-config` 可能同时进来，
      # 而 yq -i 是原地改写 —— 没有锁时两份写入可以交错成一棵坏 YAML。
      exec 9>"$(dirname "$cfg")/.config.lock"
      flock -w 30 9 || {
        echo "hermes-config-merge: 等 config.yaml 的锁超时" >&2
        exit 75
      }
      # 先渲染到副本：--check 只比较、不落盘；apply 才原子替换。
      staged="$(mktemp "$cfg.XXXXXX")"
      trap 'rm -f "$staged"' EXIT
      cp "$cfg" "$staged"
      # 下面 yq 表达式里的 `''${...}` 是 hermes 的占位符，故意不让 shell 展开。
      # shellcheck disable=SC2016
      yq -i '
        .model.provider = strenv(HERMES_PROVIDER) |
        .model.default = strenv(HERMES_MODEL) |
        .model.base_url = strenv(DEEPSEEK_RELAY_BASE_URL) |
        # 默认思考档：gpt-6.3-astra 用 high（per-model override 优先于全局
        # agent.reasoning_effort；未声明时 custom provider 默认给 medium）。
        # 与已有 override 深合并而不是整块替换，保留其它模型的用户设置。
        .agent.reasoning_overrides = ((.agent.reasoning_overrides // {}) * {"gpt-6.3-astra": "high"}) |
        .custom_providers = (load("${providersFile}") | map(.base_url = strenv(DEEPSEEK_RELAY_BASE_URL))) |
        # 压缩阈值：比率口径（trigger = ratio × 模型窗口）。`*` 是 yq 的 map 深合并，
        # 保留用户/上游已写在 config.yaml 里的其它 model_thresholds。
        .compression.model_thresholds = ((.compression.model_thresholds // {}) * (load("${compactionThresholdsFile}"))) |
        ${lib.optionalString cfg.dreaming.enable ''
        # 外部 memory provider；默认独占（关闭内置 MEMORY.md/USER.md 注入，文件保留）。
        .memory.provider = "dreaming" |
        .memory.memory_enabled = ${lib.boolToString cfg.dreaming.keepBuiltin} |
        .memory.user_profile_enabled = ${lib.boolToString cfg.dreaming.keepBuiltin} |
        ''}${lib.optionalString (!cfg.dreaming.enable) ''
        # dreaming 关闭时切回内置记忆；插件数据留在 ~/.hermes/dreaming/。
        .memory.provider = "" |
        .memory.memory_enabled = true |
        .memory.user_profile_enabled = true |
        ''}
        .mcp_servers.dsh.url = "http://127.0.0.1:3080/mcp" |
        .mcp_servers.dsh.headers.Authorization = ("Bearer " + strenv(DSH_MCP_TOKEN)) |
        # DSH 端点本身愿意等 1800s（dsh_run_prompt 的默认 timeoutMs）；hermes 的
        # MCP 工具超时默认只有 300s，不改这里会先报 "MCP call timed out"。
        .mcp_servers.dsh.timeout = 1800 |
        # Telegram 适配器默认 tool_progress=off、busy_ack_detail=false（插件自己的
        # display_overrides，见 hermes-agent 的 telegram adapter）。打开后用 "all"
        # 而不是 "new"：new 会按工具名去重，同时跑多个 dsh_* 调用时第二个会被吞掉。
        .display.platforms.telegram.tool_progress = "all" |
        .display.platforms.telegram.busy_ack_detail = true |
        # 后台 watcher：dsh_run_prompt(wait=false) 之后、以及每次 dsh_continue_session
        # 期间，由 gateway 自己轮询 dsh_wait_session；进度进该会话唯一的一条可编辑气泡，
        # 分离运行结束时 deliver_wake 推一条完成消息。
        # poll_seconds 是每轮 wait 的上限（也是进度延迟的上限）；edit_seconds 是气泡
        # 的编辑间隔。
        .dsh.background_watch.enabled = true |
        .dsh.background_watch.poll_seconds = 20 |
        .dsh.background_watch.edit_seconds = 2 |
        .mcp_servers.["dsh-search"].command = "${searchMcp.package}/bin/dsh-search-mcp" |
        .mcp_servers.["dsh-search"].env.DEEPSEEK_RELAY_BASE_URL = "''${DEEPSEEK_RELAY_BASE_URL}" |
        .mcp_servers.["dsh-search"].env.RELAY_API_KEY = "''${RELAY_API_KEY}"
      ' "$staged"
      if [ "$mode" = "--check" ]; then
        # 语义比较，不是文本比较：hermes 自己写回时会改 yq 的排版（flow/block、
        # 键序），文本 diff 会把纯格式化报成漂移，report 模式就变成噪声。
        # 先各自转 JSON 再用 jq -S 规范化键序。
        # - 是运行期文件，+ 是声明值。退出码 2 供 timer 在 journal 里一眼分辨。
        if diff -u --label "runtime $cfg" --label "declared" \
          <(yq -o=json '.' "$cfg" | jq -S .) \
          <(yq -o=json '.' "$staged" | jq -S .); then
          echo "hermes config: 无漂移（运行期文件与声明值一致）"
        else
          echo "hermes config: 上面是漂移（- 运行期文件 / + 声明值）" >&2
          exit 2
        fi
      else
        mv -f "$staged" "$cfg"
      fi
    '';
  };
in
{
  options.${namespace}.modules.hermes = {
    enable = lib.mkEnableOption "Hermes Agent CLI + gateway (Telegram etc.) as a user service";

    gateway.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Run the Hermes messaging gateway as a systemd user service.";
    };

    model = lib.mkOption {
      type = lib.types.str;
      default = "deepseek-relay/deepseek-flash";
      example = "relay/claude-opus-5-5";
      description = ''
        Hermes 的声明式默认模型，写作 `<route>/<model-id>`。
        route/model 必须出现在 modules/home/llm-routes/routes.nix（与 dsh、pi
        同一份清单）；写错在求值期报错。运行期用 `/model` 临时切换，但
        `hermes-config` 重启会回到这里声明的值。
      '';
    };

    manageConfig = lib.mkOption {
      type = lib.types.enum [
        "boot"
        "report"
        "enforce"
      ];
      default = "report";
      description = ''
        `~/.hermes/config.yaml` 是 hermes 会写回的运行时状态，所以只能「声明键
        幂等覆盖 + 其余保留」，做不到整份文件托管。三档：

        - `boot`：只在 `hermes-config.service` 启动时 merge（旧行为）。
        - `report`：加一个 timer 定期跑 `--check`，只把漂移打进 journal，不写盘。
        - `enforce`：timer 直接 apply，声明键在漂移后一个周期内被改回。

        `enforce` 的代价：运行期 `/model` 切换会在下个周期被还原成 `model` 选项
        声明的路由/模型（gateway 只在启动时读该文件，所以不会打断进行中的对话）。
      '';
    };

    dreaming.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        安装并启用 hsyvy/dreaming-memory 作为外部 memory provider
        （`memory.provider: dreaming`）。默认同时关闭内置 MEMORY.md/USER.md
        注入（见 `keepBuiltin`），插件数据在 `~/.hermes/dreaming/`。
        需要 Hermes >= 0.23.1。
      '';
    };

    dreaming.keepBuiltin = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        启用 dreaming 时是否保留内置 MEMORY.md/USER.md 注入。默认 false：
        关闭内置记忆，避免两套记忆同时进入 system prompt（官方推荐的
        “用外部 provider 替代内置文件”配置）；内置文件与插件数据都保留在磁盘，
        关闭 dreaming.enable 会恢复内置 MEMORY.md/USER.md。
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [
      hermesWrapped
      # 手动核对/修复用：`hermes-config-merge --check` 打印漂移，
      # `hermes-config-merge` 直接 apply。需要先 source ~/.config/hermes.env。
      mergeConfig
    ];

    # CLI 的即时可达路径：home.packages 在 NixOS 的 `useUserPackages` 下要等
    # **系统层** switch 才进 /etc/profiles/per-user/jojo；在那之前系统 profile
    # 里还留着一份旧 hermes wrapper（source 旧的 hermes-agent.env）。~/.local/bin
    # 由 .bashrc 前置、multica 的 PATH 也包含它，所以这里放一个指向新 wrapper 的
    # 软链，先遮住旧的；系统 switch 后两份指向同一个 wrapper，无副作用。
    home.file.".local/bin/hermes".source = "${hermesWrapped}/bin/hermes";

    home.file.".hermes/plugins/dreaming" = lib.mkIf cfg.dreaming.enable {
      source = "${dreamingSource}/dreaming";
    };

    # 这些变量同源：base_url/api_key 与 dsh 的 relay 路由共用 clan vars；
    # token 与 dsh-mcp-btwy 的端点行共用 clan var。文件 0400，只有 jojo 可读。
    # DEEPSEEK_RELAY_BASE_URL / RELAY_API_KEY 是 llm-routes 里路由声明的 env 名；
    # OPENAI_* 保留给 hermes 的 "custom" 兜底路径（同一组值）。
    sops.templates."hermes.env" = {
      path = "${config.home.homeDirectory}/.config/hermes.env";
      mode = "0400";
      content = ''
        DEEPSEEK_RELAY_BASE_URL=${config.sops.placeholder."deepseek-relay/base_url"}
        RELAY_API_KEY=${config.sops.placeholder."relay/api_key"}
        OPENAI_BASE_URL=${config.sops.placeholder."deepseek-relay/base_url"}
        OPENAI_API_KEY=${config.sops.placeholder."relay/api_key"}
        DSH_MCP_TOKEN=${config.sops.placeholder."dsh-mcp/token"}
      '';
    };

    # 先 merge config、再起 gateway。sops-nix.service 是 Type=oneshot，负责把
    # 模板渲染到 ~/.config/sops-nix/secrets/rendered；不显式排序时 gateway 会
    # 先启动、读到一份没有 relay 端点的 config（dsh 侧同款坑）。
    systemd.user.services.hermes-config = {
      Unit = {
        Description = "Render Hermes model/MCP config from sops env";
        After = [ "sops-nix.service" ];
        Wants = [ "sops-nix.service" ];
      };
      Install.WantedBy = [ "default.target" ];
      Service = {
        Type = "oneshot";
        RemainAfterExit = true;
        Environment = configEnv;
        EnvironmentFile = "-%h/.config/hermes.env";
        ExecStart = "${lib.getExe mergeConfig}";
      };
    };

    # 漂移检测 / 强制回写。config.yaml 是 hermes 会写回的运行时状态，所以声明值
    # 只能靠幂等 merge 维持：boot 一次不够 —— 长跑期间 /model 切换、设置页改动都会
    # 让它偏离。report 只把差异打进 journal（退出码 2 → 单元 failed，这是故意的
    # 信号），enforce 直接 apply（声明键在下个周期被改回）。
    #
    # 为什么不做 path 单元监听 config.yaml：hermes 每次写回都会触发，与 enforce 的
    # 写回互相追逐（写 → 触发 → 再写），而周期定时器把冲突次数压到可解释的量级。
    systemd.user.services.hermes-config-check = lib.mkIf (cfg.manageConfig != "boot") {
      Unit = {
        Description = "Compare declared Hermes config against the runtime file";
        After = [ "sops-nix.service" ];
        Wants = [ "sops-nix.service" ];
      };
      Service = {
        Type = "oneshot";
        Environment = configEnv;
        EnvironmentFile = "-%h/.config/hermes.env";
        ExecStart = "${lib.getExe mergeConfig} ${
          if cfg.manageConfig == "enforce" then "apply" else "--check"
        }";
      };
    };

    systemd.user.timers.hermes-config-check = lib.mkIf (cfg.manageConfig != "boot") {
      Unit.Description = "Periodic Hermes config drift check (manageConfig = ${cfg.manageConfig})";
      Timer = {
        # 开机 5 分钟后第一次，之后每 15 分钟。Persistent 让跨过周期的关机/休眠
        # 在下次启动后补跑，而不是静默跳过。
        OnBootSec = "5min";
        OnUnitActiveSec = "15min";
        Persistent = true;
      };
      Install.WantedBy = [ "timers.target" ];
    };

    systemd.user.services.hermes-gateway = lib.mkIf cfg.gateway.enable {
      Unit = {
        Description = "Hermes Agent gateway (Telegram etc.)";
        After = [
          "network-online.target"
          "sops-nix.service"
          "hermes-config.service"
        ];
        Wants = [
          "network-online.target"
          "sops-nix.service"
        ];
        Requires = [ "hermes-config.service" ];
      };
      # Requires= 只把 config 的 stop 传播过来，不传播 start：home-manager activation
      # 对变更过的单元先 stop 再 start，只换模型时（config 的 Environment 带
      # HERMES_MODEL）config 变了、gateway 的单元没变，gateway 被 Requires 连带停掉
      # 就再没人拉起。挂到 config 的 .wants 下，config 每次启动都把 gateway 带起来；
      # gateway 又 After config，没有环。手动 `systemctl --user restart hermes-config`
      # 也因此会顺带重启 gateway（它需要在新 config.yaml 上重新读配置）。
      Install.WantedBy = [ "default.target" "hermes-config.service" ];
      Service = {
        Type = "simple";
        RuntimeDirectory = "hermes-dsh";
        RuntimeDirectoryMode = "0700";
        ExecStartPre = "${pkgs.coreutils}/bin/dd if=/dev/urandom of=%t/hermes-dsh/key bs=32 count=1 status=none";
        ExecStart = "${hermesWrapped}/bin/hermes gateway run";
        Environment = [
          "HERMES_HOME=%h/.hermes"
          "HERMES_DSH_HANDOFF=1"
          # gateway 的 terminal 工具与 MCP 子进程都从这里找二进制；systemd user
          # service 默认 PATH 不含用户/系统 profile。~/.local/bin 排最前：里面
          # 有 dsh / hermes 两个指向本代包的软链，必须先于系统 profile 里那份
          # 旧 dsh（旧 wrapper 会用旧模板重播 profile，见 dsh 模块同款注释）。
          "PATH=%h/.local/bin:/etc/profiles/per-user/%u/bin:/run/current-system/sw/bin:/usr/bin:/bin"
          # Hermes 的 nix 包默认不含 telegram extra；原系统服务就是这么补的，
          # Telegram 平台导入依赖它（见 3ac4c8a）。
          "PYTHONPATH=${pkgs.python3Packages.python-telegram-bot}/${pkgs.python3.sitePackages}"
        ];
        # Telegram 等平台凭据仍由 hermes 自己维护在 ~/.hermes/.env（0600）；
        # 缺失时不阻断启动（由 hermes 决定哪些平台可跑）。
        EnvironmentFile = "-%h/.hermes/.env";
        Restart = "always";
        RestartSec = 5;
        UMask = "0077";
      };
    };
  };
}
