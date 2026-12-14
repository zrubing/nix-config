{
  config,
  lib,
  pkgs,
  inputs,
  namespace,
  ...
}:
let
  cfg = config.${namespace}.modules.codex;
  username = config.snowfallorg.user.name;
  codexPackage = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.codex;
  # Codex profile v2：`codex --profile <name>` 把 ~/.codex/<name>.config.toml
  # 叠加到基础 ~/.codex/config.toml 上。基础配置由 sops 渲染（provider、key、
  # MCP 都在那里），profile 只放模型差异，不含秘密。用 wrapper 启动新线程
  # 而不是在长线程里 `/model` 切换：DeepSeek Responses 严格校验 tool call/output
  # 配对，长线程里已有大量 tool_search 历史，线程内切换容易触发 400。
  profiles = {
    astra = {
      model = "gpt-6.3-astra";
      reasoningEffort = "high";
    };
    flash = {
      model = "deepseek-flash";
      reasoningEffort = "high";
    };
  };
  profileWrapper = name: pkgs.writeShellScriptBin "codex-${name}" ''
    exec ${codexPackage}/bin/codex --profile ${name} "$@"
  '';
  # MCP server 定义复用 modules/home/mcp-servers/servers.nix 的 codex 视图
  # （与 pi / dsh / Claude Code 同一份源）。密钥走 sopsPlaceholder：渲染成占位符
  # 拼进下面的 config.toml 模板，激活时替换为明文。
  mcpServers = import ../mcp-servers/servers.nix {
    inherit lib pkgs namespace;
    sopsPlaceholder = name: config.sops.placeholder.${name};
    homeDirectory = config.home.homeDirectory;
  };
in
{
  options.${namespace}.modules.codex = {
    enable = lib.mkEnableOption "Codex configuration";
  };

  config = lib.mkIf cfg.enable {
    home.file = {
      ".codex/models.json".source = ./models.json;
    }
    // lib.mapAttrs' (name: profile: lib.nameValuePair ".codex/${name}.config.toml" {
      text = ''
        # Managed by Home Manager (modules/home/codex).
        # Codex `--profile ${name}` layers this file on top of ~/.codex/config.toml.
        model = "${profile.model}"
        model_reasoning_effort = "${profile.reasoningEffort}"
      '';
    }) profiles;
    home.packages = map (name: profileWrapper name) (builtins.attrNames profiles);

    # config.toml contains the relay bearer token; render it through sops so the
    # secret is substituted during activation instead of being stored in Nix.
    sops.templates."codex-config" = lib.mkIf config.${namespace}.sops.enable {
      path = "/home/${username}/.codex/config.toml";
      mode = "0600";
      content = ''
        # 默认模型：relay 网关的 GPT-6.3 Astra，走 Responses 协议（与 dsh 的
        # catalog 路由 openai —— 同端点、同 key —— 同一个模型）。provider id 用 relay 而非
        # deepseek：网关不只服务 DeepSeek，沿用旧名字会让 `codex exec` 的
        # provider 行说谎。
        model = "gpt-6.3-astra"
        model_provider = "relay"
        # preferred_auth_method 已删：codex 0.175 把它列为 unrecognized，
        # 每次 exec 都刷一条 warning；认证由 forced_login_method + bearer token 决定。
        forced_login_method = "api"
        # 默认思考档钉在 high。astra 的可选档在 ~/.codex/models.json 里声明为
        # low/medium/high/xhigh/max（与 llm-routes 的模型元数据同源；catalog
        # 的 default_reasoning_level 同为 high，两边保持一致）。必须显式写死：
        # codex 0.154 实测删掉本行后 exec 会回落成 "none"（关掉思考），并不会
        # 采纳 models.json 的 default_reasoning_level —— catalog 那个字段只喂
        # 选择器初值（桌面端），不参与 CLI 的缺省解析。
        model_reasoning_effort = "high"
        # 内置原生 web_search（Responses API 服务端搜索）。第三方 web 搜索 MCP
        # （智谱 web-search-prime）已从统一 MCP 源删除；codex 侧它本就挂不上
        # （其 notifications/initialized 响应是 200 + 无 Content-Type，被 rmcp
        # 判为 "missing-content-type" 而握手失败），故这里只留内置搜索。
        # astra 走同一网关的 Responses 端点，2026-12-14 实测 web_search 正常返回。
        web_search = "live"
        # 模型清单：deepseek-flash / deepseek-v4-pro 留作回退；astra 条目的
        # 容量、档位、压缩阈值取自 modules/home/llm-routes/routes.nix 的
        # relayModelMeta."gpt-6.3-astra" 条目。auto_compact_token_limit=250000 是刻意压低：
        # 默认按窗口 90% 压缩要长到约 945k，单次请求成本与尾延迟失控。
        model_catalog_json = "~/.codex/models.json"

        # yolo 模式：不弹审批 + 无沙箱全盘访问。
        # 必须留在第一个 [table] 之前，否则会被 TOML 解析成 model_providers.relay 的字段。
        # 参考：https://learn.chatgpt.com/docs/agent-approvals-security
        approval_policy = "never"
        sandbox_mode = "danger-full-access"

        # 网关唯一 key（clan vars relay/api-key，与 dsh / pi / hermes 同源）；
        # base_url 复用 openai-relay generator。
        [model_providers.relay]
        name = "relay"
        base_url = "${config.sops.placeholder."deepseek-relay/base_url"}"
        wire_api = "responses"
        experimental_bearer_token = "${config.sops.placeholder."relay/api_key"}"

        # MCP servers：来源 modules/home/mcp-servers/servers.nix（codex 视图），
        # 与 pi / dsh / Claude Code 共用一份定义。密钥占位符由本模板的 sops 渲染替换。
        ${mcpServers.codexConfig}
      '';
    };
  };
}
