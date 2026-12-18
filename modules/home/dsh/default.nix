{
  config,
  lib,
  pkgs,
  inputs,
  namespace,
  ...
}:

# DeepSeek Harness (dsh) 的 home 侧接线。
#
# ## 分层：nix 拥有代码与默认值，dsh 拥有状态
#
#   bundle 层（nix 独占，dsh 只读）   插件、MCP 条目、llm-pi-ai 路由、preset 声明
#   profile 层（nix 渲染 + dsh 写）   nix：provider 表；dsh：其余运行时状态
#   home 层（不使用）                 patch 的 config 整块替换，会锁死运行时写入
#
# 本模块不再托管任何 patch 文件、不再在 activation 里跑 `dsh plugin add`、不再需要
# pnpm。插件安装 = profile 的 `dsh.profile.bundles` 列表，在 pkgs/dsh-local 构建期
# 装配进 dsh 安装目录 —— bundle 从**安装锚点**解析（dsh 的 resolveBundleDir），
# 所以 profile 目录零依赖（无 node_modules、无 pnpm-workspace、无 lockfile）。
#
# ## profile 的 cordis.patch.yml：provider 那一行由 activation 渲染
#
# 它是 dsh 运行时的写入目标（Settings 表单、config-editor 都写它），所以不能用
# home.file 托管：实测被 dsh 写回成普通文件后互相覆盖，下次 switch 抹掉运行时状态。
# 反过来也不能完全不管：profile 层排在 bundle 层之后、且 config 是**整块替换**，
# profile 里只要还留着一行 llm-pi-ai，bundle 层声明的那张表就永远被它盖住
# （2026-10-21 实测：nix-dsh-tui 停在 runinfra 7 个模型、nix-headless 6 个，而锁里
# 是 8 个 —— autosync 改成 reportOnly 之后没有任何东西再修这份快照）。
#
# 所以 llm-pi-ai 这一行由 nix 渲染（home.activation.dshProfileProviders）：
#
#   1. 端点不落 store —— 模板里是占位符 `@DEEPSEEK_RELAY_BASE_URL@`，activation 时
#      从 dsh.env 取真值替换，写进 profile（0600）。与 sops template 同一形态。
#   2. bundle 层一个 `!!js` 都没有（带运行期端点的路由整条从 bundle 移出，
#      端点只在这份渲染结果里），所以 pi-ai 的 `Config()` 永远看到字符串 —— kernel
#      侧「校验前先求值 !!js」那个补丁因此不再需要，已删。
#   3. 归 nix 渲染的只有两行：llm-pi-ai（端点）与 dsh-mcp-server（端点令牌 +
#      默认模型 + 三个策略开关）；其它行（agent-default-model、ui-settings-general、
#      dsh-tui 偏好）仍是 dsh 的运行期状态，逐字节不动。
#
# 语义 = rebuild 回到声明态，运行时改动活到下次 rebuild；真改过才重启 dsh-web。
#
# 代价（明确接受）：没被渲染过的 profile（`--from-default-profile`、手敲
# `dsh plugin` 建的目录）里没有这些带端点的路由 —— 选中时 pi-ai 报
# "needs a baseURL"，是响的失败，不会静默走错端点。
let
  cfg = config.${namespace}.modules.dsh;

  # dsh 包 = 上游 installation（runtimePatched）+ 本地 bundle，全部在 pkgs/dsh-local 里。
  # 传入的那份文本由 modules/ 渲染 —— pkgs/ 不反向依赖 modules/：
  #   mcpEntries —— MCP 条目的 cordis insert 行（servers.nix 的统一源）。
  # llm-pi-ai 的 provider 表不从这里下去：它在本模块里 own 自己的 bundle
  # （llmRoutesBundle），外加一份 activation 渲染的 profile 行。
  dshLocal = import ../../../pkgs/dsh-local {
    inherit lib inputs;
    system = pkgs.stdenv.hostPlatform.system;
    mcpEntries = mcpServers.dshPatchEntries;
    inherit compactionPolicies;
  };

  # dsh-tui 的显示偏好覆盖行（关掉开屏鲸鱼与闲置动画，minimal 显式保持 false，
  # 底栏打开权限模式与思考档两个字段）。
  #
  # 为什么从 bundle 原文提取**整个** config 再覆盖目标键：dsh 的补丁语义是整体替换
  # config 而非逐键合并（实测：只写 whale/whaleIdle 会让同行的 provider / fullscreen
  # / terminalImages / effort / modes / preset / workspace / sessionId 全部丢失并退回
  # schema 默认）。从原文提取保证上游改 config 时自动跟随，不会静默漂移。
  #
  # statusBar 的两个字段：
  #   mode     —— 底栏显示当前权限模式（默认 / 计划模式 / 完全访问）。dsh-tui 的默认
  #               是 false。开了也只是"有标记才画"：非基准模式（计划、完全访问）本来
  #               就会显示，这个开关真正开启的是基准「默认」模式的常驻显示 —— 即两种
  #               状态都看得见。
  #   thinking —— 思考档（max 等）。默认 true，这里显式钉住：本行整份 config，不写就
  #               跟上游走；上游若改默认，这里不会静默失声。
  # 键名见 `lib/settings.json` 的 settings 条目（"Show thinking" = statusBar.thinking）；
  # `// {}` 为的是上游把 statusBar 键挪走时仍然合并得出来，而不是往 null 上赋值。
  #
  # 这是显示偏好（非功能开关），所以只进 dsh-tui profile。两者也是设置页字段：改名后
  # 写进 profile 层的 cordis.patch.yml，以那边为准。
  #
  # 产出的是一份**文件**，作为 bundle 的构建输入传下去（mkRowBundle 的 patch）。
  # 不要在这里或调用侧 `builtins.readFile` 它：那是 IFD，会把上游 dsh-tui bundle 的
  # 构建（pnpm + 自检，实测 6 分钟）拖进每一次**求值**（nixos-rebuild / nix eval /
  # 编辑器 LSP），而且它失败时 nix 只报 "Cannot build ... 1 dependency failed"，
  # 没有一个字的 builder 日志（2026-10-15 实测）。
  tuiDisplayRow = pkgs.runCommand "dsh-tui-display-row.yml" {
    nativeBuildInputs = [ pkgs.yq-go ];
  } ''
    yq -n '
      (load("${dshLocal.upstreamBundles.tui}/lib/node_modules/@deepseek-harness-tui/dsh-tui/cordis.patch.yml")
        | [.. | select(tag == "!!map") | select(.id? == "dsh-tui")]
        | .[0].config) as $cfg
      | [ { "id": "dsh-tui", "config": ($cfg | .whale = false | .whaleIdle = false | .minimal = false
          | .statusBar = ((.statusBar // {}) | .thinking = true | .mode = true)) } ]
    ' > $out
  '';

  # 把一组 patch 行包成最小 bundle。
  #
  # 为什么需要它：bundle 的 patch 对它所在的所有 profile 生效，所以「只对某 profile
  # 有意义」的行必须住在一个只被那个 profile 列出的 bundle 里。旧方案靠给每个 profile
  # 目录投一份 patch 文件实现，那是 nix 与 dsh 争同一批文件的根源；现在同一份声明写在
  # bundle 里，各 profile 按名字引用。
  mkRowBundle =
    {
      name,
      patch,
      description,
    }:
    dshLocal.mkBundle {
      inherit name patch;
      src = pkgs.runCommand "${name}-src" { } ''
        mkdir -p $out
        cat > $out/package.json <<JSON
        {
          "name": "${name}",
          "version": "0.1.0",
          "private": true,
          "type": "module"
        }
        JSON
      '';
      meta.description = description;
    };

  tuiDisplayBundle = mkRowBundle {
    name = "dsh-tui-display";
    patch = tuiDisplayRow;
    description = "dsh-tui display preferences (whale / whaleIdle off, minimal off)";
  };

  # profile 声明。这里写的是**短名**（web / headless / dsh-tui），上游把它物化成
  # `$DSH_HOME/profiles/nix-<短名>` —— 加前缀是为了永不与手敲 `dsh plugin` 建的
  # profile 撞名。defaultProfile 要用物化后的全名（上游会断言它在 managed 列表里）。
  #
  # `bundles` 决定 patch 叠加顺序与 profile 的 bundle 清单；本地 bundle 只有出现在
  # 这里，播种器才会把它软链进 profile 的 node_modules（installation 自带的除外）。
  profileNames = {
    web = "nix-web";
    headless = "nix-headless";
    tui = "nix-dsh-tui";
    acp = "nix-acp";
  } // lib.optionalAttrs cfg.plugins.superagent.enable {
    superagent = "nix-superagent";
  };

  # web profile 的权限行：宿主任一进程（网页端、dsh-tui-remote、CLI）都用它。
  #
  # 为什么钉在 profile 层而不是导出 DSH_PERMISSION_MODE：base 的两处消费点
  # （sandbox-policy.mode / approval.policy）用环境变量，而 dsh-web 由 systemd 拉起、
  # 环境里没有它 —— 这一行才是"部署即完全访问"的声明处。
  #
  # 默认预设不写：sandbox-policy 一旦是 danger-full-access，dsh-permission-presets 的
  # derive() 就从沙箱模式 + 审批策略推出 danger-full-access（新会话据此写入
  # permission/preset 等三个事件，状态栏与 TUI 的模式指示器读的是它）。补一条
  # presets: 表只会把上游的预设表整块复制一份，与内核漂移。
  #
  # 权限是**用户打算覆盖**的字段（两处 config 都有 volatile 字段），所以补丁行只做
  # seed：设置页写入 profile 的 cordis.patch.yml 后以 profile 层为准，本行不与之争。
  # 两个 bundle 不碰同一行，顺序因此不影响结果。
  webPermissionBundle = mkRowBundle {
    name = "dsh-web-permission";
    patch = dshLocal.patchText "dsh-web-permission" ''
      - id: sandbox-policy
        config:
          mode: danger-full-access
          workspaceRoot: !!js process.cwd()
      - id: approval
        config:
          policy: never
    '';
    description = "dsh web profile: start in full access (no sandbox, no approvals)";
  };

  # 浏览器 cookie 默认只有 30 天有效期（dsh-host-authentication-token 的
  # cookieMaxAgeDays）。拉到 10 年，是为了「不依赖 fence-only 准入」也能长期免 token ——
  # 换 npm 版 dsh、或哪天本地 provider 被摘掉时，这条路仍是入口：
  #
  #   1. `dsh-web-url` 从 journal 里拿本次进程的 `?token=…` 启动 URL（token 每进程
  #      随机，只在进程存活期间有效）；
  #   2. 浏览器打开一次 → 303 换出签名 cookie（签名密钥持久存在 credentials 里，
  #      重启进程不会让已签发的 cookie 失效）；
  #   3. 此后到 cookie 过期前都不用再拿 token。新增设备/清 cookie 时才重来一次。
  #
  # 与 webPermissionBundle 是不同的插件 id（authentication-token vs sandbox-policy），
  # 且 config 是整块替换：这里只改 cookieMaxAgeDays，其余键从上游原文取。
  #
  # 行 id / 键位置都是版本敏感的：0.2.2-rc.1 把 id 从 `client-connection` 改成
  # `connection`；0.2.3-alpha.2 又把凭证校验拆成独立插件
  # （@deepseek-ai/dsh-host-authentication-token），`cookieMaxAgeDays` 随之搬到
  # `authentication-token` 行 —— 写错时 dsh 只打一行 `patch: entry "..." not found`
  # 然后跳过，cookie 静默退回默认 30 天。所以这里先断言行存在（构建期炸），
  # `--dump-config 2>&1 | grep 'not found'` 仍是升级后该跑的检查。
  #
  # 与 presetDefaultRow / tuiDisplayRow 同法：从上游 bundle 原文提取整份 config
  # 再改目标键，这样上游新增键时自动跟随。
  webConnectionRow = pkgs.runCommand "dsh-web-connection-row.yml" {
    nativeBuildInputs = [ pkgs.yq-go ];
  } ''
    patch=${dshLocal.runtimePatched}/node_modules/@deepseek-ai/dsh-web-app/cordis.patch.yml
    rows=$(yq -r '[.. | select(tag == "!!map") | select(.id? == "authentication-token")] | length' "$patch")
    [ "$rows" -eq 1 ] || {
      printf 'dsh-local: web-app patch has %s authentication-token rows, expected exactly 1\n' "$rows" >&2
      exit 1
    }

    yq -n '
      (load("'"$patch"'")
        | [.. | select(tag == "!!map") | select(.id? == "authentication-token")]
        | (.[0].config // {})) as $cfg
      | [ { "id": "authentication-token", "config": ($cfg | .cookieMaxAgeDays = 3650) } ]
    ' > $out
  '';

  webConnectionBundle = mkRowBundle {
    name = "dsh-web-connection";
    patch = webConnectionRow;
    description = "dsh web profile: 10-year browser cookie (token-free after first mint)";
  };

  # 新会话的默认 agent preset（dsh-tui-remote 连的就是这个 profile）。
  #
  # 为什么不用 patchText 手写这一行：dsh 的补丁语义是**整块替换 config**（见上方
  # tuiDisplayRow 的实测记录），只写 `default` 会让上游该行的其余键退回 schema
  # 默认。从 web-app bundle 的原文提取整个 config 再覆盖目标键，与 tuiDisplayRow
  # 同法——上游新增键时自动跟随。
  #
  # `my-standard` 不是上游预设：它是 shipped `standard` + 本地增量（pi-blackhole
  # 确定性压缩、recall、观测记忆、start_process、ast_grep），声明由
  # pkgs/dsh-local/presets.nix 生成。改这个值要同时确认它在 roster 里。
  presetDefaultRow = pkgs.runCommand "dsh-preset-default-row.yml" {
    nativeBuildInputs = [ pkgs.yq-go ];
  } ''
    yq -n '
      (load("${dshLocal.runtimePatched}/node_modules/@deepseek-ai/dsh-web-app/cordis.patch.yml")
        | [.. | select(tag == "!!map") | select(.id? == "agent-preset-registry")]
        | .[0].config) as $cfg
      | [ { "id": "agent-preset-registry", "config": ($cfg | .default = "my-standard") } ]
    ' > $out
  '';

  presetDefaultBundle = mkRowBundle {
    name = "dsh-preset-default";
    patch = presetDefaultRow;
    description = "dsh web profile: new sessions default to the my-standard agent preset";
  };

  # multica 任务会话的默认 preset。
  #
  # multica profile 只挂 hostBundles + runtime bundle，没有 web-app 的
  # `agent-preset-registry` 行。缺 registry 时 runtime 建出来的会话不带 preset，
  # 拿的是裸内核工具集（与 web 会话不同源）。这一行把 registry 补进该 profile，
  # 默认值取 my-standard —— 与 web 的 presetDefaultBundle 同一个值，改一处不够、
  # 两处都要看（这里用 insert：profile 里原本没有这条行）。
  multicaPresetRow = pkgs.writeText "dsh-multica-preset-row.yml" ''
    - insert:
        - id: agent-preset-registry
          name: '@deepseek-ai/dsh-agent-preset-registry'
          config:
            default: my-standard
  '';

  multicaPresetBundle = mkRowBundle {
    name = "dsh-multica-preset";
    patch = multicaPresetRow;
    description = "dsh multica profile: agent sessions default to the my-standard preset";
  };

  # `requiresWeb` / `requiresTui` 不是装饰：上游据此决定往该 profile 的组合里**追加**
  # 官方 web-app / tui bundle，并且若两者都为假就追加 headless。
  # 不声明 requiresWeb 的后果是 web profile 变成 headless 组合（没有前端）；
  # 不声明 requiresTui 的后果是 dsh-tui 在 installCheck 里被当成 headless 跑 `--help`，
  # 而 TUI 会接管终端 → 检查超时失败。
  # 三条 profile 共用的本地 bundle 再叠上 llm-pi-ai 的 provider 表。
  #
  # 跨 session 历史检索：仓库自研的 ripgrep 现场扫描（plugins/session-grep）。
  #
  # 为什么不用上游 `experimental-session-search`：它是 SQLite FTS5 派生索引。
  # 2026-12-03 在本机实测（语料 1188 MB / 948 个会话 / 约 160 万事件）：
  #   - 一次全量建库 10 分钟，进程内存峰值 5.5 GB，索引落盘 1.17 GB；
  #   - 首次读旧格式会话会迁移重写文件，revision 因此全变 → 第二轮又全量重读；
  #   - 它的"稳定观测"要求两次 listing 一致且只重试一次，与多个 DSH 进程同时写
  #     `~/.dsh/sessions` 直接冲突（本机常驻 8~10 个），失败即整轮报错；
  #   - 单条畸形旧会话（turn/end 的 reason 带多余 stack 成员）足以让所有搜索永久
  #     报 `SESSION_QUERY_PERSISTENCE_FAILED`。
  # 换成无派生状态的实现后：工作区范围约 1 秒、全库约 5 秒，坏文件只影响它自己。
  #
  # `patch = null` 是刻意的：这个 bundle 只把包播进 profile 的 node_modules，让
  # `my-standard` preset 按包名挂载；host 平面不插任何行（与官方 dsh-tool-bash
  # 同一处境：包在，挂不挂由 preset 决定）。
  sessionGrepBundle = dshLocal.mkBundle {
    name = "dsh-session-grep";
    version = "0.1.0";
    src = ./plugins/session-grep;
    meta.description = "dsh tool: ripgrep-backed past-session search without a derived index";
  };

  hostBundles = dshLocal.hostBundles ++ [
    llmRoutesBundle
    sessionGrepBundle
  ];

  # Multica 的 DSH runtime bridge。上游只发 TS 源码，packages/dsh-multica-runtime
  # 负责编译，这里再按 dsh bundle 的布局收口（lib/node_modules + nix-support 清单）。
  multicaRuntimeBundle = dshLocal.mkBundle {
    name = "@multica-ai/dsh-runtime";
    version = "0.2.0-private.1";
    src = pkgs.${namespace}.dsh-multica-runtime;
    patch = "${pkgs.${namespace}.dsh-multica-runtime}/cordis.patch.yml";
    meta.description = "Multica runtime bridge for DeepSeek Harness";
  };

  # dsh-superagent：面向**单个** GitHub 仓库的主动式 coding agent（上游标注研究原型）。
  #
  # 它不是一个 CLI，而是「一个 profile + 一个常驻进程 + 一个 Web 面板」：
  #   profile = nix-superagent     —— 与操作者自己的 profile 隔开
  #   进程    = systemd 单元 dsh-superagent（见下方 config 段）
  #   面板    = 127.0.0.1:3082，侧栏 Superagent 入口
  # 分层与其余 profile 一致：代码与脚本归 nix（这个 bundle），团队设置
  # （Sources / Policy / Execution / Prompts）归它自己的 sqlite（stateDir），面板里改。
  #
  # 唯一的机器配置是 stateDir，它只能由配置文件给（面板里改不了）。它写在
  # **profile 层**（activation 渲染），不写在 bundle 层：面板的机器限额编辑走
  # config-editor 的 path op（set promptMaxChars 之类），落在同一个 profile 行里，
  # 整行替换不会把 stateDir 抹掉。
  superagentBundle = dshLocal.mkBundle {
    name = "dsh-superagent";
    version = "0.1.0";
    src = pkgs.${namespace}.dsh-superagent;
    patch = "${pkgs.${namespace}.dsh-superagent}/cordis.patch.yml";
    # 它带真实运行期依赖（proper-lockfile、zod），不能像零依赖插件那样把整棵
    # node_modules 软链到 installation；只把 @deepseek-ai 作用域链回去。
    shareInstallationScope = true;
    meta.description = "Proactive coding agent for one GitHub repository (research prototype)";
  };

  # profile 集合与物化目录名提到 let 层：dshPackage 与 activation 的播种器
  # 必须消费同一份，否则新增 profile 时总有一边漏掉。
  dshProfiles = {
    web = {
      requiresWeb = true;
      bundles =
        hostBundles
        ++ dshLocal.webBundles
        ++ lib.optional cfg.plugins.dreaming.enable dshLocal.dshDreaming
        ++ [
          webPermissionBundle
          webConnectionBundle
          presetDefaultBundle
          # 内网免 token 的准入行。只对装了 web-app 的 profile 有意义：它 inject
          # `connection` / `connection.authentication`，那两个服务由 web-app 的
          # connection 行提供。
          dshLocal.fenceOnlyAuth
        ];
    };
    headless.bundles = hostBundles;
    # multica runtime：与 headless 同一套 host bundle（provider 表、MCP、权限
    # 全部同源），多挂 @multica-ai/dsh-runtime 与默认 preset 的 registry 行。
    # 不声明 requiresWeb/Tui，上游会按 headless 组合装配 —— 正是 daemon 的 stdio
    # 模式需要的形态。
    multica.bundles = hostBundles ++ [
      multicaRuntimeBundle
      multicaPresetBundle
    ];
  } // lib.optionalAttrs cfg.plugins.tui.enable {
    dsh-tui = {
      requiresTui = true;
      bundles = hostBundles ++ [ tuiDisplayBundle ];
    };
  } // lib.optionalAttrs cfg.plugins.acp.enable {
    # ACP 服务端 profile：编辑器（Emacs agent-shell / Zed 等）通过 stdio 驱动它。
    #
    # 为什么要 patch 掉 headless 的两行：上游 profiles.nix 给「既不需要 web 也
    # 不需要 tui」的 profile **追加** dsh-headless（本意是让纯 CLI profile 不落到
    # 交互式入口）。而本 profile 的 app 是 acp-app —— 两个 app 的命令 provider
    # 会同时挂上，谁接这次调用不确定，所以显式关掉 headless 的 startup/runner，
    # 这是「本 profile 由 acp-app 承载」的声明。
    #
    # 权限不在这里写死：base 的 sandbox-policy.mode / approval.policy /
    # permission-presets 默认预设三处都读 DSH_PERMISSION_MODE，由 dsh-acp 的启动器
    # 导出。远程客户端不在此列 —— 它的权限由常驻的 web profile 决定
    # （见 webPermissionBundle）。
    acp = {
      bundles = hostBundles ++ dshLocal.acpBundles;
      patch = [
        {
          id = "headless-startup";
          disabled = true;
        }
        {
          id = "headless-runner";
          disabled = true;
        }
      ];
    };
  } // lib.optionalAttrs cfg.plugins.superagent.enable {
    # superagent：面板与 worker/router 两个 preset 都由它自己的 bundle 提供。
    #
    # 不列 hostBundles（MCP、本地 preset、autosync、blackhole 等）：那些是给
    # 操作者自己的会话用的，塞进一个**长期无人值守**的进程里只会扩大权限面，
    # 而且 autosync 会往这份 profile 里写被它 own 的文件。
    # llm-pi-ai 必须列 —— 这份 profile 同样靠 activation 渲染的 provider 表才有模型；
    # webPermissionBundle 也必须列 —— 上游文档要求它的 Session 跑在
    # danger-full-access（worker 直接在工作区写文件、跑 git），与 web profile 同源。
    superagent = {
      requiresWeb = true;
      bundles = [
        llmRoutesBundle
        webPermissionBundle
        # 它的面板同样是 web-app 组合（requiresWeb → 上游追加 web-app），
        # 准入与 web profile 同源：过了 fence 就不要浏览器 cookie。
        dshLocal.fenceOnlyAuth
        superagentBundle
      ];
    };
  };

  # CLI 默认 profile 恒为 web：dsh 的 wrapper 在 argv 里没有 --profile 时会注入
  # 这个值（上游 dsh-seed-wrapper）。服务单元也显式传同一个名字 —— 两者一致，
  # 不会出现 "select a profile only once"（wrapper 见到 --profile 就不再注入）。
  # multica 只认字面名为 `multica` 的 profile（daemon 里写死，没有覆盖变量），
  # 所以这一个 profile 不走 `nix-` 前缀；其余四个保持前缀不变。
  materializedNames = {
    multica = "multica";
  };

  # 每个 profile 的物化目录名。播种器与 provider 渲染必须消费同一份清单：
  # 之前渲染循环走 profileNames、播种走 dshProfiles，multica 只在后者里，
  # 于是它的 llm-pi-ai 行永远没有带端点的路由（2026-11-20 实测：multica 任务
  # 选 deepseek-relay/deepseek-flash 时在 adapter 解析阶段报 NO_ADAPTER）。
  profileTargets = map (name: materializedNames.${name} or "nix-${name}") (
    builtins.attrNames dshProfiles
  );

  dshPackage = dshLocal.mkDsh {
    # 不设 `mode`：本仓库用自定义播种器（pkgs/dsh-local 的 mkProfileSeeder）替换了
    # 上游的 dsh-sync-profiles。上游的 managed 会在每次启动抹掉运行时设置，mutable
    # 又让 bundle 清单从此不再更新 —— 两个都不对，所以那个二选一在这里不适用。
    profiles = dshProfiles;
    inherit materializedNames;
    # 上游给非 web/tui profile 自动追加 dsh-headless；multica 的 runtime bundle
    # 已经自带 headless-runner 行，两个同时在场时 CLI 选项解析走 headless 实现，
    # daemon 的 `--probe` 会直接被判成 unknown option。只剔除这一个。
    dropBundles = {
      multica = [ "@deepseek-ai/dsh-headless" ];
    };
    defaultProfile = profileNames.web;
  };

  # 宿主包 shim（见 pkgs/dsh-local 的 mkDshHostPackage）：dsh-tui 上游的默认启动线
  # 是它**自己的入口**（先画界面、后台组 profile）。入口只肯托管"顺着 PATH 上第一个
  # dsh 的 realpath 能找到 @deepseek-ai/dsh 包目录"的宿主；nix 的 dsh 没有那个目录，
  # 会回退 `dsh --profile`（本机实测首帧：入口 0.9~1.6s，回退线 5.7~6.6s）。
  dshHostPackage = dshLocal.mkDshHostPackage dshPackage;

  # Multica 的 DSH runtime 桥：顶替 `dsh` 可执行文件，把 multica 的 stdio 协议
  # 翻译成对常驻 dsh-web host 的 remote RPC（不再每任务起一个 dsh 进程）。
  multicaBridge = pkgs.callPackage ../../../pkgs/dsh-multica-bridge {
    inherit dshHostPackage;
    dshVersion = dshLocal.dshVersion;
    nodejs = pkgs.nodejs;
    dshTuiRemoteTree = "${dshTuiRemotePkg}/libexec";
  };

  # multica 按**可执行文件名**识别 agent（basename 必须是 dsh，否则整条 dsh
  # 探测被跳过，agents 列表里根本没有它）。所以桥要以 `dsh` 的名字出现。
  multicaBridgeAsDsh = pkgs.runCommand "dsh-multica-bridge-as-dsh" { } ''
    mkdir -p $out/bin
    ln -s ${multicaBridge}/bin/dsh-multica-bridge $out/bin/dsh
  '';

  # `--stdio` 的代理：只改写 execute 帧的 cwd 与 resume_session_id，让 worktree
  # 模式下每轮新建的工作树续同一个 DSH 会话。任务仍是每轮一个原生 dsh 进程
  # （mat_ token、任务 cwd 都是进程级的），代理不连接常驻 host。设计见
  # pkgs/dsh-multica-bridge/proxy.mjs。
  multicaStdioProxy = pkgs.callPackage ../../../pkgs/dsh-multica-bridge/proxy.nix {
    nodejs = pkgs.nodejs;
    nativeDsh = dshPackage;
    dshVersion = dshLocal.dshVersion;
  };

  # multica 的 dsh runtime 入口，按子命令分流：
  #   --list-models → 桥。拿常驻 host 的模型表（原生 profile 的输出 113 KB，
  #                   超过 multica daemon 的 ~64 KiB 单帧上限；桥里已裁到 48 KiB）。
  #   --stdio       → stdio 代理。原样透传给**每任务一个**原生 dsh，只改写 execute
  #                   帧的 cwd / resume_session_id：worktree 模式每轮新建工作树，
  #                   目录一变 multica 就丢掉 prior session，代理把会话固定在一个
  #                   每对话稳定的符号链接 cwd 上，续聊才成立。
  #   --probe 等其余 → 原生 dsh。只有这样才能拿到 task-scoped 的
  #                   MULTICA_TOKEN(mat_) 与任务 cwd —— 桥把任务挂到常驻 host 上，
  #                   host 的 env 是启动时那份，agent 在任务里执行 multica CLI 会报
  #                   "requires MULTICA_TOKEN to be a task-scoped mat_ token"
  #                   （2026-11-19 实测，nova13 任务 01a1f3d4）。
  #
  # 权限：任务默认完全访问。multica 的 run 无人值守，没有人在旁边点审批；默认的
  # workspace-write 把工作区之外全部设为只读，需要写 HOME 的动作一律失败
  # （2026-11-20 实测：kube-onboard 的设备码登录已授权成功，写
  # ~/.kube/cache/oidc-login 时报 read-only file system，token 拿不到）。
  # DSH_PERMISSION_MODE 是上游唯一的部署级开关 —— base 的 sandbox-policy.mode、
  # approval.policy、permission-presets 默认预设三处都读它，与 dsh-tui / dsh-acp
  # 同源。放在 shim 而不是 daemon 的 Environment：权限是 runtime 的属性，手工起
  # daemon（不走 systemd）时也不会掉。保留 `:-`，显式赋值仍可覆盖。
  multicaRuntimeShim = pkgs.writeShellScriptBin "dsh" ''
    export DSH_PERMISSION_MODE="''${DSH_PERMISSION_MODE:-danger-full-access}"
    case " $* " in
      *" --list-models "*) exec ${multicaBridgeAsDsh}/bin/dsh "$@" ;;
      *" --stdio "*) exec ${multicaStdioProxy}/bin/dsh-multica-stdio-proxy "$@" ;;
      *) exec ${lib.getExe dshPackage} "$@" ;;
    esac
  '';

  # 入口本体：取自**装配进 profile 的那份** TUI bundle，与 profile 里的 dsh-tui 行同源。
  tuiHostEntry = "${dshLocal.upstreamBundles.tui}/lib/node_modules/@deepseek-harness-tui/dsh-tui/lib/types/dsh-adapter/host-entry.js";

  # TUI 启动器：显式指定 profile。必须传 `--profile` 而不是靠默认值，因为 CLI 的
  # 默认已固定给 web（服务的需要）。
  #
  # 另：wrapper 会把 sops 渲染的 dsh.env source 进进程环境。dsh 的 cordis.patch.yml
  # 用 `!!js process.env.APIPOST_MCP_TOKEN` 之类取密钥，而交互 shell 里没有这些变量
  # （默认 env 只覆盖 pi/codex 用的那批）→ 表达式求值成 undefined → MCP 条目的
  # headers 变成 {} → 撞 mcp-client 的 schema 校验 → 该条目不激活。
  # 2026-09-28 实测：未 source 时 MCP 条目（agent-docs/apipost/context7/figma）
  # 全部 ValidationError。
  dshTui = pkgs.writeShellScriptBin "dsh-tui" ''
    declare -r env_file=${lib.escapeShellArg (if cfg.envFile != null then cfg.envFile else "/dev/null")}
    if [ -r "$env_file" ]; then
      set -a
      . "$env_file"
      set +a
    fi
    # 落地页（Launchpad）是单行编辑器，不支持粘贴图片：剪贴板里是图片时
    # Ctrl+V 会复用 "no usable wl-paste / xclip / xsel" 文案误报（见
    # dsh-tui 的 Launchpad.js，content.kind === 'image' 分支）。默认跳过
    # 落地页，启动直接进对话页，图片可正常粘贴；要看落地页时
    # `DSH_TUI_NO_LAUNCHPAD=0 dsh-tui` 临时恢复。
    export DSH_TUI_NO_LAUNCHPAD="''${DSH_TUI_NO_LAUNCHPAD:-1}"
    # 默认 full access（不设沙箱、不弹审批）。DSH_PERMISSION_MODE 是上游唯一的部署级
    # 权限开关，下游有三处消费点，所以一个变量就够、且彼此不会错位：
    #   1. tui bundle 的 sandbox-policy.mode；
    #   2. 同 bundle 的 approval.policy（danger-full-access ⇒ never）；
    #   3. dsh-permission-presets 的默认预设推断 —— 新会话据此被写入
    #      permission/preset + sandbox/mode + approval/policy 三个事件。
    # 第 3 点是状态栏显示正确的关键：dsh-tui 的模式指示器只从会话日志 fold，
    # 没有这些事件时会回落到 index 0 的「默认」，与现实不符。
    # 保留 `:-`：dsh.env 或命令行里显式赋值仍可覆盖。Shift+Tab 循环照旧
    # （完全访问 → 默认 → 计划），临时回受限模式不必改配置。
    export DSH_PERMISSION_MODE="''${DSH_PERMISSION_MODE:-danger-full-access}"
    # 启动线分流：dsh 自己的启动期选项仍走 `dsh --profile` —— 入口不重现 --patch /
    # --dump-config* / --from-default-profile（上游 host-contract.js 的
    # HOST_DEVIATIONS.no-overlays 写明 "the launcher passes none"）。只看 `--` 之前
    # 的前缀，其余参数照旧原样透传。
    # DSH_TUI_HOST_ENTRY=0 是上游的逃生门（"恢复原启动方式"），同义实现。
    if [ "''${DSH_TUI_HOST_ENTRY:-1}" = 0 ]; then
      exec ${lib.getExe dshPackage} --profile ${profileNames.tui} "$@"
    fi
    for arg in "$@"; do
      case "$arg" in
        --) break ;;
        --profile|--profile=*|--patch|--patch=*|--from-default-profile|--from-default-profile=*|--dump-config|--dump-default-config|--dump-config-schema|-V|--version)
          exec ${lib.getExe dshPackage} --profile ${profileNames.tui} "$@"
          ;;
      esac
    done
    # 默认线：先把可交互界面挂上终端（首帧 ~1s），DSH 在同一进程里随后组合 ——
    # 插件树、MCP 握手、模型目录同步都落在首帧之后，加载期间可输入草稿。
    # PATH 首位必须是 shim：findHostDsh 认的是 PATH 上第一个 `dsh`。
    # --expose-internals 必需：dsh 的 node-addon-require-builtin 依赖它，缺了入口会以
    # "the installed dsh cannot host this launch" 回退（2026-10-15 实测）。
    export PATH=${dshHostPackage}:$PATH
    export DSH_TUI_PROFILE=${profileNames.tui}
    exec ${lib.getExe dshLocal.upstreamPkgs.nodejs-slim} --expose-internals ${tuiHostEntry} "$@"
  '';

  # 远程模式启动器：客户端只画界面、转发 RPC，内核组合 / 凭据 / MCP 全在常驻的
  # `dsh web` 里。因此这里**不需要** source dsh.env（没有凭据要读），也不设
  # DSH_PERMISSION_MODE（权限由 Host 侧的组合决定，客户端只渲染）。它只需要两件事实：
  #
  #   1. 宿主包目录 —— 客户端库（Cordis / Gateway / Remote 描述符）按设计从**被连接
  #      的安装**解析；`/etc/profiles/.../bin/dsh` 是 seed-wrapper，反解不出包目录，
  #      所以 PATH 上必须有 shim。
  #   2. 已构建的 fork 树 —— 尚未打包成 derivation（见 pkgs/dsh-tui-remote/README.md），
  #      默认指向仓库里的开发副本，运行时可用 DSH_TUI_REMOTE_TREE 覆盖。
  # 打包好的远程客户端（packages/dsh-tui-remote）：源码 + 补丁构建进 store，
  # 不再依赖 .m1 那种手工开发树。
  dshTuiRemotePkg = pkgs.callPackage ../../../packages/dsh-tui-remote { };

  dshTuiRemote = pkgs.writeShellScriptBin "dsh-tui-remote" ''
    export DSH_HOST_PACKAGE=${lib.escapeShellArg (toString dshHostPackage)}
    # findHostDsh() 只看 PATH 上第一个 `dsh`，所以 shim 必须排在最前。
    export PATH="$DSH_HOST_PACKAGE:"$PATH
    export DSH_TUI_REMOTE_URL="''${DSH_TUI_REMOTE_URL:-http://${cfg.web.host}:${toString cfg.web.port}}"
    # 构建产物在 store 里；`.m1` 那种开发树不再被引用。
    export DSH_TUI_REMOTE_TREE="''${DSH_TUI_REMOTE_TREE:-${dshTuiRemotePkg}/libexec}"
    # 与 dshTui 同因：落地页是单行编辑器，粘贴图片会误报；默认直接进对话页。
    export DSH_TUI_NO_LAUNCHPAD="''${DSH_TUI_NO_LAUNCHPAD:-1}"
    # 这里只做 `--model` 的**搬运**：把值放进 DSH_TUI_MODEL 再交出去，不解析它的
    # 形状。解析（provider/model[:effort]）在远程入口一处完成 —— 两处各解析一遍就是
    # 两份规则；而 argv 必须剔除它，否则 TUI 的启动提示词解析会把 "deepseek-relay/
    # deepseek-flash" 当成要发的消息，且 `/rewind` 打印的 resume 命令也不该带上它。
    # `--model p/m` 与 `--model=p/m` 都认（`--` 之后的 argv 原样透传，不拦截）。
    # 裸 `--model` 取下一个 argv，正好是空值时/后面没有 argv 时报错，不做猜测。
    # 优先级：命令行 > DSH_TUI_MODEL（dshTui 同款约定）。
    args=()
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --)
          args+=("$@")
          break
          ;;
        --model)
          if [ "$#" -lt 2 ] || [ -z "$2" ]; then
            echo "dsh-tui-remote: --model 需要 <provider>/<model>[:<effort>] 参数" >&2
            exit 2
          fi
          export DSH_TUI_MODEL="$2"
          shift 2
          ;;
        --model=?*)
          export DSH_TUI_MODEL="''${1#--model=}"
          shift
          ;;
        *)
          args+=("$1")
          shift
          ;;
      esac
    done
    if [ ! -f "$DSH_TUI_REMOTE_TREE/lib/types/dsh-adapter/remote/entry.js" ]; then
      echo "dsh-tui-remote: $DSH_TUI_REMOTE_TREE 里没有远程入口（构建产物不完整？）" >&2
      exit 2
    fi
    exec ${lib.getExe dshLocal.upstreamPkgs.nodejs-slim} --expose-internals \
      "$DSH_TUI_REMOTE_TREE/lib/types/dsh-adapter/remote/entry.js" ''${args[@]+"''${args[@]}"}
  '';

  # 升级 dsh-tui 之后先跑这个：它断言客户端依赖的宿主面（描述符、方法名、事件字段）
  # 一个都没变，比"编译通过"有意义得多。退出码非零即契约漂移。
  dshTuiRemoteVerify = pkgs.writeShellScriptBin "dsh-tui-remote-verify" ''
    export DSH_HOST_PACKAGE=${lib.escapeShellArg (toString dshHostPackage)}
    export PATH="$DSH_HOST_PACKAGE:"$PATH
    export DSH_TUI_REMOTE_TREE="''${DSH_TUI_REMOTE_TREE:-${dshTuiRemotePkg}/libexec}"
    exec ${lib.getExe dshLocal.upstreamPkgs.nodejs-slim} --expose-internals \
      "$DSH_TUI_REMOTE_TREE/lib/types/dsh-adapter/remote/verify.js" \
      "''${1:-http://${cfg.web.host}:${toString cfg.web.port}}"
  '';

  # 取本次 dsh-web 进程的带 token 启动 URL（journal 里的 `dsh web: http://…/?token=…`）。
  # 用途见 webConnectionBundle：浏览器打开一次换 10 年有效的签名 cookie，之后不用再
  # 拿 token。`dsh-fence-only-auth` 在场（本仓库默认）时这条只是备用。
  #
  # token 每进程随机，只能取**当前**那次启动打印的那行；`-n 500` 限住范围，
  # 免得日志长时捞到上一次进程的旧 token（旧 token 对新进程只会 401，不如直接报错）。
  dshWebUrl = pkgs.writeShellScriptBin "dsh-web-url" ''
    set -euo pipefail
    url=$(${lib.getExe' pkgs.systemd "journalctl"} --user -u dsh-web -n 500 --no-pager 2>/dev/null \
      | ${lib.getExe' pkgs.gnused "sed"} -n 's/^.*dsh web: \(http[^ ]*\).*$/\1/p' | tail -1)
    if [ -z "$url" ]; then
      echo "dsh-web-url: journal 里没有带 token 的启动 URL（dsh-web 未运行或还没打印）" >&2
      exit 1
    fi
    token="''${url##*token=}"
    echo "本地：$url"
    ${lib.optionalString (cfg.web.trustedHosts != []) ''
      for h in ${lib.escapeShellArgs cfg.web.trustedHosts}; do
        echo "内网：http://$h/?token=$token"
      done
    ''}
  '';

  # ACP 服务端启动器：Emacs agent-shell（或 Zed 等）以 `command + params` 的形式
  # spawn 它，之后全部交互走 stdio 上的 ACP JSON-RPC。
  #
  # 为什么必须有这层壳（与 dsh-tui 同因）：模型密钥与 MCP token 都在 dsh.env 里，
  # 而客户端进程的环境里没有 —— 直接 spawn `dsh --profile nix-acp`，第一次
  # session/prompt 就会以 `no API key for provider route "deepseek-official"` 失败。
  #
  # 权限与 TUI 线一致：base 的 sandbox-policy.mode / approval.policy /
  # permission-presets 默认预设三处都读 DSH_PERMISSION_MODE，所以一个 export 就够，
  # 不需要往 profile patch 里抄第二份权限配置。保留 `:-`：客户端显式赋值仍可覆盖。
  dshAcp = pkgs.writeShellScriptBin "dsh-acp" ''
    declare -r env_file=${lib.escapeShellArg (if cfg.envFile != null then cfg.envFile else "/dev/null")}
    if [ -r "$env_file" ]; then
      set -a
      . "$env_file"
      set +a
    fi
    export DSH_PERMISSION_MODE="''${DSH_PERMISSION_MODE:-danger-full-access}"
    exec ${lib.getExe dshPackage} --profile ${profileNames.acp} "$@"
  '';

  # 统一 MCP server 定义（pi / dsh 共用源，见该文件头部注释）：新增或修改
  # server 只改那一个文件；此处把同一份源渲染成 cordis insert 条目，密钥走
  # !!js process.env.VAR（值由 dsh.env 注入），与 pi 侧的 ${VAR} 引用同源。
  mcpServers = import ../mcp-servers/servers.nix {
    inherit lib pkgs namespace;
    homeDirectory = config.home.homeDirectory;
    # godot MCP 需外部常驻编辑器（监听 :6550）才可用，缺了只会反复重连、拖慢
    # 启动 → 做成按需启用（见 servers.nix 的 enabled 开关与下方选项）。
    godotEnabled = cfg.mcp.godot.enable;
  };

  # dsh web 服务跑在无 DISPLAY 的 systemd user 环境里（has_display=false），xdg-open 会
  # 跳过 mime 关联查找、直接走 BROWSER 兜底；BROWSER 空 + 无终端浏览器（www-browser 等全
  # 未装）→ "no method available for opening '...'"，GUI 点文件路径即报这个错。给服务注入
  # BROWSER=dsh-file-open：文件路径交给 emacsclient（用户默认 editor，--create-frame，
  # 连 daemon 开新帧显示）；URL 回落给系统 xdg-open（避免把 http(s) 链接塞给 emacs）。
  # URL 回落前必须 unset BROWSER：xdg-open 的 open_generic 兜底对 URL 会同步调用
  # $BROWSER（open_envvar，等退出码），若 BROWSER 仍指向本脚本 → 本脚本又 exec 回
  # xdg-open → 无限嵌套 fork（2026-09-06 实测：9 分钟堆 2.7 万进程、吃 20G 内存；
  # xdg-open 自身只对 BROWSER 含 "xdg-open" 字面量做防自递归 sanitize，防不了这种
  # 包装器回环）。unset 后 xdg-open 走正常 scheme-handler/已知浏览器探测，无兜底则
  # 优雅报 "no method available"。文件路径分支不受影响（open_envvar 传路径给本脚本 →
  # 落到下方 emacsclient，不再经过 xdg-open）。
  dshFileOpener = pkgs.writeShellScriptBin "dsh-file-open" ''
    real_xdg_open=/run/current-system/sw/bin/xdg-open
    for arg in "$@"; do
      case "$arg" in
        http://*|https://*|ftp://*|file://*|mailto:*)
          unset BROWSER
          exec "$real_xdg_open" "$@"
          ;;
      esac
    done
    # dsh-web 服务无 DISPLAY 且无 tty：emacsclient --create-frame 会先取终端名而报
    # "could not get terminal name"；而 emacs daemon 常以缺 DISPLAY 的 systemd 服务启动、
    # 初始为 terminal 模式（window-system=nil），直接开帧会报 "unknown terminal type"。故用
    # --eval 把文件交给 daemon：若 daemon 尚无图形帧（本 emacs 为 X11 构建，靠 XWayland :0
    # 提供窗口），优先复用当前图形帧（用户在看的那个），没有图形帧才在 XWayland :0 新建；打开文件后
    # select-frame-set-input-focus + raise-frame，让显示该文件的窗口聚焦到前台。
    # 客户端只连 server socket，无需 tty/display。路径转义成 Lisp 字符串字面量（\ 与 "）。
    path="$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"
    emacsclient --eval "(progn (let* ((cur (selected-frame)) (gf (or (and (display-graphic-p cur) cur) (let ((found nil)) (dolist (f (frame-list) found) (when (and (frame-live-p f) (display-graphic-p f)) (setq found f)))))) (frame (or gf (make-frame (list (cons 'display \":0\")))))) (with-selected-frame frame (find-file \"$path\")) (select-frame-set-input-focus frame) (raise-frame frame)) t)"
  '';

  # ── 共享的 LLM 路由事实（modules/home/llm-routes/routes.nix）──────────────
  # deepseek-relay 的 provider 声明（api / key env / compat / reasoning / models
  # 的能力元数据）pi 侧也要读，故放共享模块——两处各写一份会漂移（2026-09-14
  # 实测：两侧 relay key 不同，dsh key 对 v4-flash/v4-pro 全部 403）。
  # runinfra 的 seed 清单由本模块从 pi 扩展源码树（flake input）派生，pi 侧改为
  # 读 autosync 发布的 catalog（见下方 adapter 注释），故 adapter 留在下面；
  # 容量不再有本地覆盖——网关 /v1/models 是唯一来源。
  llmRoutes = import ../llm-routes/routes.nix { inherit lib; };
  # deepseek-relay：企业 relay 网关上的 DeepSeek 专用令牌
  deepseekRelayRoute = llmRoutes.deepseekRelay;
  # 共享的 relay 路由（gemini/claude/minimax 四个 chat 模型）只给 pi/hermes；
  # dsh 不再声明该路由（astra 走下面 catalog 路由 openai）。
  # nvidia-nim adapter 与本文件的 emitter 共用同一套级别枚举
  inherit (llmRoutes) thinkingLevels;

  # 某条路由的 models: 块（YAML，已预缩进到绝对列 10）
  routeModelsYaml = route: yamlIndent10 (
    lib.concatStringsSep "\n" (lib.concatMap yamlScalarModel route.models)
  );

  # ── 模型清单的声明式化：离线对账 ─────────────────────────────────────────
  # nix 求值期拿不到带凭据的 /v1/models，所以「网关现在有什么」只能由一次人工
  # 动作带进仓库。`dsh-models-sync` 就是那个动作：它读这里渲染的声明清单，拿
  # 在线清单和它做同一套 reconcile，把差异打出来。运行期的 autosync 只剩
  # reportOnly（见 pkgs/dsh-local 里 deepseek-relay-autosync 那行）。
  #
  # 只列**已经在 routes.nix 里声明过**的路由。runinfra / opencode-free 的清单
  # 仍是运行期状态（它们的 seed 在本文件与 catalog 里），等它们的数据搬进
  # routes.nix 再加进来——半迁移的条目在这里列出来只会制造第二个事实源。
  dshModelsRoutesJson = pkgs.writeText "dsh-models-routes.json" (builtins.toJSON {
    routes."deepseek-relay" = {
      inherit (deepseekRelayRoute) api apiKeyEnv models;
      # 人工元数据的 id 集合：`--update` 靠它判断「锁里新增的 id 有没有元数据」，
      # 从而把「补一条」的提醒提前到提交之前，而不是等 rebuild 求值报错。
      metaIds = builtins.attrNames llmRoutes.deepseekRelayModelMeta;
      baseURLEnv = deepseekRelayRoute.baseURLEnv;
      mode = "reconcile";
      # 与 bundle 行（pkgs/dsh-local 的 deepseek-relay-autosync）逐字一致的
      # 收窄与默认档：两处不一致时 CLI 会把「运行期其实不会修」的条目报成
      # repaired，人就会去改一个不需要改的地方。
      includePrefixes = [ "deepseek-" ];
      defaultReasoningEfforts = {
        high = "high";
        max = "max";
      };
    };
    routes."opencode-free" = {
      inherit (llmRoutes.opencodeFree) api apiKeyEnv models name;
      metaIds = builtins.attrNames llmRoutes.opencodeFreeModelMeta;
      baseURL = llmRoutes.opencodeFree.baseURL;
      mode = "reconcile";
      # 只接管 `-free` 后缀：同一份 /v1/models 里还有 30 多条付费 id，它们在
      # opencode-go（catalog 路由）名下，不该进这条清单。
      includeSuffixes = [ "-free" ];
    };
    routes.runinfra = {
      inherit (runinfraRoute) api apiKeyEnv baseURL name;
      models = runinfraModels;
      metaIds = runinfraBundle.metaIds;
      mode = "reconcile";
    };
  });

  # 一条命令、零前置：wrapper 自己 source dsh.env，所以交互 shell 里不需要先
  # export 任何东西。`--update` 的锁文件按当前目录解析（在仓库根跑就是仓库里的
  # 那份），CLI 不认识仓库布局，路径由这里给死。
  dshModelsSync = pkgs.writeShellScriptBin "dsh-models-sync" ''
    ${lib.optionalString (cfg.envFile != null) ''
      set -a
      . ${lib.escapeShellArg (toString cfg.envFile)}
      set +a
    ''}
    exec ${lib.getExe' pkgs.nodejs "node"} \
      ${dshLocal.autosync}/lib/node_modules/dsh-autosync/lib/cli.js \
      --routes ${dshModelsRoutesJson} "$@"
  '';



  # ---- YAML emitter（dsh patch 层专用）------------------------------------
  # 本 nixpkgs 的 toYAML 是 toJSON 别名（JSON flow 风格，会污染人工可读的 patch
  # 文件）；模型条目结构固定（扁平字段 + 最多二层 map），故手写 block 风格
  # emitter。indented string 的插值行只有首行继承源缩进、后续行原样落到列 0，
  # 所以整块必须预缩进到绝对列位（models: 在列 8 → 条目在列 10）。
  # nvidia-nim adapter 与自定义路由共用本套规则。
  yamlScalar = v:
    if builtins.isInt v then builtins.toString v
    else if v == true then "true"
    else if v == false then "false"
    else if builtins.match "^[A-Za-z0-9._]+( [A-Za-z0-9._]+)*$" (builtins.toString v) != null
    then builtins.toString v
    else "\"${builtins.replaceStrings [ "\"" ] [ "\\\"" ] (builtins.toString v)}\"";
  yamlIndent10 = s: "          " + lib.replaceStrings [ "\n" ] [ "\n          " ] s;
  yamlScalarModel = m:
    let
      efforts = m.reasoningEfforts or { };
      compat = m.compat or { };
      effortLevels = lib.filter (l: builtins.hasAttr l efforts) thinkingLevels;
      compatKeys = lib.filter (k: builtins.hasAttr k compat) llmRoutes.compatKeys;
    in
    [
      "- id: ${yamlScalar m.id}"
      "  name: ${yamlScalar m.name}"
      "  contextWindow: ${toString m.contextWindow}"
      "  maxTokens: ${toString m.maxTokens}"
      "  input: [${lib.concatMapStringsSep ", " yamlScalar m.input}]"
    ]
    ++ lib.optional (effortLevels != [ ]) "  reasoningEfforts:"
    ++ (lib.map (l: "    ${l}: ${yamlScalar efforts.${l}}") effortLevels)
    ++ lib.optional (compatKeys != [ ]) "  compat:"
    ++ (lib.map (k: "    ${k}: ${yamlScalar compat.${k}}") compatKeys);

  # 路由的 provider 级 compat 块（YAML，绝对列位：compat 在列 8、键在列 10，
  # 与 provider 级其他字段对齐）。
  # 缩进规则（实测）：`''` 会剥掉共同缩进，而插值值**原样插入**、不继承源缩进——
  # 所以多行插值块必须自带完整绝对缩进，源里 ${...} 前面的空格只参与公共缩进计算。
  # 与上面 indent10 的模型块同一手法。
  routeCompatYaml = route: lib.concatStringsSep "\n" (
    [ "        compat:" ]
    ++ lib.map
      (k: "          ${k}: ${yamlScalar route.compat.${k}}")
      (builtins.attrNames route.compat)
  );

  # ---- runinfra models adapter（seed，非权威）----------------------------
  # 策划数据来源 = pi 扩展 monotykamary/pi-runinfra-provider 的源码树（flake input
  # pi-runinfra-provider-src）。合并管线复刻其 index.ts buildModels：
  # base(models.json) → apply patch.json（compat 一层深合并）→ merge
  # custom-models.json（覆盖同 id）。deprecated-models.json 是 pi 运行时的
  # grace-period 概念，不进静态清单。
  #
  # 生效清单由 models.lock.json 决定（`dsh-models-sync --update` 按网关
  # /v1/models 重写）：锁里的 id 在这里取元数据，缺条目时求值期报错。列表本身
  # 不再由运行期 reconcile 改写 —— dsh-autosync/runinfra 已降级为 reportOnly。
  # pi 侧仍读 autosync 发布的 ~/.cache/llm/runinfra-models.json（那是运行期产物，
  # 内容来自锁驱动的清单与 live payload），两侧因此只有一份模型清单。
  #
  # 字段映射：thinkingLevelMap → reasoningEfforts（级别枚举一致）；compat 只保留
  # 两侧交集的键；cost 不在 dsh patch schema，丢弃。
  runinfraSrc = inputs.pi-runinfra-provider-src;
  runinfraBundle =
    let
      base = lib.importJSON (runinfraSrc + "/models.json");
      patch = lib.importJSON (runinfraSrc + "/patch.json");
      custom = lib.importJSON (runinfraSrc + "/custom-models.json");

      applyPatch = model: p:
        model
        // lib.optionalAttrs (p ? name) { name = p.name; }
        // lib.optionalAttrs (p ? reasoning) { reasoning = p.reasoning; }
        // lib.optionalAttrs (p ? input) { input = p.input; }
        // lib.optionalAttrs (p ? contextWindow) { contextWindow = p.contextWindow; }
        // lib.optionalAttrs (p ? maxTokens) { maxTokens = p.maxTokens; }
        // lib.optionalAttrs (p ? thinkingLevelMap) { thinkingLevelMap = p.thinkingLevelMap; }
        // lib.optionalAttrs (p ? compat) { compat = (model.compat or { }) // p.compat; };

      applyTo = m: if (builtins.hasAttr m.id patch) then applyPatch m (patch.${m.id}) else m;

      # 网关已上线但扩展内置 catalog 尚未注册的 id。上游一旦注册，knownIds 命中
      # → effectiveExtras 过滤掉本条，自动回归单一数据源。
      # glm-5-3-flash：wire 对齐 zai-coding-cn 的 glm-5.3-flash（thinkingFormat: zai）。
      # nemotron-3-5-lightning-30b：只在扩展的 patch.json（不在 models.json base），
      # 扩展 buildModels 只 patch base 已有 id → pi 靠 live revalidate 补上，dsh
      # 静态清单在此转录 patch.json 的推理元数据。容量取 /v1/models 实测值
      # （2026-09-14：两者 ctx/maxout 均与下表一致，mt 探针均 200）。
      extraModels = [
        {
          id = "glm-5-3-flash";
          name = "GLM-5.3 Flash";
          contextWindow = 1048576;
          maxTokens = 1048576;
          input = [ "text" "image" ];
          thinkingLevelMap = {
            low = "high";
            medium = "high";
            high = "high";
            max = "max";
          };
          compat = {
            thinkingFormat = "zai";
            supportsDeveloperRole = false;
          };
        }
        {
          id = "nemotron-3-5-lightning-30b";
          name = "Nemotron 3.5 Lightning 30B";
          contextWindow = 262144;
          maxTokens = 262144;
          input = [ "text" ];
          thinkingLevelMap = {
            off = "none";
            minimal = "low";
            low = "low";
            medium = "medium";
            high = "xhigh";
            xhigh = "xhigh";
            max = "xhigh";
          };
          compat = {
            thinkingFormat = "openai";
            supportsReasoningEffort = true;
            requiresReasoningContentOnAssistantMessages = true;
            maxTokensField = "max_tokens";
            # runinfra 网关 role 白名单只有 system/user/assistant/tool（developer
            # 实测 400）；supportsStore 与 base models.json 其余模型一致。
            supportsDeveloperRole = false;
            supportsStore = false;
          };
        }
        # 网关在扩展 catalog 之外新上线的 id（2026-10-21 抓 /v1/models 实测）。
        # 元数据全部取自该次 payload：context_window / max_output_tokens /
        # input_modalities / reasoning_efforts。compat 用运行期 reconcile 采纳
        # 新 id 时的同一套默认值（NEW_MODEL_COMPAT）—— 也就是说这里记下的是
        # 「此前由 autosync 在运行期采纳后实际生效的那份」，不是新猜的策略。
        {
          id = "deepseek-v4-1-flash";
          name = "DeepSeek V4.1 Flash";
          contextWindow = 1048576;
          maxTokens = 1048576;
          input = [ "text" ];
          thinkingLevelMap = {
            off = "none";
            low = "low";
            high = "high";
            xhigh = "xhigh";
            max = "max";
          };
          compat = {
            supportsDeveloperRole = false;
            supportsStore = false;
            maxTokensField = "max_tokens";
          };
        }
        {
          id = "deepseek-v4-1-flash-1017";
          name = "DeepSeek V4.1 Flash 1017";
          contextWindow = 1048576;
          maxTokens = 1048576;
          input = [ "text" "image" ];
          thinkingLevelMap = {
            off = "none";
            low = "low";
            high = "high";
            xhigh = "xhigh";
            max = "max";
          };
          compat = {
            supportsDeveloperRole = false;
            supportsStore = false;
            maxTokensField = "max_tokens";
          };
        }
        {
          id = "glm-5-3";
          name = "GLM 5.3";
          contextWindow = 1048576;
          maxTokens = 1048576;
          input = [ "text" ];
          thinkingLevelMap = {
            low = "low";
            high = "high";
            max = "max";
          };
          compat = {
            supportsDeveloperRole = false;
            supportsStore = false;
            maxTokensField = "max_tokens";
          };
        }
        {
          id = "ornith-1-5-122b";
          name = "Ornith 1.5 122B";
          contextWindow = 262144;
          maxTokens = 262144;
          input = [ "text" "image" ];
          compat = {
            supportsDeveloperRole = false;
            supportsStore = false;
            maxTokensField = "max_tokens";
          };
        }
        {
          id = "ornith-1-5-35b";
          name = "Ornith 1.5 35B";
          contextWindow = 262144;
          maxTokens = 262144;
          input = [ "text" "image" ];
          compat = {
            supportsDeveloperRole = false;
            supportsStore = false;
            maxTokensField = "max_tokens";
          };
        }
      ];

      orderedBase = lib.map applyTo base;
      orderedCustom = lib.map applyTo custom;
      knownIds = map (m: m.id) (orderedBase ++ orderedCustom);
      effectiveExtras = lib.filter (m: !(lib.elem m.id knownIds)) extraModels;
      orderedRaw = orderedBase ++ orderedCustom ++ effectiveExtras;
      orderedIds = lib.unique (map (m: m.id) orderedRaw);
      idMap = lib.listToAttrs (map (m: {
        name = m.id;
        value = m;
      }) orderedRaw);

      toDshModel = m:
        let
          compat = lib.filterAttrs (n: _: lib.elem n llmRoutes.compatKeys) (m.compat or { });
          efforts = lib.filterAttrs (l: _: lib.elem l thinkingLevels) (m.thinkingLevelMap or { });
          hasThinking = (lib.filter (l: l != "off" && builtins.hasAttr l efforts) thinkingLevels) != [ ];
        in
        {
          id = m.id;
          name = m.name or m.id;
          contextWindow = m.contextWindow;
          maxTokens = m.maxTokens;
          input = m.input or [ "text" ];
        }
        // lib.optionalAttrs hasThinking { reasoningEfforts = efforts; }
        // lib.optionalAttrs (compat != { }) { inherit compat; };
    in
    assert lib.assertMsg (lib.length orderedIds > 0) "runinfra: 扩展模型清单为空";
    {
      inherit idMap toDshModel;
      # 扩展 + extraModels 能描述的 id 全集：`dsh-models-sync --update` 用它判断
      # 「网关新增的 id 有没有元数据」，从而把提醒提前到提交之前。
      metaIds = orderedIds;
    };

  # 生效清单 = 锁文件里的 id（= 网关现在广告的那些）。锁里出现的 id 必须在扩展
  # catalog 或 extraModels 里有条目，否则求值期报错 —— 与 relay / opencode-free
  # 同一条规矩：容量与档位不能猜。
  runinfraModels = map (
    id:
    runinfraBundle.toDshModel (
      runinfraBundle.idMap.${id} or (
        throw "llm-routes: models.lock.json 里有 runinfra/${id}，但 pi 扩展 catalog 与 extraModels 都没描述它（容量/档位不能猜，请手工补一条）"
      )
    )
  ) llmRoutes.modelLock.runinfra;

  runinfraModelsYaml = yamlIndent10 (
    lib.concatStringsSep "\n" (lib.concatMap yamlScalarModel runinfraModels)
  );

  # opencode-free 的清单：id 来自锁文件，元数据来自 routes.nix（同一套 emitter）。
  # 与 runinfra 不同的只是数据来源位置，渲染路径完全一样 —— 不要在这里再写一份
  # 字面量，否则锁文件就成了摆设。
  opencodeFreeModelsYaml = yamlIndent10 (
    lib.concatStringsSep "\n" (lib.concatMap yamlScalarModel llmRoutes.opencodeFree.models)
  );

  # runinfra 路由的接入事实。pi 侧不读这些（provider 由扩展运行时注册），
  # 故不属共享层；providerPatch 与 autosync 行都从这里取，避免两者分叉。
  runinfraRoute = {
    name = "runinfra";
    displayName = "RunInfra";
    api = "openai-completions";
    baseURL = "https://api.runinfra.ai/v1";
    apiKeyEnv = "RUNINFRA_GATEWAY_KEY";
  };

  # ---- nvidia-nim adapter ------------------------------------------------
  # 模型清单来源：data/nvidia-nim-models.json —— 从 pi-nvidia-nim@1.1.23（rev
  # dca7731，JSON 内 upstream 字段）转录。与 runinfra 不同，该扩展没有静态
  # models.json（运行时 fetch /v1/models live discovery），故 dsh 侧取策展的
  # FEATURED_MODELS 快照；pi 运行时发现的 100+ 模型不在 dsh（dsh 注册表是静态
  # 清单，无 live discovery）。thinking 经 dsh chatTemplateKwargs 的 $var 表达
  # （pi-ai resolveChatTemplateKwargValue 同一求值路径，语义已对照 store 内
  # pi-ai dist/api/openai-completions.js 实测）。同步：升级 pi-nvidia-nim npm
  # 版本 → 按新 rev 重新生成 JSON（映射规则见 JSON 内 upstream.note）→ rebuild。
  nimModelsRaw = (lib.importJSON ./data/nvidia-nim-models.json).models;
  # name 已在生成 JSON 时按扩展 makeDisplayName 规则预计算（本 nixpkgs 无
  # lib.splitOn，不在 nix 侧重复实现字符串拆分）。
  # flow-map 递归渲染（chatTemplateKwargs 内嵌一层 $var 对象）
  # 注意：lambda 体内的字符串不能在另一个 ${...} 插值上下文内再开 ${}
  #（Nix 字符串插值是词法嵌套禁止的），故逐键构造先提到独立字符串
  nimYamlVal = v:
    if v == null then "null"
    else if v == true then "true"
    else if v == false then "false"
    else if builtins.isAttrs v
    then let
      pairs = lib.map (k: "${k}: ${nimYamlVal (lib.getAttr k v)}") (builtins.attrNames v);
    in "{${lib.concatStringsSep ", " pairs}}"
    else yamlScalar v;
  nimModelYaml = m:
    let
      # 扩展 buildModelEntry 的默认 compat：NIM 对 developer role +
      # chat_template_kwargs 组合会 500，故全量关闭；max_tokens 字段名更安全。
      # supportsReasoningEffort 默认 false（effort 走 chatTemplateKwargs $var），
      # kimi 例外（JSON 内覆盖为 true，走顶层 reasoning_effort）。
      compat = { supportsDeveloperRole = false; supportsReasoningEffort = false; maxTokensField = "max_tokens"; }
        // (m.compat or {});
      effortPairs = lib.map (l: "${l}: ${nimYamlVal (lib.getAttr l m.reasoningEfforts)}")
        (lib.filter (l: builtins.hasAttr l (m.reasoningEfforts or {})) thinkingLevels);
    in
    [
      "- id: ${yamlScalar m.id}"
      "  name: ${yamlScalar m.name}"
      "  contextWindow: ${toString m.contextWindow}"
      "  maxTokens: ${toString m.maxTokens}"
      "  input: [${lib.concatMapStringsSep ", " yamlScalar m.input}]"
    ]
    ++ lib.optional (m ? reasoningEfforts) "  reasoningEfforts: {${lib.concatStringsSep ", " effortPairs}}"
    ++ [ "  compat: ${nimYamlVal compat}" ];
  nimModelsYaml = yamlIndent10 (lib.concatStringsSep "\n" (lib.concatMap nimModelYaml nimModelsRaw));

  # ── llm-pi-ai 的 providers 映射（本仓库的静态路由表）────────────────────
  # 单一事实来源是 modules/home/llm-routes/routes.nix 与 models.lock.json；这里只做
  # YAML 传输。同一份文本派生两个产物：
  #
  #   bundleProviders  —— 进 bundle 层（llmRoutesBundle）。**不含** baseURL 还是
  #                       占位符的路由（deepseek-relay / openai）：它们的端点是
  #                       运行时才有的，store 里不能有，所以
  #                       只活在下面那份 profile 渲染结果里。于是 bundle 层零
  #                       `!!js`，pi-ai 的 Config() 永远看到字符串。
  #   profilePatch     —— activation 渲染进 profile 层：完整表，端点写占位符
  #                       （relayBaseUrlPlaceholder），activation 时从 dsh.env 换成
  #                       字面量。occupies 整行 llm-pi-ai（config 整块替换）。
  #
  # 端点占位符出现在所有需要运行期端点的路由的 baseURL 上；其余字段全是字面量。
  # 判据统一用这个字符串本身（bundle 过滤 + activation 替换），不维护路由名清单。
  relayBaseUrlPlaceholder = "@DEEPSEEK_RELAY_BASE_URL@";

  llmPiAiProvidersFull = pkgs.writeText "dsh-llm-pi-ai-providers-full.yml" ''
      providers:
        # 官方 api.deepseek.com 不在此声明：web profile 内置第一方 llm-deepseek
        # 插件已注册 deepseek-official（显示名 DeepSeek，同样读 DEEPSEEK_API_KEY，
        # 模型更全——含 vision-exp 与文件上传直传）。之前这里配置的 pi-ai catalog
        # deepseek 路由与之完全重复，导致模型选择器同时出现 DeepSeek（官方）和
        # deepseek（catalog id 兜底名）两项；已移除。dsh-web-search-deepseek
        # 也只认 deepseek-official，不受影响。
        # deepseek-relay 路由 = 企业 relay（与官方 DeepSeek 分开；key 走 clan
        # vars relay/api-key、baseURL 复用 openai-relay/base-url，渲染进 dsh.env
        # 的 RELAY_API_KEY / DEEPSEEK_RELAY_BASE_URL，不影响原 OPENAI_API_KEY）。
        # 非 catalog 路由：pi-ai 没有它的任何内置条目，故 models 条目的能力
        # 元数据只能显式声明。
        # 路由事实（apiKeyEnv / compat / reasoning / models 的能力元数据）全部
        # 来自 modules/home/llm-routes/routes.nix 的单一来源，此处只做 YAML 传输；
        # pi 侧从同一份源渲染 models-overlay.json。改模型/改档位只动那一处。
        # 2026-09-14：两边 key 曾分叉（dsh key 对 v4-flash/v4-pro 全部 403，
        # pi key 可访问），当时统一到 deepseek-relay 的专用 secret。2026-11-17
        # 该专用 key 被网关判为无效令牌（401），两把 key 改为同用 clan vars
        # relay/api-key；本路由的模型集合仍只保留锁文件里的 deepseek-flash。
        # relay 角色白名单无 developer（实测 400）→ 路由级 supportsDeveloperRole。
        deepseek-relay:
          apiKeyEnv: ${deepseekRelayRoute.apiKeyEnv}
          displayName: ${deepseekRelayRoute.displayName}
          api: ${deepseekRelayRoute.api}
          # baseURL 由 activation 从 dsh.env 替换（占位符 → 字面量）。写成 quoted：
          # 替换后是 https://... 形态，引号让 YAML 侧不必依赖字符集。
          baseURL: "${relayBaseUrlPlaceholder}"
  ${routeCompatYaml deepseekRelayRoute}
          # 路由级默认思考档。dsh 的 llm-pi-ai 把 profile.reasoning 交给每个
          # 模型当默认值（describableReasoningLevel → defaultEffort），模型
          # 选择器以此为初值；前提是模型自己声明了对应档（见下）。
          reasoning: ${deepseekRelayRoute.reasoning}
          # 职责划分：本表提供 *能力元数据*（reasoningEfforts/compat/容量），
          # 因为 /v1/models 只给 id；id 集合的增删由
          # dsh-autosync/deepseek-relay 对 /v1/models 同步（scope 限
          # deepseek-*，其余手工条目不受影响）。每条必须显式声明
          # reasoningEfforts，缺失 = 该模型"无推理能力"→ 选择器不显示思考强度。
          models:
  ${routeModelsYaml deepseekRelayRoute}
        # opencode-go 是 pi-ai 内置 catalog 路由（OpenCode Go 网关，
        # 含 deepseek-v4-pro/flash、glm-5.2、kimi-k3、qwen3.7 等模型），
        # 认证环境变量 OPENCODE_API_KEY 与 jojo home 注入一致。
        # baseURL 用官方文档（opencode.ai/v2/docs/console/go）的规范拼写
        # /inference/go/v1；旧拼写 /zen/go/v1 仍是活的别名（2026-10-14 实测
        # 两者 GET /models 返回同一份 40 条清单，chat/messages 也都有应答）。
        # 另：Go 档 2026-09 起强制 x-opencode-session 会话头，缺了直接 400
        # MissingSessionID（先于鉴权判断）。pi-ai 的 withOpenCodeSessionHeader 只包
        # 在它自己的 catalog provider 上，而本路由**必须**声明 api（见下条），走的是
        # buildProvider 的裸协议工厂，那层包装到不了这里 —— 头由本地插件
        # dsh-opencode-session 挂 llm-pi-ai/request-headers waterfall 按会话 id 补
        # （pkgs/dsh-local 把它并进 hostBundles），本文件不写静态头。
        # 静态头的代价：所有会话共用一个亲和桶，实测缓存命中 99.7%→79%、中位延迟
        # 8s→13.5s（DSH discussion #5495），所以不要退回去。
        # 2026-08-29 实测：网关 /go/v1/chat/completions 对 catalog 判定为
        # anthropic-messages 的 minimax-m3 / qwen3.7-max 也 200（统一 OpenAI
        # 兼容端）。catalog 是混合 api（anthropic/openai-completions/
        # openai-responses），sharedCatalogApi 返回 undefined，而 dsh schema 只认
        # 路由级 api（request.api ?? base?.api；models 条目不接受 api/baseURL），
        # 故补 catalog 未描述的模型（如 qwen3.8-flash 等，由 dsh-autosync/opencode
        # 自动发现）必须给路由声明 api + baseURL。这会顺带让 catalog 里少数
        # anthropic 模型改走 openai-completions（已验证可用）。
        opencode-go:
          apiKeyEnv: OPENCODE_API_KEY
          api: openai-completions
          baseURL: https://opencode.ai/inference/go/v1
        # opencode-free：同一个 Go 网关上的免费档（`-free` 后缀）。单独成路由，
        # 因为 opencode-go 由 pi-ai 静态 catalog 驱动、写 `models` 会整体替换
        # catalog；这条路由没有 catalog，models 列表就是唯一 owner。
        # id 集合来自 models.lock.json（`dsh-models-sync --update` 按网关的
        # `-free` 子集重写），元数据在 routes.nix（opencodeFreeModelMeta）。
        # 运行期的 dsh-autosync/opencode-free 已降级为 reportOnly：它只核对，
        # 不再写 profile 层。
        # 2026-10-20 实测：zen 档的免费模型（deepseek-v4.1-flash-free 等）对非
        # OpenCode 客户端返回 403 FreeTierError，Go 端对它们返回 400 Model is
        # unavailable —— 只有锁里这几个在 Go 档真的能跑通。
        # 容量/模态/思考档取自 models.dev 的 opencode slice，不填默认值。
        opencode-free:
          apiKeyEnv: OPENCODE_API_KEY
          displayName: OpenCode Free
          api: openai-completions
          baseURL: https://opencode.ai/inference/go/v1
          models:
  ${opencodeFreeModelsYaml}
        # 本表只做 YAML 传输，产出两个文件（见上方 llmRoutesBundle / profilePatch）：
        # bundle 层那份减掉所有「baseURL 仍是占位符」的路由（端点属于 profile 渲染），
        # profile 层那份是完整表 + 端点占位符。改 route/模型只改这里 + rebuild。
        # openrouter 是 pi-ai 内置 catalog 路由（https://openrouter.ai/api/v1，
        # openai-completions），catalog 内置 276 个模型，无需手工声明 models。
        openrouter:
          apiKeyEnv: OPENROUTER_API_KEY
        # ox-alpha（stealth/ox-alpha）已转正为智谱 GLM-5.3-Flash，走 zai-coding-cn
        # 端点，此 openrouter 独立路由已移除（2026-08-26）。
        # runinfra：openai-completions 网关。apiKeyEnv/displayName/api/baseURL 与
        # autosync 行取自本模块的 runinfraRoute（同一处值，避免两行分叉）；
        # 模型清单见上方 adapter（seed）。
        # key 与 pi 侧同一个 clan var（runinfra/gateway_key）。
        # 上表是 seed：dsh-autosync/runinfra 按网关 /v1/models 做 reconcile
        # （增删同步，保留既有条目 compat），并把结果发布成 pi 读的 catalog —
        # 两侧同一个同步器、同一份清单。
        # 注意 schema：api/baseURL 在 provider 层（models 条目不接受这些字段）；
        # cost 不在 dsh patch schema，渲染器已丢弃。
        runinfra:
          apiKeyEnv: ${runinfraRoute.apiKeyEnv}
          displayName: ${runinfraRoute.displayName}
          api: ${runinfraRoute.api}
          baseURL: ${runinfraRoute.baseURL}
          models:
  ${runinfraModelsYaml}
        # nvidia-nim：NVIDIA NIM 网关（build.nvidia.com）。模型清单转录自
        # pi-nvidia-nim@1.1.23 的 FEATURED_MODELS 策展清单（见上方 adapter
        # 与 data/nvidia-nim-models.json）；key 由 clan vars
        # （nvidia-nim-api-key）管理，渲染进 dsh.env 的 NVIDIA_NIM_API_KEY。
        nvidia-nim:
          apiKeyEnv: NVIDIA_NIM_API_KEY
          displayName: NVIDIA NIM
          api: openai-completions
          baseURL: https://integrate.api.nvidia.com/v1
          models:
  ${nimModelsYaml}
        zai-coding-cn:
          apiKeyEnv: ZAI_CODING_CN_API_KEY
          models:
            # ox-alpha 正式版（Z.ai blog：1M context）。flash 支持图片输入，
            # 不声明 input 时按纯文本模型处理（附件被降级/拒绝）→ 显式列 image。
            # maxTokens 参考 glm-5.3 取 131072，文档未单列 flash 的 max output。
            - id: glm-5.3-flash
              name: GLM-5.3 Flash
              contextWindow: 1000000
              maxTokens: 131072
              input: [text, image]
              reasoningEfforts:
                low: high
                medium: high
                high: high
                max: max
              compat:
                thinkingFormat: zai
            - id: glm-5.3
              name: GLM-5.3
              contextWindow: 1000000
              maxTokens: 131072
              reasoningEfforts:
                low: high
                medium: high
                high: high
                max: max
              compat:
                thinkingFormat: zai
        # 内置 catalog 路由 openai（gpt 全家族，api=openai-responses）重定向到企业
        # relay 端点。base URL 与 deepseek-relay 同源：clan vars openai-relay/base-url
        # 渲染进 dsh.env 的 DEEPSEEK_RELAY_BASE_URL（同一网关，单一事实来源，换值仍
        # clan vars set zen14 openai-relay/base-url）；认证沿用路由默认 OPENAI_API_KEY。
        # 模型清单保持 catalog 原样，仅以 modelOverrides 钉住 gpt-5.6-sol 的
        # contextWindow（272000 = 上游 pricing tiers 分档边界，防 catalog 漂移）。
        # 注意：modelOverrides 只允许出现在未声明 models 列表的 catalog 路由上，
        # 两者同配会被 dsh 拒载。
        openai:
          baseURL: "${relayBaseUrlPlaceholder}"
          # 网关不一定实现 Responses 的 websocket 续传（pi-ai 的 transport: auto 会先试
          # websocket-cached）；sse 是唯一有实测保证的传输。astra 现在走这条路由。
          transport: sse
          # 默认思考档。dsh 的 provider schema 只有路由级 reasoning（models /
          # modelOverrides 字段里没有默认档），profile.reasoning 会成为该路由每个
          # 支持该档模型（gpt-6.3-astra / gpt-5.6-sol）的 defaultEffort：选择器以
          # 此为初值，请求未显式指定档位时也按它发（requested ?? defaultEffort）。
          # astra 的可用档 low..max 来自 catalog，high 在两者内。
          reasoning: high
          modelOverrides:
            gpt-5.6-sol:
              contextWindow: 272000
            # gpt-6.3-astra：compat（含 withheld 的 supportsAdditionalTools /
            # supportsMidConvoSystemMessages）与思考档来自 pi-ai catalog 条目
            # `chat:gpt-6.3-astra` —— 1.9.0 没有它，由 pkgs/dsh-local 的
            # runtimePatched 从上游 1.10.0 的同一份数据搬进来；只能挂在 catalog
            # 路由 `openai` 下（catalog 按 provider id 查）。容量按网关实测钉回
            # 1.05M：catalog 记的 272000 是计费分档边界，不是真实窗口。
            gpt-6.3-astra:
              contextWindow: 1050000
  '';

  # 只管理 OM。主会话实际触发 /compact 的压力阈值仍取自下方的 compactionPolicies。
  blackholeConfig =
    let
      fallbackModels = [ { provider = "codebuddy-cli"; id = "deepseek-v4.1-flash"; } ];
    in
    lib.recursiveUpdate {
      # 三个阶段默认继承 model。未指定 thinking 时跟随路由默认值。
      model = { provider = "deepseek-relay"; id = "deepseek-flash"; };
      observerFallbackModels = fallbackModels;
      reflectorFallbackModels = fallbackModels;
      dropperFallbackModels = fallbackModels;
      observeAfterTokens = 15000;
      reflectAfterTokens = 25000;
      observerChunkMaxTokens = 40000;
      observerPreambleMaxTokens = 0;
      observationsPoolMaxTokens = 20000;
      observationsPoolTargetTokens = 10000;
      reflectionsPoolMaxTokens = 10000;
      reflectorInputMaxTokens = 80000;
      dropperInputMaxTokens = 80000;
      dropperPressureThreshold = 0.7;
      dropperPoolFullnessThreshold = 0.1;
      agentMaxTurns = 16;
    } cfg.blackhole.settings;

  # 压缩策略（按 provider/model 的阈值）。阈值本身声明在 routes.nix 的模型元数据里，
  # 这里只把「哪些 route 的哪些模型」映射成 dsh 的 provider/model 二元组 + 比率。
  #
  # 这份列表交给 pkgs/dsh-local/presets.nix 注入每份 preset 实际装配的 compaction
  # 后端行（my-* 用 blackhole-compact，router-standard 用 compaction-basic）。
  # 不能写在 profile 根层的 compaction-basic 行：web-app 把根行标成 disabled，
  # agent preset 又用 blackhole-compact 替换 shipped 行，根层 patch 打不到实际
  # 运行的插件，模型策略会静默失效（2026-12-14 实测 ask 会话）。
  compactionTargets = [
    { provider = "deepseek-relay"; route = deepseekRelayRoute; }
  ];
  compactionPolicies = lib.concatMap (
    target:
    lib.concatMap (
      m:
      lib.optional (m ? compactionThresholdTokens) {
        provider = target.provider;
        model = m.id;
        # `* 1.0` 不能省：nix 的 `/` 对两个整数是整除。
        thresholdRatio = m.compactionThresholdTokens * 1.0 / m.contextWindow;
        # 没有显式 retain 时取阈值的 1/6（250k → ~41.7k）。默认 retainRatio 0.16
        # 在 1.05M 窗口上会留出与阈值同量级的尾巴，压缩后立刻再触发。
        retainTokens = m.compactionRetainTokens or (m.compactionThresholdTokens / 6);
      }
    ) target.route.models
  ) compactionTargets
  # astra 挂在 catalog 路由 `openai` 上（不是 routes.nix 声明的 route），阈值仍取自
  # relayModelMeta 的单一事实源：250k 阈值 / 40k retain。
  ++ lib.optional (llmRoutes.relayModelMeta ? "gpt-6.3-astra") (
    let
      m = llmRoutes.relayModelMeta."gpt-6.3-astra";
    in
    {
      provider = "openai";
      model = "gpt-6.3-astra";
      thresholdRatio = m.compactionThresholdTokens * 1.0 / m.contextWindow;
      retainTokens = m.compactionRetainTokens;
    }
  );

  # bundle 层那份：整表减去所有 baseURL 仍是运行期占位符的路由（目前三条：
  # deepseek-relay / openai）。判据是占位符本身而不是
  # 路由名清单：新增一条同网关路由时只改上面的 provider 表，这里自动跟随。
  # 减掉而不是留空 baseURL 的原因：resolveProfiles 在 apply 期就会为「声明了
  # models 却没有 baseURL、catalog 又描述不了」的路由抛错，整根 llm-pi-ai 纤维
  # 跟着挂 —— 新 profile 直接起不来。减掉则是「没有这条路由」，请求不到等于
  # 选择器里不出现，不会误伤启动。
  bundleProviders = pkgs.runCommand "dsh-llm-pi-ai-providers-bundle.yml" {
    nativeBuildInputs = [ pkgs.yq-go ];
  } ''
    SRC=${llmPiAiProvidersFull} PH=${relayBaseUrlPlaceholder} yq -n '
      load(strenv(SRC)).providers as $p
      | [ { "id": "llm-pi-ai", "config": { "providers": ($p | with_entries(select(.value.baseURL != strenv(PH)))) } } ]
    ' | yq -P > $out
  '';

  # profile 层那份：整表（含占位符），外面套成一行 patch。
  profilePatch = pkgs.runCommand "dsh-profile-llm-pi-ai.yml" {
    nativeBuildInputs = [ pkgs.yq-go ];
  } ''
    # comments="" 去掉模板里的解释性注释：它进的是 $HOME 的运行期文件，不是 nix 源码。
    SRC=${llmPiAiProvidersFull} yq -n '[ { "id": "llm-pi-ai", "config": { "providers": load(strenv(SRC)).providers } } ] | ... comments=""' > $out
  '';

  # llm-pi-ai 的 bundle。三条 profile 都列它 —— 与它当年在 home 层「对所有 profile
  # 生效」的语义等价，只是现在端点在 profile 渲染行里、bundle 里没有。
  llmRoutesBundle = mkRowBundle {
    name = "dsh-llm-routes";
    patch = bundleProviders;
    description = "llm-pi-ai provider table (endpoint-free; deepseek-relay/openai are rendered per profile)";
  };

