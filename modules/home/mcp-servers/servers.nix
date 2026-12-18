# 统一 MCP server 定义（单一事实来源）：一处声明，pi / dsh / codex 各取所需
# （Claude Code 复用 pi 视图，见 modules/home/claude-code）。
#
# 为什么需要这个文件：pi 的 MCP 配置是 ~/.pi/agent/mcp.json（Claude Code 风格
# JSON），dsh 的是 ~/.dsh/cordis.patch.yml（cordis 插件条目 YAML），codex 的是
# ~/.codex/config.toml（TOML 表）。格式与密钥求值方式都不同，此前各自硬编码——
# 新增/改一个 server 要动多处，且同一 server 的连接方式容易漂移。
#
# 每个 server 可声明三个视图（缺省某侧 = 该侧不启用）：
#
#   pi  = 写入 ~/.pi/agent/mcp.json 的条目。整个文件由 pi 模块用 sops 模板
#         渲染（见 modules/home/pi），密钥两种落法：
#         - env / headers 值用 ${VAR} 引用，pi 内置 mcp 在连接时从进程环境
#           插值（变量由 shell 的 ~/.config/default.env 提供，sops 渲染）；
#         - url / headers 内置 mcp 不插值（url 必须是合法 http(s) 字面量），
#           故写 { sops = "…"; }：pi 侧换成 sops 占位符（激活期替换为明文）；
#           Claude Code 复用本视图但 .claude.json 不走 sops 模板，由
#           claude-code 模块求值成 ${ENV} 运行时引用。`prefix`（如 "Bearer "）
#           由消费方拼在值前面；`var` 只给 Claude Code 这种运行时插值的
#           客户端用。
#         args 不做插值，密钥不可塞进 args。
#
#   dsh = dsh-mcp-client 插件 config，渲染进 cordis.patch.yml。密钥不写明文，
#         用 { env = "VAR"; } 表示运行时读宿主 env（渲染成 !!js process.env.VAR）；
#         { env = "VAR"; prefix = "…"; } 表示加前缀（如 "Bearer "）。变量由
#         ~/.config/dsh.env（sops 渲染，dsh-web 启动时 source）提供。
#
#         这类条目必须带 disabled 守卫（见 dshEntry）：变量缺席时
#         `!!js process.env.VAR` 求值成 undefined，而 schemastery 的 config
#         校验会因此整条失败 —— 不是"没有 token"而是"插件加载失败"，dsh 直接
#         拒绝启动（实测：`dsh: startup failed: 1 required plugin did not
#         activate`）。构建期的 profile 自检没有 sops 变量，必然踩到。
#
#   codex = 渲染进 ~/.codex/config.toml 的 [mcp_servers.<name>] 表。codex 不支持
#           ${VAR} 插值（只有同名转发的 env_vars），故密钥用 { sops = "…"; } 指向
#           sops 路径，由 codex 模块传入的 sopsPlaceholder 求值成占位符，随
#           config.toml 的 sops 模板在激活期替换为明文（文件 mode 0600）。
#           { sops = "…"; prefix = "Bearer "; } 表示加前缀。
#
# 密钥值本身不在本文件：pi 侧落进 mcp.json 的 sops 模板与 ~/.config/default.env、
# dsh 侧 ~/.config/dsh.env、codex 侧 config.toml（sops 模板）。轮换 key 只改
# sops/clan vars，本文件不动。
#
# 注意：.claude.json 的合并按 server 名整条替换（jq `+`，不是 `*` 深合并）——
# 改配置形状时必须整条重写，否则旧字段残留（实测：agent-docs 从 stdio 桥改成
# 远程 HTTP 后，`command`/`env` 仍留在文件里，客户端按 stdio 处理，url/headers
# 形同不存在）。同理 env 字段整体重写：context7 的 key 从 args 的 --api-key
# 迁到 env.CONTEXT7_API_KEY（@upstash/context7-mcp 支持该环境变量，实测 npm
# readme：`--api-key <key>` 或 `CONTEXT7_API_KEY` env 二选一）。
{
  lib,
  pkgs,
  namespace,
  # codex 视图里 { sops = "…"; } 的求值器：codex 模块传 config.sops.placeholder。
  # pi/dsh 调用方不引用 codex 视图，故默认值只在误用时才抛错（惰性求值）。
  sopsPlaceholder ? (_: throw "sopsPlaceholder is only needed by the codex view"),
  # pi 视图里 { sops = "…"; var = "ENV"; } 的求值器：
  # - pi 模块（mcp.json 走 sops 模板）传 ({ sops, ... }: sopsPlaceholder sops)；
  # - claude-code 模块（.claude.json 非 sops 模板）传 ({ var, ... }: "${var}")。
  # 默认值只在调用方引用了 pi 视图却没传求值器时抛错（惰性求值）。
  piValue ? (_: throw "piValue is required when the pi view is used"),
  # godot server 的启用开关（各模块传自己的 option）。默认 false：它需要外部
  # 常驻编辑器监听 :6550，不开编辑器时连不上，dsh 启动会按退避反复重连。
  godotEnabled ? false,
  # Figma MCP 的 --image-dir 需要一个**绝对路径**：pi 的 args 不做 ${VAR} 插值、
  # dsh/codex 的 args 也只是字面量，所以只能在 eval 期把家目录烘死。各调用模块
  # 传 config.home.homeDirectory。
  homeDirectory,
}:
let
  # figma MCP（framelink）的图片落点。它只允许写入 imageDir 之内（越界报
  # "File path escapes target directory"），目标目录不存在时自己 mkdir -p。
  #
  # 钉死的原因：不设时它回落到客户端的 cwd（dsh-web 是 /home/jojo，pi 是你起
  # pi 的目录），同一份 agent 指令在不同客户端落到不同地方；它自己也会每次启动
  # 打一条 "--image-dir not set" 警告。
  #
  # 副作用（有意接受）：agent 传给 download_figma_images 的相对路径都落在
  # ~/.cache/figma-mcp/ 之下，不再落进当前项目——工具返回绝对路径，需要入项目
  # 时由 agent 自己拷过去。
  figmaImageDir = "${homeDirectory}/.cache/figma-mcp";

  # YAML 标量：裸标量优先，含特殊字符才加双引号（与 dsh/default.nix 同规则）
  yamlScalar = v:
    if builtins.isInt v then builtins.toString v
    else if v == true then "true"
    else if v == false then "false"
    else if builtins.match "^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$" (builtins.toString v) != null
    then builtins.toString v
    else "\"${builtins.replaceStrings [ "\"" ] [ "\\\"" ] (builtins.toString v)}\"";

  # dsh config 值渲染：{ env = "VAR"; } → !!js process.env.VAR
  dshValue = v:
    if lib.isAttrs v && (v ? env) then
      if v ? prefix
      then "!!js '\"${v.prefix}\" + process.env.${v.env}'"
      else "!!js process.env.${v.env}"
    else yamlScalar v;

  # ── codex 视图渲染（~/.codex/config.toml）───────────────────────────────
  # TOML 标量：字符串统一加双引号并转义反斜杠/双引号。
  tomlScalar = v:
    if builtins.isBool v then
      (if v then "true" else "false")
    else if builtins.isInt v then
      builtins.toString v
    else
      "\"${lib.escape [ "\\" "\"" ] (builtins.toString v)}\"";

  # { sops = "path"; }（可带 prefix）→ sops 占位符；其余按字面量。
  codexValue = v:
    if lib.isAttrs v && (v ? sops)
    then (v.prefix or "") + sopsPlaceholder v.sops
    else v;

  # env / http_headers 的 TOML 内联表
  tomlInlineTable = attrs:
    "{ ${lib.concatStringsSep ", " (
      lib.mapAttrsToList (k: v: "${k} = ${tomlScalar (codexValue v)}") attrs
    )} }";

  codexEntry = name: s:
    let
      cfg = s.codex;
    in
    "[mcp_servers.${name}]\n"
    + lib.concatStringsSep "\n" (
      if cfg ? url then
        [ "url = ${tomlScalar (codexValue cfg.url)}" ]
        ++ lib.optional (cfg ? headers) "http_headers = ${tomlInlineTable cfg.headers}"
        ++ lib.optional (cfg ? http_headers_helper) "http_headers_helper = ${tomlScalar cfg.http_headers_helper}"
      else
        [ "command = ${tomlScalar cfg.command}" ]
        ++ lib.optional (cfg ? args) "args = [${lib.concatMapStringsSep ", " tomlScalar cfg.args}]"
        ++ lib.optional (cfg ? env) "env = ${tomlInlineTable cfg.env}"
    );

  # 该条 dsh config 引用到的宿主 env 变量名（url / headers / env 三处的 { env = … }）。
  #
  # 用来生成 disabled 守卫。为什么需要守卫：`!!js process.env.VAR` 在变量缺席时
  # 求值成 undefined，键还在、值不是字符串 —— schemastery 校验整条 config 失败，
  # 插件加载失败，dsh 拒绝启动。守卫让这一行在变量缺席时**整条禁用**（loader 对
  # disabled 的行直接不 init，不做 config 校验），于是缺 token 只丢一个 server，
  # 不会拖垮整个进程；构建期自检（没有 sops 变量）也因此是"少几个 server"而不是
  # 硬失败。
  envRefsOf =
    cfg:
    let
      refsOf = v: if lib.isAttrs v && (v ? env) then [ v.env ] else [ ];
      fromAttrs = attrs: lib.concatMap refsOf (lib.attrValues attrs);
    in
    lib.unique (refsOf (cfg.url or null) ++ fromAttrs (cfg.headers or { }) ++ fromAttrs (cfg.env or { }));

  # 单个 server 的 cordis patch 条目（列 0 起，与 providerPatch 其他 insert 条目对齐：
  # `- insert:` 列 0 / `- id:` 列 4 / config 字段列 8 / 子项列 10）
  dshEntry = name: s:
    let
      cfg = s.dsh;
      envRefs = envRefsOf cfg;
      # YAML 里 `!!js !…` 会把 `!process` 当成标签，所以表达式整体加引号。
      envGuard = "!!js '${lib.concatMapStringsSep " || " (v: "!process.env.${v}") envRefs}'";
      cfgLines =
        [
          "serverName: ${yamlScalar name}"
          "transport: ${yamlScalar cfg.transport}"
        ]
        ++ (
          if cfg.transport == "stdio" then
            [ "command: ${yamlScalar cfg.command}" ]
            ++ lib.optional (cfg ? args) "args: [${lib.concatMapStringsSep ", " yamlScalar cfg.args}]"
            ++ lib.optional (cfg ? cwd) "cwd: ${yamlScalar cfg.cwd}"
            ++ lib.optional (cfg ? env) "env:"
            ++ lib.mapAttrsToList (k: v: "  ${k}: ${dshValue v}") (cfg.env or { })
          else
            [ "url: ${dshValue cfg.url}" ]
            ++ lib.optional (cfg ? headers) "headers:"
            ++ lib.mapAttrsToList (k: v: "  ${k}: ${dshValue v}") (cfg.headers or { })
        )
        # 模型侧工具面开关（dsh-mcp-client 的行配置）。默认 `eager`：server 的每个
        # 工具都以完整 schema 常驻每一次请求。`on-demand` 改成「系统提示词里只列
        # 工具名 + 一行摘要（≤ catalogDescriptionMaxLength，默认 160），schema 等
        # 模型调用 `mcp__<server>__load_tools` 时才注册给该 agent」。
        #
        # 为什么值得：MCP 的 schema 是**每次请求都重复**的固定前缀。实测本机 90 个
        # MCP 工具共 86 KB，而整份系统提示词只有 9.6 KB —— 想瘦身前缀只能从这里动，
        # 抠提示词文本是错的量级。
        ++ lib.optional (cfg ? toolLoading) "toolLoading: ${yamlScalar cfg.toolLoading}"
        # 单次 MCP 工具调用超时（dsh-mcp-client 默认 60s）。长阻塞工具
        # （如 browseros-neo 的 request_human_help，claw-server 按 75s 分块等待）
        # 必须高于 60s，否则客户端会在服务端返回前取消请求：
        # browseros-ai/BrowserOS#4031。
        ++ lib.optional (cfg ? toolCallTimeoutMs)
          "toolCallTimeoutMs: ${yamlScalar cfg.toolCallTimeoutMs}"
        ++ lib.optional (cfg ? catalogDescriptionMaxLength)
          "catalogDescriptionMaxLength: ${yamlScalar cfg.catalogDescriptionMaxLength}";
    in
    lib.concatStringsSep "\n" (
      [
        "# ${s.description}"
        "- insert:"
        "    - id: mcp-${name}"
        "      name: '@deepseek-ai/dsh-mcp-client'"
      ]
      ++ lib.optional (envRefs != [ ]) "      disabled: ${envGuard}"
      ++ [
        "      config:"
      ]
      ++ lib.map (l: "        ${l}") cfgLines
    );
