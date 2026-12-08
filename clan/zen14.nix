# Clan vars-only machine config for zen14.
#
# 目的：仅用 clan 管理 zen14 的 aliyun work AK/SK（加密存储于 vars/per-machine/zen14/），
# 不接管 zen14 的系统构建（系统仍由 snowfall 的 systems/x86_64-linux/zen14 管理）。
#
# 消费方：snowfall 侧 zen14 配置用 sops-nix 直接引用 vars 生成的加密文件，
# 解密后渲染 ~/.aliyun/credentials（profile 名 work）；apipost token 则由
# jojo 的 home 级 sops（modules/home/sops）解密注入 dsh.env。
#
# ⚠️ 本文件所有 generator 都是单行凭据，末尾不能带换行——各 script 里的
# `tr -d '\n'` 只在 `clan vars generate` 路径上生效；`clan vars set` 是
# 「原样写入」，绕过 script。所以：
#   - 交互式 `clan vars set <machine> <gen>/<file>`：回车不算值的一部分，安全；
#   - 管道写入必须用 `printf '%s'`（**不要** `printf '%s\n'`），否则换行会进
#     值里。实测后果：换行随 sops 占位符进 ~/.codex/config.toml，TOML 字符串
#     跨行 → codex 报 "missing comma between key-value pairs"，整个 config 拒绝加载；
#     同理 default.env 的 export 值也会带上换行。
#   - 已写错时用 `clan vars get ... | tr -d '\n' | ...` 重新 set 修正。
{
  clan.core.vars.generators.aliyun-work = {
    prompts.access-key-id = {
      description = "Aliyun work AccessKey ID";
    };
    files.access-key-id.secret = true;

    prompts.access-key-secret = {
      description = "Aliyun work AccessKey Secret";
      type = "hidden";
    };
    files.access-key-secret.secret = true;

    # clan 的 prompt 文件以换行结尾，secret 一律 str 类型；单行凭据必须去掉
    # 结尾换行，否则消费方拿到的值会自带 \n（TOML/请求头等严格上下文直接报错）。
    script = ''
      tr -d '\n' < $prompts/access-key-id > $out/access-key-id
      tr -d '\n' < $prompts/access-key-secret > $out/access-key-secret
    '';
  };

  # 个人（self）阿里云账号的 AK/SK，与 work 完全分开：两个账号、两套权限，
  # 泄一个不影响另一个。消费方同 work：渲染成 ~/.aliyun/credentials 的
  # [self] profile 与 config.json 里的 self 条目。
  # 换值：clan vars set zen14 aliyun-self/access-key-id
  clan.core.vars.generators.aliyun-self = {
    prompts.access-key-id = {
      description = "Aliyun self (personal) AccessKey ID";
    };
    files.access-key-id.secret = true;

    prompts.access-key-secret = {
      description = "Aliyun self (personal) AccessKey Secret";
      type = "hidden";
    };
    files.access-key-secret.secret = true;

    script = ''
      tr -d '\n' < $prompts/access-key-id > $out/access-key-id
      tr -d '\n' < $prompts/access-key-secret > $out/access-key-secret
    '';
  };

  # 投递用的 age 私钥。packages/handoff 只固化公钥（用于加密），私钥留在
  # 这里加密保存，需要取件时再取出。
  # 换值：clan vars set zen14 handoff-key/secret-key
  clan.core.vars.generators.handoff-key = {
    prompts.secret-key = {
      description = "age secret key for handoff deliveries";
      type = "hidden";
    };
    files.secret-key.secret = true;

    script = ''
      tr -d '\n' < $prompts/secret-key > $out/secret-key
    '';
  };

  # 投递用的默认 bucket 名。不是凭据，但不写进公开仓库的明文，因此也走 clan
  # vars；由 sops template 渲染成 ~/.config/handoff.env，登录 shell 自动 source。
  # 换值：clan vars set zen14 handoff-bucket/bucket
  clan.core.vars.generators.handoff-bucket = {
    prompts.bucket = {
      description = "default bucket name for handoff deliveries";
      type = "hidden";
    };
    files.bucket.secret = true;

    # 用 printf 而不是 tr：prompt 文件末尾带换行，必须裁干净，否则值进入
    # env 文件后会把换行带进引号，source 后变量变成空。
    script = ''
      printf '%s' "$(cat $prompts/bucket)" > $out/bucket
    '';
  };

  # ApiPost 开放平台的 MCP api-token（https://open.apipost.net/mcp 认证头）。
  # 消费方：homes/x86_64-linux/jojo 的 home 级 sops 引用本加密文件，
  # 渲染进 dsh.env，由 dsh 的 mcp-client 插件以 process.env.APIPOST_MCP_TOKEN 读取。
  # 平台 MCP 的长期令牌（自助页面 https://auth.example.net/portal 生成）。
  # 有效期自选（7 天 ~ 10 年）；吊销后各服务在下一个请求就拒绝（服务端每请求查一次）。
  # 平台 MCP 的端点地址（换环境/迁移只改这里，不动代码）。
  clan.core.vars.generators.work-mcp-url = {
    prompts.url = {
      description = "平台 MCP 端点（例如 https://<host>/mcp）";
    };
    files.url.secret = true;

    script = ''
      tr -d '\n' < $prompts/url > $out/url
    '';
  };

  clan.core.vars.generators.work-mcp-token = {
    prompts.api-token = {
      description = "平台 MCP 长期令牌（自助页面生成）";
      type = "hidden";
    };
    files.api-token.secret = true;

    script = ''
      tr -d '\n' < $prompts/api-token > $out/api-token
    '';
  };

  clan.core.vars.generators.apipost-mcp-token = {
    prompts.api-token = {
      description = "ApiPost MCP api-token";
      type = "hidden";
    };
    files.api-token.secret = true;

    script = ''
      tr -d '\n' < $prompts/api-token > $out/api-token
    '';
  };

  # build.nvidia.com 的 NIM API key（nvapi-...，免费档 40 req/min、1000 credits）。
  # 消费方：home sops 渲染进 dsh.env 的 NVIDIA_NIM_API_KEY（dsh nvidia-nim
  # provider）；pi 模块 activation 合并进 ~/.pi/agent/auth.json（pi-nvidia-nim
  # 扩展）。换 key：clan vars set zen14 nvidia-nim-api-key/api-key
  clan.core.vars.generators.nvidia-nim-api-key = {
    prompts.api-key = {
      description = "NVIDIA NIM API key (nvapi-...)";
      type = "hidden";
    };
    files.api-key.secret = true;

    script = ''
      tr -d '\n' < $prompts/api-key > $out/api-key
    '';
  };

  # OpenCode Go 网关 key（https://opencode.ai/inference/go/v1）。
  # 消费方：home sops 渲染进 dsh.env（dsh opencode-go provider 的 apiKeyEnv）
  # 与 default.env（终端 agent 的 OPENCODE_API_KEY）。
  # 换 key：clan vars set zen14 opencode-api-key/api-key
  clan.core.vars.generators.opencode-api-key = {
    prompts.api-key = {
      description = "OpenCode Go gateway API key";
      type = "hidden";
    };
    files.api-key.secret = true;

    script = ''
      tr -d '\n' < $prompts/api-key > $out/api-key
    '';
  };

  # 企业 openai relay 的历史 API key + 共享 base URL。
  # api-key 保留给 openai-relay 自身，不跟随 deepseek-relay 轮换；base-url 仍由
  # dsh 的 deepseek-relay 与内置 catalog 路由 openai 共同消费。
  # 换值：clan vars set zen14 openai-relay/api-key（或 /base-url）
  clan.core.vars.generators.openai-relay = {
    prompts.api-key = {
      description = "OpenAI relay API key (sk-...)";
      type = "hidden";
    };
    prompts.base-url = {
      description = "OpenAI relay base URL (https://.../v1)";
      type = "line";
    };
    files.api-key.secret = true;
    files.base-url.secret = true;

    script = ''
      tr -d '\n' < $prompts/api-key > $out/api-key
      tr -d '\n' < $prompts/base-url > $out/base-url
    '';
  };

  # 企业 relay 网关唯一的 API key（原「多厂商」key）。2026-11-17 起 dsh 的
  # deepseek-relay 与 relay 两条路由、pi 侧两个 provider、codex 的 model_provider
  # 全部用它 —— 旧的 deepseek-relay/api-key 已被网关判为无效令牌（401），
  # generator 一并删除，key 不再按路由分家。
  # 消费方：home sops 渲染进 dsh.env 与 default.env 的 RELAY_API_KEY。
  # 换值：clan vars set zen14 relay/api-key
  clan.core.vars.generators.relay = {
    prompts.api-key = {
      description = "Multi-vendor relay API key (sk-...)";
      type = "hidden";
    };
    files.api-key.secret = true;

    script = ''
      tr -d '\n' < $prompts/api-key > $out/api-key
    '';
  };

  # Antigravity CLI（agy，home packages 的 pkgs-nix-ai.antigravity-cli）的中转。
  # agy 走自己的 enterprise gateway 模式：官方文档的 AGY_LLM_GATEWAY_* 环境变量
  # （https://docs.cloud.google.com/gemini/enterprise/docs/ai-developer-tools/connect-enterprise-gateway）。
  # 线协议固定 openai（default.env 里显式 export）：agy 自己拼 /v1/chat/completions
  # 与 /v1/models，所以 url 只写网关**根地址**，不带 /v1、不带 /v1beta。
  # 消费方：home sops 渲染进 default.env，终端里启动的 agy 直接生效。
  # 换值：clan vars set zen14 agy-relay-url/url（或 agy-relay-key/api-key）
  clan.core.vars.generators.agy-relay-url = {
    prompts.url = {
      description = "Antigravity CLI gateway base URL (https://host, no /v1)";
      type = "line";
    };
    files.url.secret = true;

    script = ''
      tr -d '\n' < $prompts/url > $out/url
    '';
  };

  clan.core.vars.generators.agy-relay-key = {
    prompts.api-key = {
      description = "Antigravity CLI gateway API key";
      type = "hidden";
    };
    files.api-key.secret = true;

    script = ''
      tr -d '\n' < $prompts/api-key > $out/api-key
    '';
  };

  # DSH MCP 端点的持有者令牌（dsh-mcp-btwy 在常驻 Harness 上发布 /mcp）。
  # 外部 harness（Hermes）用 Authorization: Bearer 调用；必须是固定值，否则
  # 插件每次启动都会重新生成，外部配置随之失效。
  # 消费方：home sops 渲染进 dsh.env 的 DSH_MCP_TOKEN（profile 行配置引用它），
  # Hermes 侧 hermes.env 的同名变量（mcp_servers 的 header 引用它）。
  # 换值：clan vars set zen14 dsh-mcp-token/token
  clan.core.vars.generators.dsh-mcp-token = {
    prompts.token = {
      description = "Bearer token for the DSH MCP endpoint (dsh-mcp-btwy)";
      type = "hidden";
    };
    files.token.secret = true;

    script = ''
      tr -d '\n' < $prompts/token > $out/token
    '';
  };

  # DeepSeek 官方平台（api.deepseek.com）的 API key。原先存私有 nix-secrets 仓库的
  # sops env.yaml（deepseek/api_key），2026-09-20 迁入 clan vars——官方 key 与
  # relay key 各自单一来源，轮换只改 clan vars，不再需要改私有仓库 + 更新
  # flake.lock 的 mysecrets input。
  # 消费方：home sops 渲染进 dsh.env 的 DEEPSEEK_API_KEY（dsh 内置
  # deepseek-official 路由与 dsh-web-search-deepseek）、default.env（终端 agent：
  # pi / codex / claude 经 ~/.bashrc source）、tradingagents.env。
  # 注意：nova13 的 hermes-agent / tradingagents 仍从私有仓库 env.yaml 读同名
  # key（另一台机器、另一套 age recipients），换值时要单独同步那台机器。
  # 换值：clan vars set zen14 deepseek-api-key/api-key
  clan.core.vars.generators.deepseek-api-key = {
    prompts.api-key = {
      description = "DeepSeek 官方 API key (sk-..., api.deepseek.com)";
      type = "hidden";
    };
    files.api-key.secret = true;

    script = ''
      tr -d '\n' < $prompts/api-key > $out/api-key
    '';
  };

  # Figma Personal Access Token（figd_...，Settings → Security → Personal
  # access tokens）。消费方：Framelink MCP（figma-developer-mcp）以
  # FIGMA_API_KEY 读取——pi/claude-code 走 default.env，dsh 走 dsh.env，
  # codex 走 config.toml 的 sops 占位符。三处同一个 secret，轮换只改 clan vars。
  #
  # 为什么用 PAT 而非官方 OAuth：Figma 官方远端 mcp.figma.com 只服务其
  # catalog 白名单客户端（实测 DCR 按 client_name 放行，仅 "Claude Code" /
  # "Codex" 通过，pi/dsh/Cursor/VS Code 均 403）。PAT 是静态密钥，可声明式管理，
  # 且四个 agent 共用一套配置。换值：clan vars set zen14 figma-api-key/api-key
  clan.core.vars.generators.figma-api-key = {
    prompts.api-key = {
      description = "Figma Personal Access Token (figd_...)";
      type = "hidden";
    };
    files.api-key.secret = true;

    script = ''
      tr -d '\n' < $prompts/api-key > $out/api-key
    '';
  };

  # OpenBao LDAP agent 用户名 + 密码：OpenBao 的 LDAP auth（LLDAP 用户，agent
  # 通道）用于程序零交互获取动态 MySQL 只读凭证（读 database/creds/...）。
  # 消费方：home sops 渲染进 dsh.env（dsh-web 服务）与 default.env（终端
  # agent：codex / pi / Claude Code 等，经 ~/.bashrc source）的
  # OPENBAO_LDAP_AGENT_USERNAME / OPENBAO_LDAP_AGENT_PASSWORD / BAO_ADDR。换值：
  # clan vars set zen14 openbao-ldap-agent-password/password
  # clan vars set zen14 openbao-ldap-agent-username/username
  # clan vars set zen14 openbao-addr/addr
  clan.core.vars.generators.openbao-ldap-agent-password = {
    prompts.password = {
      description = "OpenBao LDAP agent 用户密码";
      type = "hidden";
    };
    files.password.secret = true;

    script = ''
      tr -d '\n' < $prompts/password > $out/password
    '';
  };

  clan.core.vars.generators.openbao-ldap-agent-username = {
    prompts.username = {
      description = "OpenBao LDAP agent 用户名（LLDAP 用户）";
    };
    files.username.secret = true;

    script = ''
      tr -d '\n' < $prompts/username > $out/username
    '';
  };

  clan.core.vars.generators.openbao-addr = {
    prompts.addr = {
      description = "OpenBao 集群访问地址（HTTPS URL）";
    };
    files.addr.secret = true;

    script = ''
      tr -d '\n' < $prompts/addr > $out/addr
    '';
  };

  # DB MCP 端点（2026-10-31）。消费方：home sops 渲染进 dsh.env / default.env 的
  # DB_MCP_URL；pi 与 codex 侧以 sops 占位符直接写进配置文件（pi 的 url 不做
  # ${VAR} 插值）。换值：clan vars set zen14 db-mcp-url/url
  clan.core.vars.generators.db-mcp-url = {
    prompts.url = {
      description = "DB MCP 端点（HTTPS URL，形如 https://<host>/mcp）";
    };
    files.url.secret = true;

    script = ''
      tr -d '\n' < $prompts/url > $out/url
    '';
  };

  # DB MCP 的 OpenBao token（2026-10-31）。不是 API key，而是
  # `bao login -method=oidc role=db-mcp -token-only` 的输出：3 天 periodic，
  # 只要 3 天内用过一次就由服务端自动续期，正常不需要换。
  #
  # ⚠️ 什么时候要换：被 `bao token revoke -accessor` 撤销、或连续 3 天没用过期。
  #   换法就是重跑那条 login，把 stdout 整行粘过来：
  #     bao login -method=oidc role=db-mcp -token-only | clan vars set zen14 db-mcp-token/token
  #   注意 `clan vars set` 是「原样写入」，管道里的换行会进值里（config.toml 会
  #   因此拒绝加载）—— 用 $() 或 printf '%s' 去掉结尾换行。
  clan.core.vars.generators.db-mcp-token = {
    prompts.token = {
      description = "DB MCP 的 OpenBao token（bao login -method=oidc role=db-mcp -token-only 的输出）";
      type = "hidden";
    };
    files.token.secret = true;

    script = ''
      tr -d '\n' < $prompts/token > $out/token
    '';
  };

  # GitHub 远程 MCP server 的 PAT（github_pat_... 或 ghp_...，至少 repo scope）。
  # 消费方：home sops 渲染进 dsh.env 的 GITHUB_MCP_TOKEN，dsh 的 mcp-client 插件
  # （mcp-github）以 process.env.GITHUB_MCP_TOKEN 拼 Bearer 头。换 key：
  # clan vars set zen14 github-mcp-token/api-token
  clan.core.vars.generators.github-mcp-token = {
    prompts.api-token = {
      description = "GitHub MCP personal access token";
      type = "hidden";
    };
    files.api-token.secret = true;

    script = ''
      tr -d '\n' < $prompts/api-token > $out/api-token
    '';
  };

  # Context7 文档 MCP（https://mcp.context7.com/mcp，Upstash 托管）的 API key
  # （ctx7sk-...）。远程端点无 key 可用但限流，带 key 提升配额。原存 claude 侧
  # agenix claude.settings.json（stdio 版 @upstash/context7-mcp），DSH 侧改用
  # 远程 streamable-http 端点 + CONTEXT7_API_KEY 请求头，密文统一入 clan vars。
  # 消费方：home sops 渲染进 dsh.env 的 CONTEXT7_API_KEY（dsh mcp-context7）。
  # 换 key：clan vars set zen14 context7-api-key/api-key
  clan.core.vars.generators.context7-api-key = {
    prompts.api-key = {
      description = "Context7 API key (ctx7sk-...)";
      type = "hidden";
    };
    files.api-key.secret = true;

    script = ''
      tr -d '\n' < $prompts/api-key > $out/api-key
    '';
  };

  # HuggingFace access token（hf_...，https://huggingface.co/settings/tokens）。
  # 消费方：home sops（modules/home/sops/default.nix）引用本加密文件，渲染进
  # default.env 的 HF_TOKEN——hf CLI（huggingface_hub）与 transformers /
  # datasets 等库读该变量自动鉴权。
  # 换值：clan vars set zen14 huggingface-token/token
  clan.core.vars.generators.huggingface-token = {
    prompts.token = {
      description = "HuggingFace access token (hf_...)";
      type = "hidden";
    };
    files.token.secret = true;

    script = ''
      tr -d '\n' < $prompts/token > $out/token
    '';
  };

  # Cachix 二进制缓存的 auth token（https://app.cachix.org → Account → Auth Tokens，
  # 形如 22 字节 base64）。消费方：home sops（modules/home/sops/default.nix）引用
  # 本加密文件，渲染进 dsh.env（dsh-web 宿主进程）与 default.env（终端 agent）的
  # CACHIX_AUTH_TOKEN——cachix CLI 先查该环境变量，缺失才回落到
  # ~/.config/cachix/cachix.dhall，所以不必跑 `cachix authtoken`（那条路会把
  # 明文写进 config.dhall，脱离声明式管理）。
  # 换值：clan vars set zen14 cachix-auth-token/token
  clan.core.vars.generators.cachix-auth-token = {
    prompts.token = {
      description = "Cachix auth token (app.cachix.org → Auth Tokens)";
      type = "hidden";
    };
    files.token.secret = true;

    script = ''
      tr -d '\n' < $prompts/token > $out/token
    '';
  };

  # Cloudflare R2 的 S3 兼容凭据（CF 后台 → R2 → Manage R2 API Tokens → 创建后
  # 只显示一次的那组）。注意这组与 Account API Token 不通用：
  #   - R2 这组是 S3 协议用（Access Key ID / Secret Access Key / endpoint），
  #     给 rclone、aws-cli、s3cmd 这类客户端；
  #   - Account API Token（Cloudflare Tunnel / DNS 管理）是另一套，见
  #     cloudflare-api-token。
  # 换值：clan vars set zen14 cloudflare-r2/access-key-id（其余同理）
  clan.core.vars.generators.cloudflare-r2 = {
    prompts.access-key-id = {
      description = "Cloudflare R2 Access Key ID";
      type = "hidden";
    };
    prompts.secret-access-key = {
      description = "Cloudflare R2 Secret Access Key";
      type = "hidden";
    };
    prompts.endpoint = {
      description = "Cloudflare R2 S3 endpoint (https://<account-id>.r2.cloudflarestorage.com)";
      type = "line";
    };
    files.access-key-id.secret = true;
    files.secret-access-key.secret = true;
    files.endpoint.secret = true;

    script = ''
      tr -d '\n' < $prompts/access-key-id > $out/access-key-id
      tr -d '\n' < $prompts/secret-access-key > $out/secret-access-key
      tr -d '\n' < $prompts/endpoint > $out/endpoint
    '';
  };

  # Cloudflare Account API Token（cfat_ 前缀），用于 Cloudflare Tunnel / DNS 的
  # API 调用（如 cloudflared tunnel create、同步 DNS 记录）。
  # 权限按最小化给：Account → Cloudflare Tunnel:Edit + Zone → DNS:Edit。
  # 换值：clan vars set zen14 cloudflare-api-token/token
  clan.core.vars.generators.cloudflare-api-token = {
    prompts.token = {
      description = "Cloudflare Account API Token (cfat_...)";
      type = "hidden";
    };
    files.token.secret = true;

    script = ''
      tr -d '\n' < $prompts/token > $out/token
    '';
  };
}