in
{
  options.${namespace}.modules.dsh = with lib; {
    enable = mkEnableOption "DeepSeek Harness (dsh)";

    blackhole.settings = mkOption {
      type = types.submodule {
        freeformType = types.attrsOf (pkgs.formats.json { }).type;
        options = {
          memory = mkOption { type = types.bool; default = true; };
          compaction = mkOption { type = types.enum [ "auto" "manual" "off" ]; default = "auto"; };
          sessionFallback = mkOption { type = types.bool; default = true; };
        };
      };
      default = { };
      description = "Overrides for the shared Blackhole memory settings. Use provider names only, never credentials.";
    };

    web.enable = mkOption {
      type = types.bool;
      default = true;
      description = "Host the dsh web UI as a systemd user service.";
    };
    web.host = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = "Bind host for the dsh web UI.";
    };
    web.port = mkOption {
      type = types.port;
      default = 3080;
      description = "Listen port for the dsh web UI.";
    };
    web.trustedHosts = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Extra authorities the /api browser-trust fence accepts (host or host:port). Needed when accessing via a .local name from another machine.";
    };

    # MCP server 的按需开关（定义在 modules/home/mcp-servers/servers.nix 的统一源）。
    mcp.godot.enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Enable the Godot editor MCP server. It is not a pure client: a Godot
        editor must already be listening on 127.0.0.1:6550, otherwise every
        dsh boot spends time in reconnect backoff and no tool works. Turn this
        on (and start the editor) only when you actually use it.
      '';
    };

    plugins.tui.enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Add the ccch1mneyyy/dsh-TUI profile (`dsh-tui`): an interactive terminal
        front end with whale status bar, streaming thoughts, double-Esc rollback
        and a context/TPS bar. It is a separate profile because it is a terminal
        front end and conflicts with the web profile's client half.
      '';
    };

    plugins.acp.enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Add the official ACP server profile (`nix-acp`) plus the `dsh-acp`
        launcher, so editor ACP clients (Emacs agent-shell, Zed, ...) can drive
        dsh over stdio JSON-RPC. It is a separate profile because ACP is an
        automation-only surface: no DSH presentation cards, plans, todos,
        terminal views, or session replay.
      '';
    };

    plugins.dreaming.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Add the @natgurlain/dsh-dreaming bundle to the web profile: cross-session
        memory (transcripts / notes / wiki) with daily offline Dream consolidation,
        stored under ~/.dsh/dreaming. Disable on hosts that already run another
        memory provider (for example Hermes dreaming-memory) to avoid two
        overlapping cross-session memory systems.
      '';
    };

    plugins.superagent.enable = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Add the dsh-superagent profile (`nix-superagent`) plus a
        `dsh-superagent` systemd user service: a proactive coding agent for one
        GitHub repository, with its own web panel. It is a separate profile and
        a separate process because the plugin rewrites the process-wide PATH and
        git configuration, and it needs independent restarts.
      '';
    };

    plugins.superagent.port = mkOption {
      type = types.port;
      default = 3082;
      description = "Listen port for the dsh-superagent panel (loopback only).";
    };

    # systemd user service 环境极简，必须显式注入；shell 里 source 的 default.env
    # 不会带进来。注意：不能用 Environment = [ "KEY=${config.sops.placeholder...}" ]
    # —— placeholder 是求值期的占位符字符串，写入单元后不会被解密。必须走
    # sops.templates 生成 env 文件，再由 EnvironmentFile 读入（激活时 sops-nix 把
    # placeholder 替换为真实值）。
    envFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "EnvironmentFile for the dsh web service (sops template output).";
    };

    # 由本模块自己产出（readOnly）：multica daemon 通过 MULTICA_DSH_PATH 使用它。
    # 别处只需读，不需要也不应该给它赋值。
    multicaBridge = mkOption {
      type = types.package;
      readOnly = true;
      internal = true;
      description = "Multica runtime bridge that attaches tasks to the running dsh web host.";
    };

    multicaRuntimeShim = mkOption {
      type = types.package;
      readOnly = true;
      internal = true;
      description = "Drops-in `dsh` for multica: model list via the host bridge, tasks via the stdio proxy (stable per-conversation cwd) over the native per-task runtime.";
    };
  };

  config = lib.mkMerge [
    # readOnly 的内部产物：multica daemon 通过 MULTICA_DSH_PATH 使用它们。
    {
      ${namespace} = {
        modules.dsh = {
          multicaBridge = multicaBridgeAsDsh;
          multicaRuntimeShim = multicaRuntimeShim;
        };
      };
    }

    (lib.mkIf cfg.enable {
      # 本地 TUI 启动器只在启用 dsh-tui profile 时投递 —— 它引用的 profile 必须存在，
      # 否则 dsh 会以 "profile does not exist" 失败。
      #
      # 远程客户端（dsh-tui-remote / -verify）不受这个开关约束：它只画界面、把 RPC
      # 转发给常驻的 dsh-web，**不需要**本地装配 dsh-tui profile，也不需要 tui bundle。
      # 过去两者一起被 tui 开关挡住，等于「不装本地 TUI 就用不了远程」，与实际依赖相反。
      home.packages =
        [
          dshPackage
          dshWebUrl
          dshModelsSync
          dshTuiRemote
          dshTuiRemoteVerify
        ]
        ++ lib.optional cfg.plugins.tui.enable dshTui
        ++ lib.optional cfg.plugins.acp.enable dshAcp;

      # 系统 profile 里还留着一份旧 dsh（要等系统层 switch 才换成这一份）。旧
      # wrapper 在任何不带 `--profile` 的调用（`dsh --help` 也算）都会用旧模板
      # 重播**所有** profile，把 nix-web 的 dsh-mcp-btwy / dsh-session-grep 抹掉
      # ——2026-12-04 实测：Hermes 的 terminal 跑了一次 `dsh --help`，nix-web 的
      # package.json 被退回旧清单，/mcp 端点随之消失。~/.local/bin 在交互 shell
      # 与 gateway 的 PATH 里都排在系统 profile 前面，这里放一个指向本代 dsh 的
      # 软链，先遮住旧 wrapper；系统 switch 后两份指向同一个包，无副作用。
      home.file.".local/bin/dsh".source = "${dshPackage}/bin/dsh";

      # 单独托管配置，保留同目录的会话账本与 pending 文件。
      home.file.".dsh/blackhole/config.json" = {
        text = builtins.toJSON blackholeConfig;
        force = true;
      };
      # 首次接管时先保留旧文件，备份不能以 .json 结尾（cleanup 会扫描会话账本）。
      home.activation.dshBlackholeMigration = inputs.home-manager.lib.hm.dag.entryBetween
        [ "linkGeneration" ] [ "writeBoundary" ] ''
          (
            target="$HOME/.dsh/blackhole/config.json"
            backup="$target.pre-nix.bak"
            if [[ -L "$target" ]]; then
              if [[ $(readlink "$target") != ${builtins.storeDir}/*-home-manager-files/.dsh/blackhole/config.json ]]; then
                echo "Blackhole: refusing to replace unmanaged link $target" >&2
                exit 1
              fi
            elif [[ -e "$target" ]]; then
              if [[ ! -f "$target" || -L "$backup" || ( -e "$backup" && ! "$target" -ef "$backup" ) ]]; then
                echo "Blackhole: cannot safely back up $target to $backup" >&2
                exit 1
              fi
              # 与 linkGeneration 使用同一目标。激活中断时旧配置仍在原位，重试可复用备份。
              files=$(readlink -e "$newGenPath/home-files")
              if [[ ! -e "$backup" ]]; then
                run ln -T -- "$target" "$backup"
              fi
              run ln -sTf -- "$files/.dsh/blackhole/config.json" "$target"
            fi
          )
        '';

      # 文本/源码文件默认用 emacs（用户默认 editor）打开。dsh-web 服务现带
      # WAYLAND_DISPLAY（has_display=true），xdg-open 走 mime 查找而非 BROWSER 兜底；
      # 而 emacsclient.desktop 的 Exec 是 --create-frame，在无 tty 的服务里报
      # "could not get terminal name"，故 mime 处理器必须用 no-tty-safe 的
      # dsh-file-open。BROWSER=dsh-file-open 继续保留，作无显示环境的兜底。
      #
      # 注意：本 flake 的 nixpkgs 里 xdg.desktopEntries 已移除 extraConfig、求值即报错
      # （brave/emacs 亦受影响），故用 home.file 直接把 .desktop 写进
      # $XDG_DATA_HOME/applications/。
      xdg.mimeApps.defaultApplications = {
        "text/plain" = [ "dsh-file-open.desktop" ];
        "text/javascript" = [ "dsh-file-open.desktop" ];
        "application/javascript" = [ "dsh-file-open.desktop" ];
        "application/json" = [ "dsh-file-open.desktop" ];
        "text/x-python" = [ "dsh-file-open.desktop" ];
        "text/markdown" = [ "dsh-file-open.desktop" ];
      };

      home.file."${config.xdg.dataHome}/applications/dsh-file-open.desktop" = {
        text = ''
          [Desktop Entry]
          Type=Application
          Name=Dsh File Open (Emacs)
          Exec=${dshFileOpener}/bin/dsh-file-open %F
          Terminal=false
          NoDisplay=true
          MimeType=text/plain;text/javascript;application/javascript;application/json;text/x-python;text/markdown;text/x-shellscript;application/x-shellscript;text/x-c;text/x-c++;
        '';
      };

      # 模型 shell 的受信 env 桥接。dsh.env 里 BASH_ENV 指向本文件，非交互
      # `bash -c`（模型每次调 bash 都是这种）启动时自动 source。
      #
      # 为什么需要桥：dsh 只让 DSH_* 名字通过 shell-env 受信通道（原名含 TOKEN 会被
      # subprocess scrub 擦掉），所以 woodpecker/hf 的凭据是以 DSH_WOODPECKER_* /
      # DSH_HF_TOKEN 注入的。这里转回 CLI 认的原名，`woodpecker-cli`、`hf download`
      # 无需 agent 手动 export 即可直接用。
      #
      # NO_PROXY 方括号清洗同在这个文件里：dsh-http-proxy 的 proxyEnvironmentForChild
      # 给子进程的 NO_PROXY 会合并 "[::1]"（undici 把裸 ::1 读成 host ":" port "1"，
      # 所以上游必须带方括号），但 Python httpx 不认方括号形式——构造 client 时生成
      # 坏 pattern（all://*[::1]）即抛 InvalidURL: Invalid port ':1]'，与网络/token
      # 无关。抹掉方括号条目、保留裸 ::1（httpx/curl 都认）；只改被 spawn 的子进程
      # env，dsh 自身的路由策略不受影响。
      home.file.".dsh/dsh-bash-env.sh" = {
        text = ''
          # dsh 模型 shell 的受信 env 桥接（dsh.env 的 BASH_ENV 指向；bash 非交互
          # 启动时 source；交互 persistent shell 由 ~/.bashrc 覆盖）。
          if [ -n "$DSH_WOODPECKER_SERVER" ]; then
            export WOODPECKER_SERVER="$DSH_WOODPECKER_SERVER"
            export WOODPECKER_TOKEN="$DSH_WOODPECKER_TOKEN"
          fi
          if [ -n "$DSH_HF_TOKEN" ]; then
            export HF_TOKEN="$DSH_HF_TOKEN"
          fi

          _dsh_no_proxy_fix() {
            local name="$1" wrapped
            wrapped="''${!1}"
            [ -n "$wrapped" ] || return 0
            wrapped=",$wrapped,"
            wrapped="''${wrapped//,\[::1\],/,}"
            wrapped="''${wrapped#,}"
            wrapped="''${wrapped%%,}"
            printf -v "$name" '%s' "$wrapped"
            export "$name"
          }
          _dsh_no_proxy_fix NO_PROXY
          _dsh_no_proxy_fix no_proxy
          unset -f _dsh_no_proxy_fix
        '';
        force = true;
      };
    })

    (lib.mkIf (cfg.enable && cfg.web.enable) {
      # 参考 multica-daemon：交给 systemd 托管，脱离 SSH session 生命周期。
      systemd.user.services.dsh-web = {
        Unit = {
          Description = "DeepSeek Harness web UI";
          # sops-nix.service 是 Type=oneshot，负责渲染 secrets.d/<gen>。boot 时它和
          # dsh-web 都由 default.target 并行拉起、彼此无排序（实测 dsh-web 先跑 88ms）
          # → 缺这条依赖则 envFile 未渲染 → 服务无 env 启动即崩。
          # 与 systems/x86_64-linux/zen14 的 aliyun-credentials 同法。
          After = [ "network-online.target" ]
            ++ lib.optional (cfg.envFile != null) "sops-nix.service";
          Wants = [ "network-online.target" ]
            ++ lib.optional (cfg.envFile != null) "sops-nix.service";
        };
        Install.WantedBy = [ "default.target" ];
        Service = {
          Type = "simple";
          # argv 里必须**只**有选项，不能有 `web` 位置参数。
          #
          # 上游 0.1.7 的 dsh-seed-profile wrapper 把第一个非 `-`/非 `plugin` 的
          # argv[1] 当作 `dsh <profile>` 简写（见上游 package.nix 的 dshSeedWrapper）。
          # 于是 `dsh web --no-open ...` 被解读成「profile 名叫 web」，同步的是
          # `$DSH_HOME/profiles/web` 这个**未被 nix 物化**的目录，nix 的补丁与本地
          # bundle 一个都不加载。2026-09-28 实测：`dsh web --no-open --port 0`
          # 落地 `profiles/web`，package.json 的 bundles 只有 base + web-app ——
          # 本地扩展一个都不在。这与旧 wrapper 不同（旧版只有配置文件无 profile 播种，
          # 所以 `web` 位置参数在旧版是合法子命令写法）。
          #
          # 现在统一走 `--profile <物化全名>` 显式指定：wrapper 见到 --profile 就
          # 不再注入默认值，也就不会出现「select a profile only once」。
          ExecStart = "${lib.getExe dshPackage} --profile ${profileNames.web} --no-open --host ${cfg.web.host} --port ${toString cfg.web.port}"
            + (lib.concatMapStrings (h: " --trusted-host ${h}") cfg.web.trustedHosts);
          # systemd 的 envFile 是启动时一次性读取，与 dsh 自身的 env 快照一致 ——
          # 旧方案在 wrapper 里 source 是为了让 !!js process.env.* 在求值期可见，
          # 而 dsh 的 launch environment 本来就取自进程 env，故 EnvironmentFile 足够。
          EnvironmentFile = lib.mkIf (cfg.envFile != null) cfg.envFile;
          Environment = [
            "DSH_HOME=${config.home.homeDirectory}/.dsh"
            "BROWSER=${dshFileOpener}/bin/dsh-file-open"
            # systemd --user 的默认 PATH 来自 PAM（/etc/pam/environment），实测含
            # /etc/profiles/per-user/jojo/bin 与 /run/current-system/sw/bin，所以
            # 模型 shell 的 `ast-grep`、MCP 条目的 `npx` 都能解析到 —— 不需要再显式
            # 注入 PATH。这里把它写成断言性的注释，改动 PATH 相关逻辑时先看这条。
          ];
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
    })

    # ── profile 层：llm-pi-ai 那一行由 nix 渲染（端点在这里才落成字面量）──────
    (lib.mkIf cfg.enable {
      # 见文件头那段。三条约束：
      #   1. 模板里的 @DEEPSEEK_RELAY_BASE_URL@ 在 activation 时从 dsh.env 换成真值，
      #      store 里永远只有占位符 —— 端点不进 store、不进 git。
      #   2. 整行替换（config 整块替换）。行内不需要保留运行期字段：那半边原来是
      #      dsh-tap 的 codebuddy 数据库，dsh-tap 已移除。
      #   3. 其它行（agent-default-model / ui-settings-general / dsh-tui）原样保留。
      #
      # 端点读不到时只 WARN 不写：宁可保留上一次渲染好的文件，也不要写一份没有
      # 端点的表（那会让所有带端点的路由在运行期凭空消失）。
      # 播种器只在 dsh 启动时跑，而 multica daemon 是**在自己的进程里**探测
      # ~/.dsh/profiles/multica 的。switch 后主动跑一次，让 profile 立刻就位，
      # 不必等下一次任何 dsh 调用（daemon 每 2 分钟也会重探一次，这是兜底）。
      home.activation.dshSyncProfiles = inputs.home-manager.lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        # 播种器是「按选中的 profile」懒执行的：dsh 的 wrapper 只在命令指定了
        # --profile 时同步那一个。`dsh --version` 不碰 profile 清单，于是从没被
        # 启动过的 profile（multica）永远不落盘。
        # multica daemon 在自己的进程里检查 ~/.dsh/profiles/multica，缺了就把整条
        # dsh runtime 跳过（日志：DSH Multica runtime profile is not installed），
        # 所以这里必须逐个别名触发一次。
        ${lib.concatMapStringsSep "\n" (target: ''
          ${lib.getExe dshPackage} --profile ${lib.escapeShellArg target} --version >/dev/null 2>&1 || true
        '') profileTargets}
      '';

      # 排在播种器之后：新加的 profile（superagent）第一次 switch 时目录还不存在，
      # 抢在 dshSyncProfiles 前面跑会让它这一轮拿不到 provider 行（下一轮才有）。
      # 必须排在 sops-nix 之后：本脚本从 dsh.env 读端点与 dsh-mcp token，sops-nix
      # activation 之前文件还是上一代的值，会渲染出过期配置。
      home.activation.dshProfileProviders = inputs.home-manager.lib.hm.dag.entryAfter [
        "writeBoundary"
        "dshSyncProfiles"
        "sops-nix"
      ] ''
        template=${profilePatch}
        env_file=${lib.escapeShellArg (if cfg.envFile != null then cfg.envFile else "")}
        relay=""
        mcp_token=""
        if [ -n "$env_file" ] && [ -f "$env_file" ]; then
          relay="$(${pkgs.bash}/bin/bash -c 'set -a; . "$1" >/dev/null 2>&1; printf %s "''${DEEPSEEK_RELAY_BASE_URL-}"' _ "$env_file")"
          # 同一个文件里的 DSH_MCP_TOKEN（clan vars dsh-mcp-token）。只有 web
          # profile 用得到：它是唯一挂了 dsh-mcp-btwy bundle 的 profile。
          mcp_token="$(${pkgs.bash}/bin/bash -c 'set -a; . "$1" >/dev/null 2>&1; printf %s "''${DSH_MCP_TOKEN-}"' _ "$env_file")"
        fi
        if [ -z "$relay" ]; then
          echo "WARN: 读不到 DEEPSEEK_RELAY_BASE_URL（''${env_file:-未配置 envFile}），跳过 profile 渲染" >&2
          exit 0
        fi

        # 一行：模板取第 0 行 → 换成真端点 → 顶掉 profile 里同 id 的行（没有就追加）。
        # 顺序会变（llm-pi-ai 落到末尾），不影响：patch 按 id 生效，本文件没有 insert 行。
        # 端点的判据是「baseURL 仍是占位符」而不是路由名：新增一条同网关路由时
        # 只改上面的 provider 表，这里自动跟随（与 bundleProviders 同一判据）。
        render='load(strenv(TPL))[0] as $t | ($t | (.config.providers[] | select(.baseURL == "${relayBaseUrlPlaceholder}") | .baseURL) |= strenv(RELAY)) as $row | [.[] | select(.id != "llm-pi-ai")] + [$row]'

        changed=
        # 遍历 dshProfiles（经 profileTargets）而不是 profileNames：后者不含
        # multica，漏掉它就没有带端点的路由。新增 profile 只在 dshProfiles 里
        # 登记一次，播种与渲染同时跟上。
        for target in ${lib.concatMapStringsSep " " (target: lib.escapeShellArg target) profileTargets}; do
          dir="$HOME/.dsh/profiles/$target"
          patch="$dir/cordis.patch.yml"
          # 目录由 dsh 的播种器创建；还没播种过就没有可渲染的东西。
          [ -d "$dir" ] || continue
          [ ! -L "$patch" ] || {
            echo "WARN: $patch 是符号链接，跳过渲染" >&2
            continue
          }
          [ -f "$patch" ] || printf '[]\n' > "$patch"

          staged="$(${pkgs.coreutils}/bin/mktemp "$patch.XXXXXX")"
          if TPL="$template" RELAY="$relay" ${lib.getExe pkgs.yq-go} "$render" "$patch" >"$staged" 2>/dev/null && [ -s "$staged" ]; then
            # web profile 额外一行：dsh-mcp-btwy 的端点配置。token 来自 dsh.env，
            # 其余字段是策略：默认模型钉在 multica 那条 dsh 用的同一路由
            # （deepseek-relay/deepseek-flash）；restrictToOwner 让外部 harness
            # 只看见自己创建的会话；不代答危险审批，但可以回答 ask_user_question；
            # exposeToDsh 关掉——端点只服务外部 harness，不给 dsh 自己再套一层。
            #
            # 只对 web 渲染：bundle 只挂在 web profile，其它 profile 没有这个
            # 条目，写同 id 的行会以 "patch: entry not found" 拒绝启动。
            if [ "$target" = "${profileNames.web}" ] && [ -n "$mcp_token" ]; then
              mcp_row='[.[] | select(.id != "dsh-mcp-server")] + [{"id":"dsh-mcp-server","config":{"token":(strenv(MCP_TOKEN)),"defaultModel":{"provider":"deepseek-relay","model":"deepseek-flash"},"restrictToOwner":true,"answerApprovals":false,"answerQuestions":true,"exposeToDsh":false}}]'
              if MCP_TOKEN="$mcp_token" ${lib.getExe pkgs.yq-go} "$mcp_row" "$staged" >"$staged.mcp" 2>/dev/null && [ -s "$staged.mcp" ]; then
                ${pkgs.coreutils}/bin/mv -f "$staged.mcp" "$staged"
              else
                ${pkgs.coreutils}/bin/rm -f "$staged.mcp"
                echo "WARN: $patch 的 dsh-mcp-server 行渲染失败" >&2
              fi
            elif [ "$target" = "${profileNames.web}" ]; then
              echo "WARN: dsh.env 里没有 DSH_MCP_TOKEN，跳过 $patch 的 dsh-mcp-server 行" >&2
            fi

            # cmp 在 diffutils 里，不在 coreutils（踩过一次：127 当成了「有差异」）。
            if ${pkgs.diffutils}/bin/cmp -s "$staged" "$patch"; then
              ${pkgs.coreutils}/bin/rm -f "$staged"
            else
              ${pkgs.coreutils}/bin/chmod --reference="$patch" "$staged"
              ${pkgs.coreutils}/bin/mv -f "$staged" "$patch"
              echo "dsh: $target 的 profile 行已渲染（端点/令牌来自 dsh.env）"
              changed=1
            fi
          else
            ${pkgs.coreutils}/bin/rm -f "$staged"
            echo "WARN: $patch 的 llm-pi-ai 行渲染失败" >&2
          fi
        done

        # 生效点在进程启动时：只改文件不重启，运行中的 dsh-web 仍用内存里的旧表。
        # 只在真的改过时重启，避免每次 switch 都打断会话。
        if [ -n "$changed" ] && systemctl --user is-active --quiet dsh-web.service 2>/dev/null; then
          systemctl --user try-restart dsh-web.service 2>/dev/null || true
        fi
      '';
    })

    # ── dsh-superagent：常驻进程 + 机器配置 ─────────────────────────────────
    (lib.mkIf (cfg.enable && cfg.plugins.superagent.enable) {
      # 与 dsh-web 同一形态（systemd 托管、EnvironmentFile 取 dsh.env），但它是
      # **另一个** profile 与进程：上游要求独立重启、独立升级，而且它会把
      # 进程级 PATH 与 git 配置改写成 agent 账号那一套。
      #
      # 不设 `--trusted-host`：面板只从本机 loopback 用，访问面与 dsh-web 的反代入口无关。
      systemd.user.services.dsh-superagent = {
        Unit = {
          Description = "dsh-superagent (proactive agent for one GitHub repository)";
          After = [ "network-online.target" ]
            ++ lib.optional (cfg.envFile != null) "sops-nix.service";
          Wants = [ "network-online.target" ]
            ++ lib.optional (cfg.envFile != null) "sops-nix.service";
        };
        Install.WantedBy = [ "default.target" ];
        Service = {
          Type = "simple";
          ExecStart = "${lib.getExe dshPackage} --profile ${profileNames.superagent} --no-open --host 127.0.0.1 --port ${toString cfg.plugins.superagent.port}";
          EnvironmentFile = lib.mkIf (cfg.envFile != null) cfg.envFile;
          Environment = [ "DSH_HOME=${config.home.homeDirectory}/.dsh" ];
          # 没有配置好账号/仓库时它并不崩，只是停在 "等待 setup" 状态并给出面板 ——
          # 这正是首次部署期望的形态。
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
    })

    (lib.mkIf (cfg.enable && cfg.plugins.superagent.enable) {
      # stateDir 只能由配置文件给（面板里没有这个字段），所以由 nix 渲染进 profile 层。
      #
      # 为什么落在 profile 层而不是 bundle 层：面板里的机器限额（promptMaxChars 等）
      # 走 config-editor 的 path op，写的就是 profile 里这一行；patch 行的 config 是
      # **整块替换**，若 stateDir 只存在于 bundle 层，profile 那行的整块内容会把它盖掉，
      # 插件下次启动即 "stateDir 缺失"。反过来只改 `.config.stateDir` 一个键，
      # 面板写进去的限额就能活着。
      #
      # 目录由播种器创建；首次 switch 的时序不保证在服务启动之前，所以真改过时
      # 顺手 try-restart 一次（与 dshProfileProviders 对 dsh-web 的做法一致）。
      home.activation.dshSuperagentConfig = inputs.home-manager.lib.hm.dag.entryAfter [
        "writeBoundary"
        "dshSyncProfiles"
      ] ''
        dir="$HOME/.dsh/profiles/${profileNames.superagent}"
        patch="$dir/cordis.patch.yml"
        [ -d "$dir" ] || exit 0
        [ ! -L "$patch" ] || {
          echo "WARN: $patch 是符号链接，跳过渲染" >&2
          exit 0
        }
        [ -f "$patch" ] || printf '[]\n' > "$patch"

        staged="$(${pkgs.coreutils}/bin/mktemp "$patch.XXXXXX")"
        # 只碰 stateDir 一个键：行存在则合并进它的 config（保留面板写的限额），
        # 行不存在则追加一行。strenv 而不是字符串插值：路径里可能有 shell 元字符。
        # 不写 `if/then/else` —— 本仓库钉的 yq-go 4.53 的 lexer 直接拒收 `if`，
        # 拆成 as 绑定 + `//` 兜底，语义等价且实测三种输入（无该行 / 空 config /
        # 带限额）都对。行的位置会挪到末尾，patch 按 id 生效，不影响语义。
        reach='([.[] | select(.id != "dsh-superagent")]) as $rest | ((.[] | select(.id == "dsh-superagent") | .config) // {}) as $cfg | $rest + [{"id": "dsh-superagent", "config": ($cfg + {"stateDir": strenv(SD)})}]'
        if SD="$HOME/.dsh/state/superagent" ${lib.getExe pkgs.yq-go} "$reach" "$patch" >"$staged" 2>/dev/null && [ -s "$staged" ]; then
          if ${pkgs.diffutils}/bin/cmp -s "$staged" "$patch"; then
            ${pkgs.coreutils}/bin/rm -f "$staged"
          else
            ${pkgs.coreutils}/bin/chmod --reference="$patch" "$staged"
            ${pkgs.coreutils}/bin/mv -f "$staged" "$patch"
            echo "dsh: superagent 的 stateDir 已渲染"
            systemctl --user try-restart dsh-superagent.service 2>/dev/null || true
          fi
        else
          ${pkgs.coreutils}/bin/rm -f "$staged"
          echo "WARN: $patch 的 dsh-superagent 行渲染失败" >&2
        fi
      '';
    })

    # ── dsh.env 变更守卫 ────────────────────────────────────────────────────
    (lib.mkIf cfg.enable {
      # dsh-web 只在启动时读一次 envFile（systemd 的 EnvironmentFile），运行期间不重读。
      # sops-nix 每次 switch 都重渲染 dsh.env（并切换 secrets.d/<gen> 目录），但
      # 「只改 dsh.env / 加一个 secret」不改变 dsh-web 单元本身 → systemd 不会重启它
      # → 新 secret 不生效。
      #
      # 这里用**内容哈希**对比而非 mtime：每次渲染都换目录，mtime 恒变会误触发。
      # 变了才置标记，末尾统一 try-restart 一次。首次无记录也触发并落基线，
      # 保证守卫上线即与 dsh.env 收敛。
      #
      # 为什么放在 activation 而不是 unit 的 reloadTrigger：envFile 是 sops 的
      # 运行时产物，它的路径每次 switch 都变，systemd 的路径级触发器表达不了
      # 「内容变化」。
      # 必须排在 sops-nix 之后：sops-nix activation 才把 rendered/dsh.env 切到新
      # 一代；排在前面会读到切换前的旧文件，哈希不变就不重启，新 secret 不生效。
      home.activation.dshEnvGuard = lib.mkIf (cfg.envFile != null) (
        inputs.home-manager.lib.hm.dag.entryAfter [ "writeBoundary" "sops-nix" ] ''
          hash_state="$HOME/.dsh/.dsh-env-hash"
          env_file=${lib.escapeShellArg cfg.envFile}
          new_hash="$(${pkgs.coreutils}/bin/sha256sum "$env_file" 2>/dev/null | ${pkgs.coreutils}/bin/cut -d' ' -f1)"
          if [ -n "$new_hash" ]; then
            old_hash="$(${pkgs.coreutils}/bin/cat "$hash_state" 2>/dev/null || true)"
            if [ -z "$old_hash" ] || [ "$new_hash" != "$old_hash" ]; then
              ${pkgs.coreutils}/bin/mkdir -p "$(dirname "$hash_state")"
              printf '%s\n' "$new_hash" > "$hash_state"
              systemctl --user try-restart dsh-web.service 2>/dev/null || true
            fi
          fi
        ''
      );

    })
  ];
}