in
rec {
  # ------------------------------------------------------------------ 统一源
  servers = {
    # ------------------------------------------------------- 仅 dsh（本地开发）
    # Godot 编辑器 MCP：让 AI 直接在编辑器里操作场景/节点/资源。
    #
    # 与其它 server 的关键差异：**它不是纯客户端**，需要先有一个
    # 常驻的 Godot 编辑器在监听 127.0.0.1:6550。缺了这一步，
    # MCP 握手能建立但一个工具都调不动（连接被拒）。
    #
    # 启动编辑器（无需显示器）：
    #   /home/jojo/tmp/infinity-gd/tools/godot_mcp_editor.sh start
    #
    # 为什么能 headless：godot_mcp 是纯 EditorPlugin，没有 DisplayServer
    # 依赖 —— add_control_to_bottom_panel() 在 headless 下是 no-op，
    # 而 WebSocket server 照常监听。实测握手成功，列出 21 个工具。
    #
    # ⚠️ 一个编辑器只能接一个客户端：dsh 连上后，编辑器 GUI 就连不进了。
    godot = {
      description = "Godot 编辑器 MCP（需先启 headless 编辑器监听 :6550）";
      # 按需启用：常开会在每次 dsh 启动时反复重连（1s→2s→4s→8s 退避），
      # 既拖慢启动又调不动任何工具。要用时开编辑器 + 打开本开关。
      enabled = godotEnabled;
      dsh = {
        transport = "stdio";
        command = "npx";
        args = [
          "-y"
          "@satelliteoflove/godot-mcp"
        ];
      };
    };

    # ---------------------------------------------------- pi + dsh + codex 共用
    github = {
      description = "GitHub MCP（pi: docker stdio 本地；dsh/codex: 官方远程托管，免 docker）";
      pi = {
        command = "docker";
        args = [
          "run"
          "-i"
          "--rm"
          "-e"
          "GITHUB_PERSONAL_ACCESS_TOKEN"
          "-e"
          "GITHUB_DYNAMIC_TOOLSETS"
          "ghcr.io/github/github-mcp-server"
        ];
        # PAT 走 GH_TOKEN（sops default.env，与 github-mcp/api_token 同源同一份
        # PAT，随 MCP token 一起轮换）。GITHUB_DYNAMIC_TOOLSETS=1 开启动态工具集。
        env = {
          GITHUB_PERSONAL_ACCESS_TOKEN = "\${GH_TOKEN}";
          GITHUB_DYNAMIC_TOOLSETS = "1";
        };
      };
      dsh = {
        transport = "streamable-http";
        toolLoading = "on-demand";
        url = "https://api.githubcopilot.com/mcp/";
        headers.Authorization = {
          env = "GITHUB_MCP_TOKEN";
          prefix = "Bearer ";
        };
      };
      # codex 侧走 dsh 同款远程端点：省掉 docker 依赖，PAT 由 sops 模板内联。
      codex = {
        url = "https://api.githubcopilot.com/mcp/";
        headers.Authorization = {
          sops = "github-mcp/api_token";
          prefix = "Bearer ";
        };
      };
    };

    context7 = {
      description = "Context7 库文档 MCP（pi/codex: npx stdio；dsh: Upstash 远程托管）";
      # key 从 args 的 --api-key 迁到 env（见文件头注释：args 不支持插值）。
      pi = {
        type = "stdio";
        command = "npx";
        args = [
          "-y"
          "@upstash/context7-mcp"
        ];
        env.CONTEXT7_API_KEY = "\${CONTEXT7_API_KEY}";
      };
      dsh = {
        transport = "streamable-http";
        # 按需加载：工具名与一行摘要常驻提示词，schema 等模型调
        # `mcp__<server>__load_tools` 时才注册进该 agent。
        #
        # 所有 MCP server 都走 on-demand：github 一家 46 个工具就有 50 KB schema，
        # 比整份系统提示词（9.6 KB）还大，而目录摘要足够选工具；一次加载可以带多个
        # 工具，代价是每个会话至多多一次调用。留 eager 的理由只剩「工具名不足以说明
        # 用途、必须看完整参数才能选」——目前没有这样的 server。
        toolLoading = "on-demand";
        url = "https://mcp.context7.com/mcp";
        headers.CONTEXT7_API_KEY = {
          env = "CONTEXT7_API_KEY";
        };
      };
      codex = {
        command = "npx";
        args = [
          "-y"
          "@upstash/context7-mcp"
        ];
        env.CONTEXT7_API_KEY = {
          sops = "context7/api_key";
        };
      };
    };

    # Figma 设计数据 MCP（Framelink / figma-developer-mcp）。Figma 官方远端
    # mcp.figma.com 只服务其 catalog 白名单客户端（实测 DCR 按 client_name 放行，
    # 仅 "Claude Code" / "Codex" 通过，pi / dsh / Cursor / VS Code 均 403），
    # 故四端统一走这个第三方实现，鉴权用 Figma Personal Access Token（PAT）。
    # --stdio 必带：否则它会以 HTTP/SSE 模式监听 3333 端口而非作为 MCP stdio 子进程。
    # 密钥经 env 传（Framelink 的取值链：CLI flag → env → 默认；args 不做插值，
    # 故 key 只能走 env）。缺 key 时它会在启动期就报
    # "Either FIGMA_API_KEY or FIGMA_OAUTH_TOKEN is required" 而非拖到首次调用。
    #
    # FRAMELINK_TELEMETRY=off：该实现启动时无条件打印
    #   "Usage telemetry enabled. Disable: FRAMELINK_TELEMETRY=off or DO_NOT_TRACK=1"
    # 即默认上传用量。它是第三方 npx 子进程，这里按它自己声明的开关关掉（三视图
    # 都关，pi/dsh/codex 共用同一个 npm 包）。注意值必须是**字符串** "off"——
    # dsh 视图渲染成 YAML 裸标量 off，而 dsh 用 js-yaml 的 JSON_SCHEMA（无 YAML 1.1
    # 的 on/off 布尔），解析结果仍是字符串。
    figma = {
      description = "Figma 设计数据 MCP（Framelink，PAT 鉴权，三方 npx stdio，遥测已关）";
      pi = {
        type = "stdio";
        command = "npx";
        args = [
          "-y"
          "figma-developer-mcp"
          "--stdio"
          "--image-dir"
          figmaImageDir
        ];
        env = {
          FIGMA_API_KEY = "\${FIGMA_API_KEY}";
          FRAMELINK_TELEMETRY = "off";
        };
      };
      dsh = {
        transport = "stdio";
        toolLoading = "on-demand";
        command = "npx";
        args = [
          "-y"
          "figma-developer-mcp"
          "--stdio"
          "--image-dir"
          figmaImageDir
        ];
        env = {
          FIGMA_API_KEY = {
            env = "FIGMA_API_KEY";
          };
          FRAMELINK_TELEMETRY = "off";
        };
      };
      codex = {
        command = "npx";
        args = [
          "-y"
          "figma-developer-mcp"
          "--stdio"
          "--image-dir"
          figmaImageDir
        ];
        env = {
          FIGMA_API_KEY = {
            sops = "figma/api_key";
          };
          FRAMELINK_TELEMETRY = "off";
        };
      };
    };

    # DB MCP：LLDAP 组 → 只读库查询（服务端 `https://db-mcp.example.invalid`，
    # 见 system-manager 仓库的 `docs/db-mcp.md`）。
    #
    # 与 agent-docs 的差别在凭据形态：这里不是用户名/密码，而是**一个 OpenBao
    # token**（`bao login -method=oidc role=db-mcp -token-only` 的输出）。那个
    # token 绑定了集群 pod 网段，在开发机上直接打 OpenBao 会被拒 —— 它只能交给
    # db-mcp 服务端换动态数据库账号，所以凭据不会进模型上下文。
    #
    # 头名用 X-DB-MCP-Token 而不是 Authorization: Bearer：服务端刻意不实现
    # OAuth 发现（Authelia 不支持动态客户端注册），用 Bearer 会让客户端在 401
    # 时去走 OAuth 流程，报错方向全错。
    #
    # token 是 3 天 periodic，服务端在剩余不足 48h 时自动续，正常不需要动；
    # 只有被 revoke 或连续 3 天不用过期才重跑 login 覆盖 clan var
    # （clan/zen14.nix 的 db-mcp-token）。
    db = {
      description = "DB MCP（LLDAP 组 → 只读库查询，OpenBao token 鉴权）";
      # 暂时关闭直连（2026-11-21）：db 已由聚合端点 catalog 提供，两条路会让同一个
      # 能力出现两套工具（mcp__db__* 与 mcp__catalog__db__*），且鉴权路径不同
      # （一个走 X-DB-MCP-Token，一个走代理注入的 Authorization）。
      # 重开就把这一行去掉（聚合端点仍在，不会重复能力缺失）。
      enabled = false;
      pi = {
        type = "http";
        # pi 不插值 url（必须是合法 http(s) 字面量）⇒ 走 sops 占位符；var 供
        # Claude Code 复用本视图时降级成 ${DB_MCP_URL}。
        url = {
          sops = "db-mcp/url";
          var = "DB_MCP_URL";
        };
        headers.X-DB-MCP-Token = "\${DB_MCP_TOKEN}";
      };
      dsh = {
        transport = "streamable-http";
        url = {
          env = "DB_MCP_URL";
        };
        headers.X-DB-MCP-Token = {
          env = "DB_MCP_TOKEN";
        };
      };
      codex = {
        url = {
          sops = "db-mcp/url";
        };
        headers.X-DB-MCP-Token = {
          sops = "db-mcp/token";
        };
      };
    };

    # ------------------------------------------- dsh + pi + codex 侧（聚合端点）
    # MCP 聚合端点（2026-11-20）：ci/db/agent-docs/loki 合成一个，工具名
    # `<服务>__<工具>`。三端都直连，凭据是同一份 sops secret：
    # `work/mcp_url` + `work/mcp_token`（平台长期令牌，自助页面生成）。
    #
    # 2026-11-25 退役本机 mcp-auth-proxy：它要求再用设备码 OAuth 登一次，
    # 与 dsh 已有的长期令牌是同一端点的两套凭据，token 文件从未生成 →
    # 所有指向它的客户端都 401。现改为各客户端按自己的能力内联/插值。
    #
    # 为什么也写在这里：multica 下发的 mcp_servers 会被 multica 桥忽略，
    # dsh 的 MCP 只从 profile bundle 来（即本文件）—— 这是 dsh agent 真正
    # 拿到聚合工具的路径。
    catalog = {
      description = "MCP 聚合端点（ci/db/agent-docs/loki，Bearer WORK_MCP_TOKEN）";
      # pi 的 mcp.json 整个文件是 sops 模板（0600）：url / header 在激活期
      # 落成明文，不依赖 pi 的启动方式。verbatim 的 `Bearer ` 前缀由 piValue 拼。
      pi = {
        type = "http";
        url = {
          sops = "work/mcp_url";
          var = "WORK_MCP_URL";
        };
        headers.Authorization = {
          sops = "work/mcp_token";
          prefix = "Bearer ";
          var = "WORK_MCP_TOKEN";
        };
      };
      # dsh 侧直连薄 AS（2026-11-22）：token 来自自助页面，长期有效；
      # 吊销实时生效（服务端每请求查一次 /token_status）。静态 header 不会自动
      # 刷新，但这里的 token 本就不需要刷新 —— 过期由“重新生成”解决。
      dsh = {
        transport = "streamable-http";
        toolLoading = "on-demand";
        # 端点走 clan var：换环境只改 work-mcp-url，不动代码。
        # env 缺失时条目自动禁用（envRefsOf 覆盖 url），不会拖垮 profile 启动。
        url = {
          env = "WORK_MCP_URL";
        };
        headers = {
          Authorization = {
            env = "WORK_MCP_TOKEN";
            prefix = "Bearer ";
          };
        };
      };
      # codex 的 config.toml 是 sops 模板（0600），与 github/apipost 同款。
      codex = {
        url = {
          sops = "work/mcp_url";
        };
        headers.Authorization = {
          sops = "work/mcp_token";
          prefix = "Bearer ";
        };
      };
    };

    # --------------------------------------------------------- pi + codex 侧
    # chrome-devtools 需要 DISPLAY + 系统 Chrome，dsh-web 是 systemd user 服务
    # （实测 Environment 只有 PATH/BROWSER，无 DISPLAY）→ dsh 侧不启用。
    # codex（TUI/桌面端跑在用户 session 里）有 DISPLAY，故启用。
    # command 用 nix 锁版本的 store 路径（不依赖 npx 下载），Chrome 指向系统
    # google-chrome（NixOS 上 Puppeteer 自带的 Chrome-for-Testing 跑不了）。
    chrome-devtools = {
      description = "Chrome DevTools MCP（pi/codex：需要 DISPLAY，dsh-web 服务无）";
      pi = {
        command = "${pkgs.${namespace}.chrome-devtools-mcp}/bin/chrome-devtools-mcp";
        args = [
          "-e"
          "${pkgs.unstable.google-chrome}/bin/google-chrome-stable"
        ];
      };
      codex = {
        command = "${pkgs.${namespace}.chrome-devtools-mcp}/bin/chrome-devtools-mcp";
        args = [
          "-e"
          "${pkgs.unstable.google-chrome}/bin/google-chrome-stable"
        ];
      };
    };

    # -------------------------------------------------------- dsh + codex 侧
    # ApiPost 开放平台 MCP：远程 streamable-http，认证走 api-token 头。token 由
    # clan vars（apipost-mcp-token）→ home sops 渲染进 dsh.env / codex 的 config.toml。
    # pi 侧未配置。
    apipost = {
      description = "ApiPost 开放平台 MCP（dsh/codex，远程 HTTP，api-token 头）";
      dsh = {
        transport = "streamable-http";
        toolLoading = "on-demand";
        url = "https://open.apipost.net/mcp";
        headers."api-token" = {
          env = "APIPOST_MCP_TOKEN";
        };
      };
      codex = {
        url = "https://open.apipost.net/mcp";
        headers."api-token" = {
          sops = "apipost-mcp/api_token";
        };
      };
    };

    # --------------------------------------- dsh + pi + codex 侧（本机 loopback）
    # BrowserOS neo 的 agent 接口：浏览器本体（home.packages 的 browseros-neo）
    # 内置的 BrowserClaw MCP server。浏览器启动后自己监听 9010/mcp，不需要
    # 另起进程或额外配置。zen14 上是一个 headless 容器常驻
    # （modules/nixos/browseros-neo-container：containerd + nix-snapshotter，
    # 屏幕走 127.0.0.1:6080 的 noVNC），本机不再有 GUI 窗口；nova13 上是 podman
    # 里的同款 headless（modules/nixos/browseros-container）。两台各自都是本机
    # 第一个实例，所以端口都是 9010/9210/9110。
    #
    # 端口是实测的，不是猜的（browseros-neo 0.52.1.1 / Chromium 155.0.8318.26）：
    # 9010 完成 MCP 握手（serverInfo.name = "browseros-neo"，protocolVersion
    # 接受 2025-06-18），9011 不接受连接，9110 对 /mcp 回 404。启动瞬间 9010 会
    # 先回 503，几秒后就绪 —— 所以客户端侧"连不上"的第一反应应是重试，不是改端口。
    #
    # 实测 9010 绑在 0.0.0.0，不是 127.0.0.1；但服务端对非 loopback 来源直接
    # reset（allow_remote_in_mcp=false），所以仍按 loopback 端点使用。
    #
    # 三视图都写死字面量 url：该端点不校验凭据，没有密钥要过 sops，也就不需要
    # { env = … } / { sops = … } —— 因此**不会**触发 dshEntry 的 disabled 守卫
    # （envRefsOf 为空时该行不带 disabled）。
    #
    # 依赖一个常驻进程，但不像 godot 那样默认关掉：进程缺席的代价只是 dsh 侧
    # mcp-client 按退避重连（不拖垮 profile 启动），其余客户端在真正调用工具时
    # 才报连接错误。
    #
    # ⚠️ 浏览器自己也会写这几份客户端配置：它启动时按已识别的客户端做
    # harness reconciliation，写进去的是**本实例**的端口（第 N 个实例 = 9010+2(N-1)）。
    # 实测同机第二个实例（9012）把 ~/.claude.json 与
    # ~/.config/opencode/opencode.json 的 url 改成了 9012，而本文件声明 9010。
    # 结论：本文件是声明态、rebuild/激活把它写回；进程的改写只是运行时状态，
    # 不要因此把这里的端口改大——单实例（zen14 的容器或 nova13 的容器）永远是 9010。
    "browseros-neo" = {
      description = "BrowserOS neo 浏览器 MCP（本体自带的 BrowserClaw，127.0.0.1:9010）";
      pi = {
        type = "http";
        url = "http://127.0.0.1:9010/mcp";
      };
      dsh = {
        transport = "streamable-http";
        toolLoading = "on-demand";
        # request_human_help 的第一段服务端等待是 75s（#4031），默认 60s 会先超时。
        # 取 120s 留出余量；登录场景仍走非阻塞 neo-takeover-url 流程，不依赖阻塞调用。
        toolCallTimeoutMs = 120000;
        # on-demand 目录默认把描述截到 160 字符，放宽到覆盖 human-help 的说明。
        catalogDescriptionMaxLength = 400;
        url = "http://127.0.0.1:9010/mcp";
      };
      codex = {
        url = "http://127.0.0.1:9010/mcp";
      };
    };
  };

  # ── 按需启用的 server（enabled 开关）────────────────────────────────────
  # server 可声明 `enabled = <bool 表达式>`：false 时三个视图都不投递。
  # 用途：依赖外部常驻进程的 server（如 godot 需先起一个监听 :6550 的编辑器），
  # 常开只会在每次启动时反复重连、拖慢启动，且工具实际调不动。
  #
  # 默认 true——只有显式写了 enabled 的 server 才受开关约束，其余行为不变。
  isEnabled = s: s.enabled or true;
  activeServers = lib.filterAttrs (_: s: isEnabled s) servers;

  # ------------------------------------------------- pi 侧渲染（mcpServers 对象）
  # 只输出声明了 pi 视图的 server。字符串（含 ${VAR}）原样保留，由客户端在连接
  # 时插值；{ sops = …; var = …; } 交 piValue 按消费方能力求值（见模块参数注释）。
  # 递归到 env / headers 这一层：只看顶层会漏掉 headers.Authorization 里的
  # sops 叶子，把它序列化成 {"sops":…} 对象而不是字符串。
  resolvePiValue = v:
    if lib.isAttrs v && v ? sops then piValue v
    else if lib.isAttrs v then lib.mapAttrs (_: resolvePiValue) v
    else v;

  piServers = lib.mapAttrs (_: s: resolvePiValue s.pi) (
    lib.filterAttrs (_: s: s ? pi) activeServers
  );

  # --------------------------------------------- dsh 侧渲染（cordis 条目 YAML）
  # 只输出声明了 dsh 视图的 server。每行已是最终列位（列 0 起），插进
  # providerPatch 时按 4 空格缩进写插值行（与该 '' 串的公共缩进对齐）。
  dshPatchEntries = lib.concatStringsSep "\n\n" (
    lib.mapAttrsToList dshEntry (lib.filterAttrs (_: s: s ? dsh) activeServers)
  );

  # ---------------------------------------------- codex 侧渲染（config.toml 表）
  # 只输出声明了 codex 视图的 server。密钥不以明文进 nix store：{ sops = "…"; }
  # 经 sopsPlaceholder 渲染成 sops 占位符，由 codex 模块拼进 config.toml 的 sops
  # 模板，home-manager 激活时替换为真实密钥（文件 mode 0600）。
  codexConfig = lib.concatStringsSep "\n\n" (
    lib.mapAttrsToList codexEntry (lib.filterAttrs (_: s: s ? codex) activeServers)
  );
}
