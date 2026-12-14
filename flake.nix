{
  description = "A template that shows all standard flake outputs";

  inputs = {
    nixpkgs-unstable.url = "github:nixos/nixpkgs/nixos-unstable";

    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
    agenix.url = "github:ryantm/agenix";

    home-manager.url = "github:nix-community/home-manager/release-26.05";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";

    # CachyOS 内核（xddxdd/nix-cachyos-kernel）。rev 显式钉死、与 nix-config-vps
    # 的 flake.lock 相同：内核派生由这份 flake 自带的 nixpkgs 决定（见下方
    # overlays 里的 overlays.pinned），rev 不同 = 派生不同 = zrubing.cachix.org
    # 里已推的那份用不上，zen14 得重编整颗内核。
    # 升级内核时改这里的 rev，并同步两边的 override。
    nix-cachyos-kernel.url = "github:xddxdd/nix-cachyos-kernel/dbae8dc454556968710401643aa2c6867d166440";

    clan-core.url = "github:clan-lol/clan-core";

    claude-code.url = "github:sadjow/claude-code-nix";

    llm-agents.url = "github:numtide/llm-agents.nix";

    # cargo-nix-plugin input 于 2026-10 移除：它只在全局注入 plugin-files 时有意义，
    # 而全局注入会让任何外来 nix（clan 自带 2.31.5、nixpkgs 的 2.34.9）ABI 崩掉。
    # 本仓库与 nix-config-vps 都已无消费方（后者 tuic 改用上游 release 二进制）。
    # 要恢复 crate 级构建，按上游方式「插件与 nix 成对」使用。

    # deepseek-harness 上游源码，只给 dsh-blackhole 适配器用（esbuild 打
    # pi-blackhole 所需的 workspace 检查，见 plugins/dsh-blackhole/build.nix）。
    # flake=false 让 flake.lock 锁住 rev；nix flake update deepseek-harness-src
    # 可拉新。dsh 本体不再从这里构建，见下方 deepseek-harness input。
    deepseek-harness-src = {
      url = "github:deepseek-ai/deepseek-harness?ref=dsh-v0.1.7-rc.1";
      flake = false;
    };

    # 社区 Nix 打包层（Moraxyc/deepseek-harness.nix）—— dsh 的唯一来源。
    #
    # 2026-10-29 起 installation、官方 bundle、装配代码、bundle 清单全部取自这一个 rev：
    #   · installation = packages.<system>.dsh-runtime（@deepseek-ai/dsh 安装树，
    #     源码构建产物，有 cachix）；
    #   · bundles      = legacyPackages.<system>.bundles（base/headless/web-app/tui +
    #     16 个可选，与 installation 同 rev，版本恒自洽）。
    # 此前 kernel 取自 llm-agents 的 npm 产物，两个 input 跟的版本线不同
    # （llm-agents 跟 npm `next`，本仓库跟 GitHub main）—— 0.2.2-alpha.2 新增的
    # 4 个 bundle 在 npm 上没有对应版本，一次 update 就把构建打断。
    #
    # 缓存：deepseek-harness-nix.cachix.org（已在本机 substituters 里）实测有效，
    # installation/dsh/官方 bundle 全部命中，`nix flake update` 是下载不是编译。
    # 唯一不在缓存里的是本仓库的 runtimePatched（见 pkgs/dsh-local）：它按输入哈希
    # 缓存，只在上游 rev 变化或补丁本身改动时重跑一次。
    #
    # 为什么引它而不是 vendored（2026-09-29 决策）：本仓库此前把它的
    # pkgs/ + lib/ 复制进 pkgs/dsh-moraxyc*（26 个文件），只能手工跟上游。
    # 消费方式见 modules/home/dsh 与 pkgs/dsh-local。
    #
    # 2026-11-12 已移植到上游新装配模型（d9000414 引入的 dsh-runtime），
    # pkgs/dsh-local 里 kernelPatched → runtimePatched、dsh-kernel → runtime。
    # 不要把这个 input 钉回旧 rev：旧模型（dsh-kernel + 每个 bundle 各自 deploy）
    # 已从上游删除。
    deepseek-harness = {
      url = "github:Moraxyc/deepseek-harness.nix";
    };

    pi-guardrails-src = {
      url = "github:zrubing/pi-guardrails?rev=712a2ae0b5150a867414bfcb99049128339dc44a";
      flake = false;
    };

    # RunInfra 的策划数据（models.json / patch.json / custom-models.json）。
    # 只作 dsh 路由的 seed 与 compat 覆盖来源：pi 侧 2026-09-30 起不再跑这个
    # 上游扩展（它内嵌清单且永不删 id），改读 dsh autosync 发布的 catalog。
    pi-runinfra-provider-src = {
      url = "github:monotykamary/pi-runinfra-provider?rev=42c8ff4db0d039499daf81a8806819068bf1789c";
      flake = false;
    };

    # pi-blackhole (k0valik) @0.5.17 —— rev 与 npm 0.5.17 的 gitHead 一致（npm registry 实测），
    # 确定性 compile() + recall 检索核心。dsh 无法加载 pi extension，这里只取它的纯 JS 核心
    # （见 modules/home/dsh 的 dsh-blackhole 构建：esbuild 打 src/core + src/extract 子集），
    # dsh 侧以 to-pi.js 适配 Message 形状并薄封装。
    pi-blackhole-src = {
      url = "github:k0valik/pi-blackhole?rev=c0e282ae1938eaf8eb9faae6e473e3a1027b5c1f";
      flake = false;
    };

    catppuccin-bat = {
      url = "github:catppuccin/bat";
      flake = false;
    };

    # Emacs Overlays
    emacs-overlay = {
      url = "github:nix-community/emacs-overlay";
    };

    # doom-emacs is a configuration framework for GNU Emacs.
    # Doom Emacs v3: core framework + external modules.
    doomemacs = {
      url = "github:doomemacs/core";
      flake = false;
    };

    doom-modules = {
      url = "github:doomemacs/modules/28f09d8afe81fa47ab83020b072f0dfa2f79dbdb";
      flake = false;
    };

    # Neomacs：Rust/GPU 重写的 Emacs fork。它的启动链不经过 GNU 的
    # `startup--load-user-init-file`，Doom 的 early-init reroute 不会发生，
    # 所以用 modules/home/neomacs/init.el 的 shim 补齐 `config.el` 的加载。
    #
    # 不 follows 本仓库 nixpkgs：上游按自己 flake.lock 里的 nixpkgs 构建并推到
    # eval-exec.cachix.org，nixpkgs rev 一变 store path 全变、缓存必然 404
    # （同 noctalia 的理由）。
    neomacs = {
      url = "github:eval-exec/neomacs/v0.0.22";
    };

    flake-utils.url = "github:numtide/flake-utils";

    flake-utils-plus = {
      url = "github:gytis-ivaskevicius/flake-utils-plus";
      inputs.flake-utils.follows = "flake-utils";
    };

    flake-compat.url = "github:edolstra/flake-compat";

    # The name "snowfall-lib" is required due to how Snowfall Lib processes your
    # flake's inputs.
    snowfall-lib = {
      url = "github:snowfallorg/lib";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    niri.url = "github:sodiboo/niri-flake";

    tree-sitter-grammars.url = "github:marsam/tree-sitter-grammars";

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    fast-nix-gc = {
      url = "github:Mic92/fast-nix-gc";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # containerd snapshotter：让容器镜像的"层"变成一组 /nix/store 路径，
    # 由 containerd 直接从 store 挂出来，不与镜像/registry 重复存字节。
    # 只给 zen14 的 browseros-neo 试水用，podman 不支持自定义 snapshotter。
    nix-snapshotter = {
      url = "github:pdtpartners/nix-snapshotter";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    k0s-nix.url = "github:zrubing/k0s-nix/main";

    # ⚠️ 不要把 rime 的 .gram 做成 flake input（曾经有过 `rime-3gram`）。
    # 上游（RIME-LMDG 的 LTS release）**原地覆盖**同一个 tag + 同名 asset，
    # 内容一变 flake.lock 的 narHash 就失效；而 flake input 的求值是**全局**的
    # —— 连不装 fcitx5 的机器，`nixos-rebuild` 都会在 eval 阶段直接失败
    # （2026-10-26 实测 nova13 被一个 home 模块的数据文件卡死，同一 URL 前后三
    #  次抓到的 narHash 各不相同）。它现在是普通 fetchurl，见
    #  modules/home/fcitx5 里的 hash 与升级流程。

    # subagents = {
    #   url = "git+ssh://git@github.com/wshobson/agents?ref=main";
    #   flake = false;
    # };

    # subagents2 = {
    #   url = "git+ssh://git@github.com/VoltAgent/awesome-claude-code-subagents";
    #   flake = false;
    # };

    # noctalia-qs-patched = {
    #   url = "path:./third_party/noctalia-qs-patched";
    #   inputs.nixpkgs.follows = "nixpkgs-unstable";
    # };

    # noctalia = {
    #   url = "github:noctalia-dev/noctalia-shell/cachix";
    #   inputs.nixpkgs.follows = "nixpkgs-unstable";
    #   inputs.noctalia-qs.follows = "noctalia-qs-patched";
    # };
    #
    # noctalia 的 nixpkgs 必须与它自己 flake.lock 里锁的那份**完全一致**。
    # 上游 CI（.github/workflows/cachix.yml）就是在那个 nixpkgs 下构建并推到
    # noctalia.cachix.org 的；nixpkgs 一变，bash/stdenv/wayland 等输入的 store
    # path 全变，noctalia 派生 hash 随之改变，缓存必然 404、只能源码重建。
    #
    # 所以这里 follows 到 noctalia-nixpkgs，而不是跟随本仓库的 nixpkgs-unstable
    # （那条路只有和上游锁撞在同一 rev 上时才碰巧命中）。代价是多一份 nixpkgs
    # 求值；收益是只要 rev 对得上就 100% 替代，不编译。
    #
    # 升 noctalia 时两处一起改：
    #   1) 下面 noctalia 的 rev；
    #   2) noctalia-nixpkgs 的 rev = 新 rev 仓库里 flake.lock 的
    #      `nodes.nixpkgs.locked.rev`（用 rev 形式而不是 channels.nixos.org
    #      的 tarball URL，后者会被 nix flake update 重新解析成当天最新）。
    noctalia-nixpkgs = {
      url = "github:NixOS/nixpkgs/fe13242281a67641c0102cdb1087f0ebe586c7df";
    };

    noctalia = {
      url = "github:noctalia-dev/noctalia-shell/c42ffe51fa45087faeae29e5cf00ef2df623abcb";
      inputs.nixpkgs.follows = "noctalia-nixpkgs";
    };

    gpui-shell = {
      url = "github:zrubing/gpui-shell";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    antigravity-nix = {
      url = "github:jacopone/antigravity-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    design-doc-mermaid = {
      url = "github:SpillwaveSolutions/design-doc-mermaid?rev=e13f987306d5cd7a34f541927a3228343dd90e45";
      flake = false;
    };

    caveman-skills = {
      url = "github:JuliusBrussee/caveman?rev=84cc3c14fa1e10182adaced856e003406ccd250d";
      flake = false;
    };

    anysearch-skill = {
      url = "github:anysearch-ai/anysearch-skill?rev=db3d76e5597aec7261257be5322dd211c9d9bb87";
      flake = false;
    };

    superpowers = {
      url = "github:obra/superpowers?rev=6fd4507659784c351abbd2bc264c7162cfd386dc";
      flake = false;
    };

    mattpocock-skills = {
      url = "github:mattpocock/skills?rev=9603c1cc8118d08bc1b3bf34cf714f62178dea3b";
      flake = false;
    };

    # ADHD 系 skill（2026-09-09 从手动真实目录转为声明式管理）
    # adhd：并行发散构思，description 含 brainstorm/design/naming 等触发词，会自动触发
    # i-have-adhd：输出风格整形，SKILL.md 带 disable-model-invocation，只经用户显式调用
    adhd-skill = {
      url = "github:UditAkhourii/adhd?rev=16dc239ff186b869372e75095cfa58fc0ee89927";
      flake = false;
    };

    i-have-adhd-skill = {
      url = "github:ayghri/i-have-adhd?rev=24d22f783e57cb73c957848b588c6f651b6f9cd8";
      flake = false;
    };

    process-compose = {
      url = "github:F1bonacc1/process-compose";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    ########################  My own repositories  #########################################
    # my private secrets, it's a private repository, you need to replace it with your own.
    # use ssh protocol to authenticate via ssh-agent/ssh-key, and shallow clone to save time
    mysecrets = {
      url = "git+ssh://git@github.com/zrubing/nix-secrets.git?ref=main";
      flake = false;
    };

    # 私有 skill 仓库（multica / dsh 的 agent runbook）。里面是内部标识符
    # （issuer、集群名、路径），所以不进本仓库的明文，只以 flake input 钉 rev
    # 的方式引用，由 host 上的 oneshot 推送到 multica。更新：nix flake update agent-skills
    agent-skills = {
      url = "git+ssh://git@github-agent-skills/zrubing/agent-skills.git?ref=main";
      flake = false;
    };

  };
  outputs =
    { self, ... }@inputs:
    let
      lib = inputs.snowfall-lib.mkLib {
        inherit inputs;
        src = ./.;
      };
    in
    let
      snowfall = lib.mkFlake {

        # Add modules to all NixOS systems.
        systems.modules.nixos = with inputs; [
          agenix.nixosModules.default
          sops-nix.nixosModules.sops
          fast-nix-gc.nixosModules.default
          k0s-nix.nixosModules.default
        ];

        systems.modules.darwin = with inputs; [ ];

        homes.modules = with inputs; [
          noctalia.homeModules.default
          niri.homeModules.niri
          #niri.nixosModules.niri
          agenix.homeManagerModules.default
          sops-nix.homeManagerModules.sops
        ];

        # 顶级 overlays：snowfall 把它喂给 channels.nixpkgs.overlaysBuilder，
        # 应用到默认 nixpkgs channel。
        overlays = [
          inputs.k0s-nix.overlays.default
          inputs.process-compose.overlays.default
          # 提供 pkgs.nix-snapshotter.buildImage（层=store 路径的镜像构建器）。
          inputs.nix-snapshotter.overlays.default
          # cachyosKernels：必须用 pinned 变体。它把内核派生固定在
          # nix-cachyos-kernel 自带的 nixpkgs 上，本仓库 nixpkgs 升版不会改变
          # 内核派生；default 变体用本仓库 nixpkgs，会让内核随 nixpkgs 漂移、
          # 每升一次 nixpkgs 就 cache miss 一次。
          inputs.nix-cachyos-kernel.overlays.pinned
          # 复用 snowfall 已构造好的 nixpkgs-unstable channel（其 allowUnfree 等
          # nixpkgs 配置已由下方 channels-config 自动应用），注入为 pkgs.unstable，
          # 模块内可直接 pkgs.unstable.<pkg>。
          (final: _prev: {
            unstable = inputs.self.pkgs.${final.stdenv.hostPlatform.system}.nixpkgs-unstable;
          })
          # curl-cffi 0.14.0 的 pytest 套件（uvicorn/websockets/高并发）在 nix 构建沙箱里
          # SIGABRT（exit 134），导致 yfinance 1.3.0 → tradingagents 整条链构建失败。
          # pytest-check-hook 挂在 preDistPhases，不受 doCheckByDefault=false 控制，
          # 因此必须用 dontUsePytestCheck 关掉（doCheck=false 双保险）。
          #
          # duckdb-engine 0.17.0 同理，但根因是墙钟断言：test_simple_string 带
          # @settings(deadline=1s)，并行构建时实测 1.28s → DeadlineExceeded，
          # 同一份源码在空载机器上又能过。这种时序测试不该决定派生构建成败，
          # 同样整套 pytest 检查关掉。
          #
          # langsmith 的测试会真的往 api.smith.langchain.com 发数据，沙箱里没网，
          # test_process_inputs_outputs 的断言取决于后台上传有没有跑完 —— 同一份
          # drv zen14 能过、nova13 挂。同属"测试不该决定构建结果"。
          (final: prev: {
            python312Packages = prev.python312Packages.overrideScope (self: super: {
              curl-cffi = super.curl-cffi.overrideAttrs (old: {
                doCheck = false;
                dontUsePytestCheck = true;
              });
              duckdb-engine = super.duckdb-engine.overrideAttrs (old: {
                doCheck = false;
                dontUsePytestCheck = true;
              });
              langsmith = super.langsmith.overrideAttrs (old: {
                doCheck = false;
                dontUsePytestCheck = true;
              });
            });
          })
        ];

        # channels-config 只用于设置 nixpkgs 的 config（如 allowUnfree），
        # 会被 flake-utils-plus 应用到 nixpkgs 与 nixpkgs-unstable 两个 channel。
        # 不要在此放 overlays：flake-utils-plus 的 channelsConfig 只接受 config 键，
        # overlays 会被静默忽略。
        channels-config = {
          # Allow unfree packages.
          allowUnfree = true;
          doCheckByDefault = false;
          # pnpm 9.15.9 (openspec) / pnpm 10.34.0 (dsh-multica-runtime) 在新 nixpkgs
          # 中被标记为 insecure。两者都只用于构建期。
          permittedInsecurePackages = [
            "pnpm-9.15.9"
            "pnpm-10.34.0"
          ];
          # androidenv 的 SDK/NDK/platform 包在求值阶段检查此项。放在这里而不是
          # 系统模块里：模块的 nixpkgs.config 对已实例化的 pkgs 不生效；靠环境
          # 变量 NIXPKGS_ACCEPT_ANDROID_SDK_LICENSE 则会在重建系统时丢失。
          android_sdk.accept_license = true;
        };

      };
    in
    let
      # Clan 密钥管理：只声明 zen14 的 vars（generator），不接管系统构建。
      # vars 加密文件存 vars/per-machine/zen14/，由 snowfall 侧 zen14 的 sops 消费。
      # 注意：不能 inherit clan 的 nixosConfigurations——会覆盖 snowfall 的同名 zen14。
      clanConfig = inputs.clan-core.lib.clan {
        inherit self;
        meta.name = "jojo-clan";
        meta.domain = "local";
        inventory.machines.zen14 = {
          deploy.targetHost = "jojo@zen14";
          tags = [ "nixos" ];
        };
        machines.zen14 = { ... }: {
          imports = [ ./clan/zen14.nix ];
        };
      };

      # 本地 dsh 插件层的单独求值入口：只给下面的 packages/checks 用，不参与
      # activation（home 侧仍由 modules/home/dsh 自己 import 一份，带 MCP 条目）。
      # mcpEntries 传空串 —— 单包测试与 MCP 无关，pkgs/ 也不该反向依赖 modules/。
      dshLocalForTests = import ./pkgs/dsh-local {
        lib = inputs.nixpkgs.lib;
        inherit inputs;
        system = "x86_64-linux";
        mcpEntries = "";
        # 单包测试不构建 preset；真实策略由 modules/home/dsh 从 routes.nix 传入。
        compactionPolicies = [ ];
      };

      # hermes 侧那个「DSH 搜索包成 MCP 工具」的包与它的端到端测试。模块里 import 的
      # 是同一个入口（modules/home/hermes），这里只把它暴露成 flake 输出便于单独构建。
      dshSearchMcp = import ./pkgs/dsh-search-mcp {
        lib = inputs.nixpkgs.lib;
        inherit inputs;
        system = "x86_64-linux";
      };
    in
    snowfall
    // {
      clan = clanConfig.config;
      clanInternals = clanConfig.config.clanInternals;

      # 本地 dsh 插件的单包测试入口：`nix build .#checks.x86_64-linux.dsh-pi-process`。
      # 只引用 pi-process 一个 bundle（惰性求值，其余包不构建）。
      packages.x86_64-linux = (snowfall.packages.x86_64-linux or { }) // {
        dsh-tool-pi-process = dshLocalForTests.toolPiProcess;
        dsh-tool-consult = dshLocalForTests.toolConsult;
        dsh-web-search-route = dshLocalForTests.webSearchRoute;
        dsh-search-mcp = dshSearchMcp.package;
      };
      checks.x86_64-linux = (snowfall.checks.x86_64-linux or { }) // {
        dsh-pi-process = dshLocalForTests.piProcessTest;
        dsh-consult = dshLocalForTests.consultTest;
        dsh-web-search-route = dshLocalForTests.webSearchRouteTest;
        dsh-search-mcp = dshSearchMcp.test;

        # mihomo-render 的剔除语义：--drop-suffix / --drop-name 都要从 proxies 与
        # 组成员里删；--drop-name 没命中时必须报错（节点改名后不许静默失效，
        # 否则「默认出口退回坏腿」会重演 2026-12-09 那次）。
        mihomo-render-drop =
          let
            p = import inputs.nixpkgs { system = "x86_64-linux"; };
          in
          p.runCommand "mihomo-render-drop-check" { nativeBuildInputs = [ p.jq p.yq-go ]; } ''
            set -euo pipefail
            d=$(mktemp -d)
            trap 'rm -rf "$d"' EXIT

            cat > "$d/base.yaml" <<'YAML'
            proxies:
              - { name: a }
              - { name: a-v6 }
            proxy-groups:
              - { name: G, type: url-test, include-all: true }
              - { name: S, type: select, proxies: [a, a-v6] }
            tun: {}
            dns: {}
            YAML

            printf 'rules: []\n' > "$d/extra.yaml"
            printf '{"nodes": []}\n' > "$d/nodes.json"
            printf '{"dnsDirect":[],"tunnelExclude":[],"realAddressGeosites":[],"fakeip6":null,"forcedProxy":null}\n' > "$d/tokens.json"
            printf '{}\n' > "$d/addresses.json"

            render() {
              ${self.packages.x86_64-linux.mihomo-render}/bin/mihomo-render \
                --base "$d/base.yaml" --extra "$d/extra.yaml" \
                --nodes-raw "$d/nodes.json" --nodes-jq ${./lib/proxy-nodes.jq} \
                --tokens "$d/tokens.json" --addresses "$d/addresses.json" "$@"
            }

            render --drop-name a --out "$d/out.yaml"
            test "$(yq -r '.proxies | map(.name) | join(",")' "$d/out.yaml")" = "a-v6"
            test "$(yq -r '."proxy-groups"[] | select(.name == "S") | .proxies | join(",")' "$d/out.yaml")" = "a-v6"

            if render --drop-name nope --out "$d/bad.yaml" 2>"$d/err"; then
              echo '--drop-name 未命中时必须失败' >&2
              exit 1
            fi
            grep -q '没命中' "$d/err"

            render --drop-suffix '-v6' --out "$d/out2.yaml"
            test "$(yq -r '.proxies | map(.name) | join(",")' "$d/out2.yaml")" = "a"
            test "$(yq -r '."proxy-groups"[] | select(.name == "S") | .proxies | join(",")' "$d/out2.yaml")" = "a"

            touch "$out"
          '';

        # --url-test-eager 的语义：只改 type: url-test 的组（lazy: false,
        # max-failed-times: 2），select / fallback 不动；不带参数时一个字段都不加。
        mihomo-render-url-test-eager =
          let
            p = import inputs.nixpkgs { system = "x86_64-linux"; };
          in
          p.runCommand "mihomo-render-url-test-eager-check" { nativeBuildInputs = [ p.jq p.yq-go ]; } ''
            set -euo pipefail
            d=$(mktemp -d)
            trap 'rm -rf "$d"' EXIT

            cat > "$d/base.yaml" <<'YAML'
            proxies:
              - { name: a }
            proxy-groups:
              - { name: G, type: url-test, include-all: true }
              - { name: S, type: select, proxies: [a] }
              - { name: F, type: fallback, proxies: [a] }
            tun: {}
            dns: {}
            YAML

            printf 'rules: []\n' > "$d/extra.yaml"
            printf '{"nodes": []}\n' > "$d/nodes.json"
            printf '{"dnsDirect":[],"tunnelExclude":[],"realAddressGeosites":[],"fakeip6":null,"forcedProxy":null}\n' > "$d/tokens.json"
            printf '{}\n' > "$d/addresses.json"

            render() {
              ${self.packages.x86_64-linux.mihomo-render}/bin/mihomo-render \
                --base "$d/base.yaml" --extra "$d/extra.yaml" \
                --nodes-raw "$d/nodes.json" --nodes-jq ${./lib/proxy-nodes.jq} \
                --tokens "$d/tokens.json" --addresses "$d/addresses.json" "$@"
            }

            render --url-test-eager --out "$d/eager.yaml"
            test "$(yq -r '."proxy-groups"[] | select(.name == "G") | .lazy' "$d/eager.yaml")" = "false"
            test "$(yq -r '."proxy-groups"[] | select(.name == "G") | ."max-failed-times"' "$d/eager.yaml")" = "2"
            test "$(yq -r '."proxy-groups"[] | select(.name == "S") | has("lazy")' "$d/eager.yaml")" = "false"
            test "$(yq -r '."proxy-groups"[] | select(.name == "S") | has("max-failed-times")' "$d/eager.yaml")" = "false"
            test "$(yq -r '."proxy-groups"[] | select(.name == "F") | has("lazy")' "$d/eager.yaml")" = "false"

            render --out "$d/plain.yaml"
            test "$(yq -r '."proxy-groups"[] | select(.name == "G") | has("lazy")' "$d/plain.yaml")" = "false"

            touch "$out"
          '';
      };

      # 官方形态通用入口：nix run .#clan -- secrets|vars|...
      # （与另一私有仓库锁同一 clan-core rev，CLI 二进制一致）
      apps.x86_64-linux = (snowfall.apps.x86_64-linux or { }) // {
        clan = {
          type = "app";
          program = "${inputs.clan-core.packages.x86_64-linux.clan-cli}/bin/clan";
        };

        # 导出一份完整 Clash 配置。输入全部取自 zen14 的求值结果：渲染用的小文件
        # （extraConfig/tokens）来自 miho 模块暴露的 readOnly 路径，密文取自
        # mysecrets。包本身拿不到模块 config，所以在这里组装。
        clash-export = {
          type = "app";
          program = "${
            (import inputs.nixpkgs {
              system = "x86_64-linux";
            }).callPackage ./pkgs/clash-export {
              mihomoRender = self.packages.x86_64-linux.mihomo-render;
              # agenix 不是 nixpkgs 顶层包，来自 flake input
              agenix = inputs.agenix.packages.x86_64-linux.default;
              extraConfigFile =
                self.nixosConfigurations.zen14.config.internal.miho.rendered.extraConfigFile;
              tokensFile = self.nixosConfigurations.zen14.config.internal.miho.rendered.tokensFile;
              nodesJq = ./lib/proxy-nodes.jq;
              nodesMergeJq = ./lib/proxy-nodes-merge.jq;
              agenixRules = "${inputs.mysecrets}/secrets.nix";
              secretsRoot = "${inputs.mysecrets}";
              mihoConfRel = "miho-conf/zen14-test.age";
              nodesMetaRel = "proxy-nodes.meta.json";
              nodesCredsRel = "proxy-nodes.creds.json.age";
              relayPasswordRel = "relay/hysteria-password.age";
              addressesRel = "net-policy-addresses.json.age";
              mobileExtraRel = "miho-conf/mobile-extra.yaml.age";
            }
          }/bin/clash-export";
        };
      };

      devShells.x86_64-linux.trading =
        let
          pkgs = import inputs.nixpkgs {
            system = "x86_64-linux";
            config.allowUnfree = true;
          };
        in
        pkgs.mkShell {
          packages = [
            (pkgs.python312.withPackages (ps: [
              snowfall.packages.x86_64-linux.tradingagents
            ]))
          ];
          shellHook = ''
            if [ -f .env ]; then
              echo "[trading] loading .env from $(pwd)"
              set -a && source .env && set +a
            elif [ -f "$HOME/.config/tradingagents/.env" ]; then
              echo "[trading] loading sops template"
              set -a && source "$HOME/.config/tradingagents/.env" && set +a
            else
              echo "[trading] no .env or template found, skipping"
            fi
          '';
        };
    };

}
