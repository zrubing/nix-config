{
  config,
  lib,
  pkgs,
  namespace,
  inputs,
  ...
}:
with lib;
let
  cfg = config.${namespace}.sops;
  mysecrets = inputs.mysecrets;
  username = config.snowfallorg.user.name;
in
{
  options.${namespace}.sops = with lib; {
    enable = mkEnableOption "Enable sops configuration";
  };

  config = mkIf cfg.enable {
    # X25519 身份：仍用于解密私有 nix-secrets 仓里尚未 PQ 化的文件。
    sops.age.sshKeyPaths = [ "/home/${username}/.ssh/id_ed25519" ];

    # PQ 混合身份：与 NixOS 侧分开（个人 key vs host key）。该文件同时是
    # sops/clan CLI 的默认 keyring，便于手工 `clan vars get/set`。
    sops.age.keyFile = "/home/${username}/.config/sops/age/keys.txt";

    sops.secrets."anthropic/base_url" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };

    sops.secrets."openrouter/api_key" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };

    sops.secrets."runinfra/gateway_key" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };


    sops.secrets."anthropic/api_key" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };

    sops.secrets."volc-coding/base_url" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };
    sops.secrets."volc-coding/api_key" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };
    sops.secrets."volc-coding/model" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };

    sops.secrets."minimax-coding/base_url" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };
    sops.secrets."minimax-coding/api_key" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };
    sops.secrets."minimax-coding/model" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };

    sops.secrets."qwen/base_url" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };
    sops.secrets."qwen/api_key" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };

    sops.secrets."woodpecker/token" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };
    sops.secrets."woodpecker/server" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };

    sops.secrets."zot/username" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };
    sops.secrets."zot/password" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };

    # DeepSeek 官方平台 key（api.deepseek.com）：密文由 clan vars 管理
    # （clan/zen14.nix 的 deepseek-api-key generator，写入
    # vars/per-machine/zen14/deepseek-api-key/）。原先读私有 nix-secrets 的
    # env.yaml；消费方不变——dsh.env / default.env / tradingagents.env 的
    # DEEPSEEK_API_KEY（dsh 内置 deepseek-official 路由 + dsh-web-search-deepseek）。
    # 换 key：clan vars set zen14 deepseek-api-key/api-key
    sops.secrets."deepseek/api_key" = {
      sopsFile = ../../../vars/per-machine/zen14/deepseek-api-key/api-key/secret;
      format = "binary";
    };

    sops.secrets."alphavantage/api_key" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };

    sops.secrets."anysearch/api_key" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };

    # OpenCode Go 网关 key：密文由 clan vars 管理（clan/zen14.nix 的
    # opencode-api-key generator，写入 vars/per-machine/zen14/opencode-api-key/）。
    # 渲染进 dsh.env / default.env 的 OPENCODE_API_KEY。
    # 换 key：clan vars set zen14 opencode-api-key/api-key
    sops.secrets."opencode/api_key" = {
      sopsFile = ../../../vars/per-machine/zen14/opencode-api-key/api-key/secret;
      format = "binary";
    };
    sops.secrets."openai/api_key" = {
      sopsFile = "${mysecrets}/secrets/env.yaml";
    };

    # relay base URL 仍复用 openai-relay generator：deepseek-relay / relay 两条
    # 路由与内置 catalog 路由 openai 的 baseURL 重定向共用同一端点。openai 路由
    # 认证仍走 OPENAI_API_KEY，不使用 relay key 文件。
    sops.secrets."deepseek-relay/base_url" = {
      sopsFile = ../../../vars/per-machine/zen14/openai-relay/base-url/secret;
      format = "binary";
    };

    # relay 网关唯一的 key（clan vars 的 relay generator）：一个端点一把令牌，
    # dsh 的 deepseek-relay / relay 两条路由与 pi 侧两个 provider 共用。
    # 2026-11-17 之前还另有一把 deepseek-relay/api-key，网关侧已失效（401 无效
    # 令牌），故删除该 secret 与其 generator，key 不再分家。
    # 渲染进 dsh.env 与 default.env 的 RELAY_API_KEY（dsh 与 pi 同一个 env 名）。
    sops.secrets."relay/api_key" = {
      sopsFile = ../../../vars/per-machine/zen14/relay/api-key/secret;
      format = "binary";
    };

    # Antigravity CLI（agy）的中转：clan vars agy-relay-url / agy-relay-key。
    # agy 读 env 进 enterprise gateway 模式（AGY_LLM_GATEWAY_*），故只渲染进
    # default.env——dsh 宿主进程不跑 agy，不进 dsh.env。
    # url 是网关根地址：agy 自己拼 /v1/chat/completions 与 /v1/models。
    # 换值：clan vars set zen14 agy-relay-url/url（或 agy-relay-key/api-key）
    sops.secrets."agy-relay/url" = {
      sopsFile = ../../../vars/per-machine/zen14/agy-relay-url/url/secret;
      format = "binary";
    };
    sops.secrets."agy-relay/api_key" = {
      sopsFile = ../../../vars/per-machine/zen14/agy-relay-key/api-key/secret;
      format = "binary";
    };

    # DSH MCP 端点的持有者令牌（clan vars dsh-mcp-token）：dsh-mcp-btwy 在常驻
    # Harness 上发布 /mcp，外部 harness（Hermes）用 Authorization: Bearer 调用。
    # 必须固定，否则插件每次启动重新生成、外部配置失效。
    # 渲染进 dsh.env 的 DSH_MCP_TOKEN：dsh 侧由 activation 写进 profile 的
    # dsh-mcp-server 行，Hermes 侧 mcp_servers 的 header 引用同名 env。
    sops.secrets."dsh-mcp/token" = {
      sopsFile = ../../../vars/per-machine/zen14/dsh-mcp-token/token/secret;
      format = "binary";
    };

    # ApiPost MCP token：密文由 clan vars 管理（clan/zen14.nix 的 apipost-mcp-token
    # generator，写入 vars/per-machine/zen14/apipost-mcp-token/）。加密 recipients
    # 同时含 machines/zen14 与 users/jojo，故这里可用 jojo 的 age(ssh) key 解密。
    # binary 格式 = sops 整文件加密形态（{"data": "ENC[...]"}）。
    sops.secrets."apipost-mcp/api_token" = {
      sopsFile = ../../../vars/per-machine/zen14/apipost-mcp-token/api-token/secret;
      format = "binary";
    };

    # NVIDIA NIM API key：密文由 clan vars 管理（clan/zen14.nix 的
    # nvidia-nim-api-key generator，写入 vars/per-machine/zen14/nvidia-nim-api-key/）。
    # 渲染进 dsh.env 的 NVIDIA_NIM_API_KEY（dsh nvidia-nim provider）；pi 侧另由
    # pi 模块 activation 读同一 secret 写 auth.json。
    # 平台 MCP 长期令牌：密文由 clan vars（work-mcp-token）管理，
    # 渲染进 dsh.env 的 WORK_MCP_TOKEN，被 MCP 条目的 headers 引用。
    # 端点地址：不是凭据，但与环境相关，放 clan 与 token 同源管理。
    sops.secrets."work/mcp_url" = {
      sopsFile = ../../../vars/per-machine/zen14/work-mcp-url/url/secret;
      format = "binary";
    };

    sops.secrets."work/mcp_token" = {
      sopsFile = ../../../vars/per-machine/zen14/work-mcp-token/api-token/secret;
      format = "binary";
    };

    sops.secrets."nvidia-nim/api_key" = {
      sopsFile = ../../../vars/per-machine/zen14/nvidia-nim-api-key/api-key/secret;
      format = "binary";
    };

    # 投递工具的默认 bucket 名。不是凭据，但不写进公开仓库的明文，因此同样走
    # clan vars（clan/zen14.nix 的 handoff-bucket generator）。渲染进
    # ~/.config/handoff.env，登录 shell source 后作为默认值。
    sops.secrets."handoff/bucket" = {
      sopsFile = ../../../vars/per-machine/zen14/handoff-bucket/bucket/secret;
      format = "binary";
    };

    # GitHub 远程 MCP server 的 PAT：密文由 clan vars 管理（clan/zen14.nix 的
    # github-mcp-token generator，写入 vars/per-machine/zen14/github-mcp-token/）。
    # 渲染进 dsh.env 的 GITHUB_MCP_TOKEN（dsh mcp-github server，Bearer 头）。加密
    # recipients 同 apipost（machines/zen14 与 users/jojo）。
    sops.secrets."github-mcp/api_token" = {
      sopsFile = ../../../vars/per-machine/zen14/github-mcp-token/api-token/secret;
      format = "binary";
    };

    # Context7 文档 MCP 的 API key：密文由 clan vars 管理（clan/zen14.nix 的
    # context7-api-key generator，写入 vars/per-machine/zen14/context7-api-key/）。
    # 渲染进 dsh.env 的 CONTEXT7_API_KEY（dsh mcp-context7 server，CONTEXT7_API_KEY
    # 请求头；无 key 时远程端点也可用但限流）。原存 claude 侧 agenix（stdio 版
    # 配置），DSH 侧改远程端点后统一入 clan vars。加密 recipients 同 apipost
    # （machines/zen14 与 users/jojo）。
    sops.secrets."context7/api_key" = {
      sopsFile = ../../../vars/per-machine/zen14/context7-api-key/api-key/secret;
      format = "binary";
    };

    # HuggingFace access token（hf_...）：密文由 clan vars 管理（clan/zen14.nix 的
    # huggingface-token generator，写入 vars/per-machine/zen14/huggingface-token/）。
    # 渲染进 default.env（终端）与 dsh.env（dsh-web 宿主进程）的 HF_TOKEN——
    # hf CLI（huggingface_hub，终端里经 `uvx --from huggingface_hub hf` 或自装
    # python 环境）与 transformers / datasets 等库读该变量自动鉴权，无需
    # `hf auth login`（后者会把明文写到 ~/.cache/huggingface/token，脱离声明式
    # 管理）。dsh 侧 agent shell 还要过一层：HF_TOKEN 命中 subprocess 敏感名
    # scrub，由 hf-shell-env 插件（modules/home/dsh）以受信通道注入
    # DSH_HF_TOKEN，再经 BASH_ENV 桥接回 HF_TOKEN。加密 recipients 同 apipost
    # （machines/zen14 与 users/jojo）。换值：clan vars set zen14 huggingface-token/token
    sops.secrets."huggingface/token" = {
      sopsFile = ../../../vars/per-machine/zen14/huggingface-token/token/secret;
      format = "binary";
    };

    # Cachix auth token：密文由 clan vars 管理（clan/zen14.nix 的
    # cachix-auth-token generator，写入 vars/per-machine/zen14/cachix-auth-token/）。
    # 渲染进 dsh.env（dsh-web 宿主进程）与 default.env（终端）的
    # CACHIX_AUTH_TOKEN——cachix CLI 优先读该 env，其次才读
    # ~/.config/cachix/cachix.dhall，所以不需要 `cachix authtoken` 落盘明文。
    # 加密 recipients 同 apipost（machines/zen14 与 users/jojo）。
    # 换值：clan vars set zen14 cachix-auth-token/token
    sops.secrets."cachix/auth_token" = {
      sopsFile = ../../../vars/per-machine/zen14/cachix-auth-token/token/secret;
      format = "binary";
    };

    # Figma PAT：密文由 clan vars 管理（clan/zen14.nix 的 figma-api-key
    # generator）。渲染进 dsh.env 与 default.env 的 FIGMA_API_KEY——
    # Framelink MCP（figma-developer-mcp）读该变量鉴权，pi / dsh / claude-code
    # 三处同一个 secret；codex 侧走 config.toml 的 sops 占位符（同 apipost）。
    # 加密 recipients 同 apipost（machines/zen14 与 users/jojo）。
    sops.secrets."figma/api_key" = {
      sopsFile = ../../../vars/per-machine/zen14/figma-api-key/api-key/secret;
      format = "binary";
    };

    # OpenBao LDAP agent 用户名：密文由 clan vars 管理（clan/zen14.nix 的
    # openbao-ldap-agent-username generator）。与密码/地址配套渲染进两处 env：
    # dsh.env（dsh-web 服务，见下方 dsh.env 模板）与 default.env（终端 agent：
    # codex / pi / Claude Code 等，经 ~/.bashrc source）的
    # OPENBAO_LDAP_AGENT_USERNAME——程序经 OpenBao LDAP auth 零交互取动态
    # MySQL 只读凭证时读取。加密 recipients 同 apipost（machines/zen14 与
    # users/jojo）。
    sops.secrets."openbao-ldap-agent/username" = {
      sopsFile = ../../../vars/per-machine/zen14/openbao-ldap-agent-username/username/secret;
      format = "binary";
    };

    # OpenBao LDAP agent 密码：密文由 clan vars 管理（clan/zen14.nix 的
    # openbao-ldap-agent-password generator，写入
    # vars/per-machine/zen14/openbao-ldap-agent-password/）。与用户名/地址配套
    # 渲染进 dsh.env（dsh-web 服务）与 default.env（终端 agent）的
    # OPENBAO_LDAP_AGENT_PASSWORD——程序经 OpenBao LDAP auth 零交互取动态
    # MySQL 只读凭证时读取。加密 recipients 同 apipost（machines/zen14 与
    # users/jojo）。
    sops.secrets."openbao-ldap-agent/password" = {
      sopsFile = ../../../vars/per-machine/zen14/openbao-ldap-agent-password/password/secret;
      format = "binary";
    };

    # OpenBao 集群访问地址：密文由 clan vars 管理（clan/zen14.nix 的
    # openbao-addr generator）。与 LDAP agent 凭据配套渲染进 dsh.env 与
    # default.env 的 BAO_ADDR——程序执行 bao CLI 时自动带上，无需手动
    # export。加密 recipients 同 apipost（machines/zen14 与 users/jojo）。
    sops.secrets."openbao-addr/addr" = {
      sopsFile = ../../../vars/per-machine/zen14/openbao-addr/addr/secret;
      format = "binary";
    };

    # DB MCP 端点与 token（2026-10-31）：密文由 clan vars 管理
    # （clan/zen14.nix 的 db-mcp-url / db-mcp-token generator）。渲染进
    # dsh.env 与 default.env 的 DB_MCP_URL / DB_MCP_TOKEN；pi 与 codex 的 MCP
    # 配置里以 sops 占位符直接内联（pi 不插值 url）。
    #
    # ⚠️ token 不是长期凭据：`bao login -method=oidc role=db-mcp -token-only` 的输出，
    # 3 天 periodic（服务端在剩余不足 48h 时自动续）。只有被 revoke 或连续 3 天
    # 没用过期才需要重跑 login 覆盖本 secret。
    sops.secrets."db-mcp/url" = {
      sopsFile = ../../../vars/per-machine/zen14/db-mcp-url/url/secret;
      format = "binary";
    };

    sops.secrets."db-mcp/token" = {
      sopsFile = ../../../vars/per-machine/zen14/db-mcp-token/token/secret;
      format = "binary";
    };

    # 全局 agent 指令（~/.agents/AGENTS.md，当前内容为通用协作偏好：先对齐
    # 再输出 / KISS / 优先根源重构 / 多步骤用有序列表 等）：全文 sops 加密
    # （仓库内 .sops.yaml zen14 规则，
    # systems/x86_64-linux/zen14/secrets/AGENTS.md），激活时解密渲染到共享
    # 根 ~/.agents/（与 ~/.agents/skills 同一约定根）。内容含集群地址等不宜
    # 明文入库的信息；不含密码（密码经 env 注入）。
    #
    # 消费方（各家全局指令路径不同，且 dsh/codex/pi 都没有 include 机制）：
    #   - dsh  : ~/.dsh/AGENTS.md（$DSH_HOME/AGENTS.md，dsh-agent-instructions 插件）
    #   - codex: ~/.codex/AGENTS.md（$CODEX_HOME/AGENTS.md；官方文档：优先
    #            AGENTS.override.md，缺省读 AGENTS.md）
    #   - pi   : ~/.pi/agent/AGENTS.md（pi 每目录只取一个 context file，
    #            无 include；由 sops 模板合成「pi 专属明文 + 本文档」，
    #            见 modules/home/pi 的 sops.templates."pi-agents-md"）
    # 前两者由下方 home.activation.linkSharedAgentsMd 建 symlink 指向真源；
    # claude（~/.claude/CLAUDE.md，支持 @import）本次未接。
    sops.secrets."agents/AGENTS.md" = {
      sopsFile = ../../../systems/x86_64-linux/zen14/secrets/AGENTS.md;
      format = "binary";
      path = "/home/${username}/.agents/AGENTS.md";
    };

    # 共享 AGENTS.md 的消费方软链（dsh / codex），必须在 sops-nix 渲染出真源
    # 之后执行。~/.dsh/AGENTS.md 在本改动前是 sops 直接管理的 symlink（secret
    # path 指向它），ln -sfn 会覆盖为新真源的链接，不留旧指向。
    home.activation.linkSharedAgentsMd = inputs.home-manager.lib.hm.dag.entryAfter [ "sops-nix" ] ''
      mkdir -p "$HOME/.agents" "$HOME/.dsh" "$HOME/.codex"
      ln -sfn "$HOME/.agents/AGENTS.md" "$HOME/.dsh/AGENTS.md"
      ln -sfn "$HOME/.agents/AGENTS.md" "$HOME/.codex/AGENTS.md"
    '';

    # anysearch CLI 运行时从 skill 目录读 .env（anysearch_cli.{sh,py,js} 的
    # _load_env：先 <script_dir>/.env，再 <script_dir>/../.env）。skill 由
    # modules/home/skills 投放到 ~/.agents/skills（pi / DSH / Codex）与
    # ~/.claude/skills（Claude Code），两个根各要一份 .env，否则 CLI 只拿到
    # 匿名额度。home-manager 的 recursive 投放走 lndir，只补源目录里存在的
    # 文件，不会删这里放进去的 .env。
    # bashrc 也 source 同一份（见 modules/home/bash 的 anysearch 块，路径取自本
    # 模板的 path），终端里启动的 agent 另有环境变量兜底。
    sops.templates."anysearch-env" = {
      path = "/home/${username}/.agents/skills/anysearch/.env";
      content = ''
        export ANYSEARCH_API_KEY="${config.sops.placeholder."anysearch/api_key"}"
      '';
    };

    sops.templates."anysearch-env-claude" = {
      path = "/home/${username}/.claude/skills/anysearch/.env";
      content = ''
        export ANYSEARCH_API_KEY="${config.sops.placeholder."anysearch/api_key"}"
      '';
    };

    sops.templates."tradingagents.env" = {
      path = "/home/${username}/.config/tradingagents/.env";
      content = ''
        # --- LLM Provider ---
        export TRADINGAGENTS_LLM_PROVIDER=deepseek

        # --- DeepSeek (sops-managed) ---
        export DEEPSEEK_API_KEY="${config.sops.placeholder."deepseek/api_key"}"

        # --- Anthropic-compatible (Zhipu via sops) ---
        export ANTHROPIC_API_KEY="${config.sops.placeholder."anthropic/api_key"}"
        export ANTHROPIC_BASE_URL="${config.sops.placeholder."anthropic/base_url"}"

        # --- Alpha Vantage (sops-managed) ---
        export ALPHA_VANTAGE_API_KEY="${config.sops.placeholder."alphavantage/api_key"}"

        # --- Optional overrides ---
        # export TRADINGAGENTS_DEEP_THINK_LLM=deepseek-chat
        # export TRADINGAGENTS_QUICK_THINK_LLM=deepseek-chat
        # export TRADINGAGENTS_OUTPUT_LANGUAGE=Chinese
      '';
    };

    # 投递工具的默认参数。单独一个文件，与 default.env 解耦：改默认 bucket
    # 不会影响 agent / 模型 key 的注入，也不会把无关变量带进终端环境。
    # 值末尾的换行必须裁掉：sops placeholder 会原样替换密文内容，而 clan vars
    # 的 prompt 文件天然带结尾换行；直接写进引号会让 source 后的变量变空。
    sops.templates."handoff-env" = {
      path = "/home/${username}/.config/handoff.env";
      content = ''
        HANDOFF_BUCKET="$(printf '%s' "${config.sops.placeholder."handoff/bucket"}" | tr -d '\n')"
        export HANDOFF_BUCKET
      '';
    };

    sops.templates."default-env" = {
      path = "/home/${username}/.config/default.env";
      content = ''

        export OPENAI_API_KEY="${config.sops.placeholder."openai/api_key"}"
        export OPENROUTER_API_KEY="${config.sops.placeholder."openrouter/api_key"}"
        export OPENCODE_API_KEY="${config.sops.placeholder."opencode/api_key"}"
        # NVIDIA NIM：pi 的 nvidia-nim 扩展 resolveRequiredNimApiKey 先查
        # auth.json、再回退 NVIDIA_NIM_API_KEY env。这里走 env 路径 ——
        # ~/.pi/agent/auth.json 是 agenix 的软链（agents/pi/auth.json.age），
        # 往里写 key 会把软链顶成普通文件，下次激活又被 agenix 覆盖回来。
        # dsh 侧同名变量在 dsh.env 里，同一个 clan var。
        export NVIDIA_NIM_API_KEY="${config.sops.placeholder."nvidia-nim/api_key"}"
        export DEEPSEEK_API_KEY="${config.sops.placeholder."deepseek/api_key"}"
        export ZAI_CODING_CN_API_KEY="${config.sops.placeholder."anthropic/api_key"}"
        # relay 网关唯一 key（clan vars relay/api-key）：dsh 的 deepseek-relay 与
        # relay 两条路由、pi 的两个同名 provider 全部引用这一个 env 名。旧
        # deepseek-relay/api-key 已于 2026-11-17 停用（网关侧 401 无效令牌），
        # 两把 key 分家的逻辑随之删除。pi 的 models.json 里 apiKey 写
        # "$RELAY_API_KEY" 引用（见 modules/home/llm-routes/routes.nix 的
        # apiKeyEnv），故此处必须 export，否则 pi 的 relay 模型缺 env 不可用。
        export RELAY_API_KEY="${config.sops.placeholder."relay/api_key"}"
        # Antigravity CLI（agy）：enterprise gateway 模式，凭据是 clan vars
        # agy-relay-url / agy-relay-key。线协议显式 openai——agy 默认 genai 走
        # /v1beta/models/...，本仓库的 relay 是 OpenAI 兼容层，讲
        # /v1/chat/completions 与 /v1/models；换 genai 网关时删掉这行。
        export AGY_LLM_GATEWAY_URL="${config.sops.placeholder."agy-relay/url"}"
        export AGY_LLM_GATEWAY_API_KEY="${config.sops.placeholder."agy-relay/api_key"}"
        export AGY_LLM_GATEWAY_WIRE_PROTOCOL=openai
        # GH_TOKEN 复用 github-mcp/api_token 同一份 PAT（clan/zen14.nix github-mcp-token），
        # 供 gh CLI / git 等读标准 GH_TOKEN 完成认证。单一来源，随 MCP token 一起轮换。
        export GH_TOKEN="${config.sops.placeholder."github-mcp/api_token"}"
        # Context7 MCP：pi 侧（npx stdio 版）读 CONTEXT7_API_KEY，pi 内置 mcp
        # 连接时对 env 做 ''${VAR} 插值，故必须出现在启动 pi 的 shell 环境里；
        # dsh 侧同名变量由 dsh.env 提供（同一份 context7/api_key）。
        export CONTEXT7_API_KEY="${config.sops.placeholder."context7/api_key"}"
        # Figma PAT：Framelink MCP（figma-developer-mcp，npx stdio）读 FIGMA_API_KEY
        # 鉴权，pi / claude-code 在启动 MCP 子进程时把该变量传下去；dsh 侧同名变量
        # 由 dsh.env 提供（同一份 figma/api_key）。
        export FIGMA_API_KEY="${config.sops.placeholder."figma/api_key"}"
        # HuggingFace token（clan vars huggingface-token）：hf CLI（huggingface_hub）
        # 与 transformers / datasets / vLLM 等库读 HF_TOKEN 自动鉴权（gated 模型
        # 下载也走它）。不用 `hf auth login`——那会把明文写到
        # ~/.cache/huggingface/token；env 变量是声明式的等价物。
        export HF_TOKEN="${config.sops.placeholder."huggingface/token"}"
        # Cachix auth token（clan vars cachix-auth-token）：cachix CLI 先读
        # CACHIX_AUTH_TOKEN，再回落 ~/.config/cachix/cachix.dhall，故不必跑
        # `cachix authtoken`（那会把明文写进 dhall）。变量名含 TOKEN，dsh 的
        # agent 子进程会被敏感名 scrub 擦掉，只在宿主进程与交互 shell 生效。
        export CACHIX_AUTH_TOKEN="${config.sops.placeholder."cachix/auth_token"}"

        # OpenBao LDAP agent 凭据（clan vars openbao-ldap-agent-username /
        # -password / openbao-addr）：终端 agent（codex 等）与 dsh 走同一套
        # 「LLDAP agent 用户 + bao login -method=ldap → 动态 MySQL 只读凭证」
        # 流程，凭据必须出现在 shell 环境里才可用（非交互子进程不会自己 source
        # 这个文件；codex 的 shell_environment_policy 继承全量 env 且不改默认
        # 排除表，故 export 后即可见）。dsh-web 另有 dsh.env（同源 secret），
        # 不经本文件。
        export OPENBAO_LDAP_AGENT_USERNAME="${config.sops.placeholder."openbao-ldap-agent/username"}"
        export OPENBAO_LDAP_AGENT_PASSWORD="${config.sops.placeholder."openbao-ldap-agent/password"}"
        export BAO_ADDR="${config.sops.placeholder."openbao-addr/addr"}"
        # DB MCP：pi 的 mcp.json 里 X-DB-MCP-Token 用 ''${DB_MCP_TOKEN} 插值，
        # 所以终端 shell 必须有这个变量；codex 走 config.toml 的 sops 占位符，
        # 不依赖 env（两处同源同一份 secret）。
        export DB_MCP_URL="${config.sops.placeholder."db-mcp/url"}"
        export DB_MCP_TOKEN="${config.sops.placeholder."db-mcp/token"}"
        # 聚合端点：Claude Code / eca 的 .claude.json 不是 sops 模板，只在
        # 运行时插值 ''${WORK_MCP_*}；pi / codex / dsh 走各自的 sops 模板或
        # dsh.env，不依赖这两个变量。
        export WORK_MCP_URL="${config.sops.placeholder."work/mcp_url"}"
        export WORK_MCP_TOKEN="${config.sops.placeholder."work/mcp_token"}"
      '';
    };

    # dsh-web 服务的环境文件（无 export 前缀，systemd EnvironmentFile 格式）。
    # sops 激活时把 placeholder 替换为真实密钥，比直接写进 unit 的 Environment 可靠。
    sops.templates."dsh.env" = {
      path = "/home/${username}/.config/dsh.env";
      mode = "0400";
      content = ''
        DEEPSEEK_API_KEY=${config.sops.placeholder."deepseek/api_key"}
        OPENAI_API_KEY=${config.sops.placeholder."openai/api_key"}
        RELAY_API_KEY=${config.sops.placeholder."relay/api_key"}
        DEEPSEEK_RELAY_BASE_URL=${config.sops.placeholder."deepseek-relay/base_url"}
        OPENROUTER_API_KEY=${config.sops.placeholder."openrouter/api_key"}
        RUNINFRA_GATEWAY_KEY=${config.sops.placeholder."runinfra/gateway_key"}
        OPENCODE_API_KEY=${config.sops.placeholder."opencode/api_key"}
        ZAI_CODING_CN_API_KEY=${config.sops.placeholder."anthropic/api_key"}
        APIPOST_MCP_TOKEN=${config.sops.placeholder."apipost-mcp/api_token"}
        WORK_MCP_TOKEN=${config.sops.placeholder."work/mcp_token"}
        WORK_MCP_URL=${config.sops.placeholder."work/mcp_url"}
        NVIDIA_NIM_API_KEY=${config.sops.placeholder."nvidia-nim/api_key"}
        GITHUB_MCP_TOKEN=${config.sops.placeholder."github-mcp/api_token"}
        CONTEXT7_API_KEY=${config.sops.placeholder."context7/api_key"}
        FIGMA_API_KEY=${config.sops.placeholder."figma/api_key"}
        # HuggingFace token（clan vars huggingface-token）：宿主进程读 HF_TOKEN
        # 交给 hf-shell-env 插件的 contributor；名字含 TOKEN 会被 agent
        # subprocess 的敏感名 scrub 擦除，agent 侧只能经受信通道
        # （DSH_HF_TOKEN）+ BASH_ENV 桥接拿回原名。
        HF_TOKEN=${config.sops.placeholder."huggingface/token"}
        # Cachix auth token（clan vars cachix-auth-token）：宿主进程内 cachix
        # push 可用；同 HF_TOKEN 一样含 TOKEN 会被 agent subprocess scrub。
        CACHIX_AUTH_TOKEN=${config.sops.placeholder."cachix/auth_token"}
        OPENBAO_LDAP_AGENT_USERNAME=${config.sops.placeholder."openbao-ldap-agent/username"}
        OPENBAO_LDAP_AGENT_PASSWORD=${config.sops.placeholder."openbao-ldap-agent/password"}
        BAO_ADDR=${config.sops.placeholder."openbao-addr/addr"}
        DB_MCP_URL=${config.sops.placeholder."db-mcp/url"}
        DB_MCP_TOKEN=${config.sops.placeholder."db-mcp/token"}
        # woodpecker-cli 凭据：bashrc 只 export 进交互 shell（WOODPECKER_TOKEN
        # 会被 dsh subprocess 的敏感名 scrub 擦除），dsh 侧经 shell-env 受信通道
        # 以 DSH_WOODPECKER_* 注入（见 modules/home/dsh 的 woodpecker-shell-env
        # 插件），此处渲染进 dsh-web 宿主进程 env 供该插件 resolve。
        WOODPECKER_SERVER=${config.sops.placeholder."woodpecker/server"}
        WOODPECKER_TOKEN=${config.sops.placeholder."woodpecker/token"}
        # dsh-mcp-btwy 的端点令牌（见上面 dsh-mcp/token 注释）：activation 从本
        # 文件读出它，写进 profile 的 dsh-mcp-server 行；不要写进 nix store。
        DSH_MCP_TOKEN=${config.sops.placeholder."dsh-mcp/token"}
        # 模型 bash 调用的自动桥接（见 home.file ".dsh/dsh-bash-env.sh"）：
        # bash 非交互启动时 source BASH_ENV，把 shell-env 注入的 DSH_WOODPECKER_*
        # 转回 WOODPECKER_*，woodpecker-cli 无需 agent 手动转换即可直接使用。
        BASH_ENV=/home/${username}/.dsh/dsh-bash-env.sh
        # dsh-web-fetch-http 走本地 sing-box http inbound（10086），绕过 fake-ip
        # 导致的 "resolves to a non-public IP address" SSRF 误拦：sib 的 DNS 是
        # fake-ip，本地解析必得 198.18.x，所以这组变量是必需的（见 2026-09-05
        # eb196d6）。切到 dae 时必须删掉这两行——dae 是透明代理、DNS 返回真实
        # IP，也没有本地代理端口。切换前提和验证步骤见 docs/dae-cilium-tcx.md。
        HTTP_PROXY=http://127.0.0.1:10086
        HTTPS_PROXY=http://127.0.0.1:10086
      '';
    };
  };
}
