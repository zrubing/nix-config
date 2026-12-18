{
  config,
  inputs,
  lib,
  pkgs,
  system,
  namespace,
  ...
}:
let
  piBin = "${inputs.llm-agents.packages.${system}.pi}/bin/pi";
  mysecrets = inputs.mysecrets;
  proxysqlEnabled = false;

  # 本机在集群 ET 网络（sg-prod）里的地址 = kubelet 的 --node-ip。
  # 两个消费者必须同值：kubelet 注册用的节点地址、pod 出网捕获的 DNAT 目标
  # （见 <namespace>.sib.podEgress）。只在这里写一次。
  nodeIp = "10.144.150.3";

  # 临时开关：true = jojo 免密码 sudo（规则与 nova13 一致），false = 回到 GUI askpass。
  #
  # 保持 true 的前提：agent 必须从 agent-shell 启动。bwrap 默认设 no_new_privs，
  # sudo 在 namespace 内直接失效（实测报 "The no new privileges flag is set"），
  # 所以「外面有免密 sudo、里面没有」成立。
  # 反过来要清楚：任何在普通 shell 里启动的 agent 都能 sudo 到 root，那时文件
  # 权限、setgid wrapper 全部失效 —— 这是这套方案唯一的缺口。
  passwordlessSudo = true;
in
{
  snowfallorg.users.jojo = {
    home.config = {
      home.sessionVariables.KUBECONFIG = "/home/jojo/.kube/config-k0s.yml";
          internal.modules.multica.enable = true;
      # 工作区 MCP 库不再下发：multica 桥忽略 mcp_servers（见
      # docs/multica-dsh-bridge.md），catalog 由 dsh profile 直接提供。
      # 原先那条指向 127.0.0.1:9110 的 mcp-auth-proxy 条目已随代理一起退役。
      # dsh web 随 jojo 共享 home 已启用（127.0.0.1:3080）；本机经 Caddy 反代访问
      # http://dsh-zen14.local。dsh 禁止 --host 0.0.0.0（会暴露 RCE），保持回环绑定。
      internal.modules.dsh.web.trustedHosts = [ "dsh-zen14.local" ];
    };
  };
  snowfallorg.users.hiar = {
    home.config = lib.mkMerge [
      config.${namespace}.home.extraOptions
      {
        ${namespace}.programs.wechat.enable = true;
      }
    ];
  };

  time.timeZone = "Asia/Shanghai";

  # 激活 nix 签名：nix copy --to <cache> 时用 zen14-1 私钥签名产物，
  # 供目标机经 substituter 拉取时验证（trusted-public-keys 已配）。
  nix.settings.secret-key-files = [ "/etc/nix/signing-key.sec" ];

  imports = [
    ./hardware.nix
    # nix-snapshotter 的 NixOS 模块（containerd 集成 + 服务定义）。
    # 只在本机试验：它让容器镜像的"层"变成一组 /nix/store 路径，由 containerd
    # 直接从 store 挂出来。podman 不支持自定义 snapshotter，所以与现有
    # browseros-container / multica 那套 podman 无关，互不影响。
    inputs.nix-snapshotter.nixosModules.default
  ];

  system.stateVersion = "25.11";

  users.mutableUsers = true;
  users.users = {

    jojo = {
      uid = 1000;
      isNormalUser = true;
      group = "users";
      extraGroups = [
        "wheel"
        "networkmanager"
        "docker"
        "podman"
      ];
      initialPassword = "test";

      # NOTICE THIS PART
      subUidRanges = [

        {
          startUid = 100000;
          count = 200000;
        }
        {
          startUid = 300000;
          count = 400000;
        }
      ];
      subGidRanges = [

        {
          startGid = 100000;
          count = 200000;
        }
        {
          startGid = 300000;
          count = 400000;
        }
      ];

    };

    hiar = {
      isNormalUser = true;
      group = "users";
      extraGroups = [
        "wheel"
        "networkmanager"
        "docker"
        "podman"
      ];
      initialPassword = "test";
    };

    agent = {
      isSystemUser = true;
      group = "agent";
      home = "/var/lib/agent";
      createHome = true;
      shell = "/run/current-system/sw/bin/nologin";
    };
  };

  users.groups.agent = { };

  modules.secrets.desktop.enable = true;

  sops.secrets = lib.mkMerge [
    (lib.mkIf proxysqlEnabled {
      "proxysql/admin_username".sopsFile = "${mysecrets}/secrets/env.yaml";
      "proxysql/admin_password".sopsFile = "${mysecrets}/secrets/env.yaml";
      "proxysql/monitor_username".sopsFile = "${mysecrets}/secrets/env.yaml";
      "proxysql/monitor_password".sopsFile = "${mysecrets}/secrets/env.yaml";
      "proxysql/frontend_username".sopsFile = "${mysecrets}/secrets/env.yaml";
      "proxysql/frontend_password".sopsFile = "${mysecrets}/secrets/env.yaml";
      "proxysql/backend_username".sopsFile = "${mysecrets}/secrets/env.yaml";
      "proxysql/backend_password".sopsFile = "${mysecrets}/secrets/env.yaml";
      "proxysql/backend_address".sopsFile = "${mysecrets}/secrets/env.yaml";
    })
    # aliyun work AK/SK（clan vars 管理，加密文件由 clan vars set 生成）
    {
      "vars/aliyun-work/access-key-id" = {
        sopsFile = ../../../vars/per-machine/zen14/aliyun-work/access-key-id/secret;
        format = "binary";
      };
      "vars/aliyun-work/access-key-secret" = {
        sopsFile = ../../../vars/per-machine/zen14/aliyun-work/access-key-secret/secret;
        format = "binary";
      };
    }
    # aliyun self（个人账号）AK/SK，与 work 完全独立：两个账号、两套权限
    {
      "vars/aliyun-self/access-key-id" = {
        sopsFile = ../../../vars/per-machine/zen14/aliyun-self/access-key-id/secret;
        format = "binary";
      };
      "vars/aliyun-self/access-key-secret" = {
        sopsFile = ../../../vars/per-machine/zen14/aliyun-self/access-key-secret/secret;
        format = "binary";
      };
    }
  ];

  sops.templates = lib.mkIf proxysqlEnabled {
    "proxysql.cnf" = {
      owner = "proxysql";
      group = "proxysql";
      mode = "0400";
      content = ''
        datadir="/var/lib/proxysql"
        errorlog="/var/lib/proxysql/proxysql.log"

        admin_variables={
          admin_credentials="${config.sops.placeholder."proxysql/admin_username"}:${
            config.sops.placeholder."proxysql/admin_password"
          }"
          mysql_ifaces="127.0.0.1:6032"
        }

        mysql_variables={
          interfaces="127.0.0.1:6033"
          monitor_username="${config.sops.placeholder."proxysql/monitor_username"}"
          monitor_password="${config.sops.placeholder."proxysql/monitor_password"}"
        }

        mysql_servers=(
          { address="${config.sops.placeholder."proxysql/backend_address"}" port=3306 hostgroup=10 }
        )

        # 前后端账号分离：客户端与后端 MySQL 可使用不同凭据。
        mysql_users=(
          {
            username="${config.sops.placeholder."proxysql/frontend_username"}"
            password="${config.sops.placeholder."proxysql/frontend_password"}"
            default_hostgroup=10
            active=true
            frontend=true
            backend=false
          },
          {
            username="${config.sops.placeholder."proxysql/backend_username"}"
            password="${config.sops.placeholder."proxysql/backend_password"}"
            default_hostgroup=10
            active=true
            frontend=false
            backend=true
          }
        )
      '';
    };
  };

  # --- aliyun AK/SK 渲染与 CLI 配置 ---

  # 把 clan vars 里的 AK/SK 渲染成 aliyun CLI 的两套文件：
  #   ~/.aliyun/credentials  → [work] 与 [self] 两个 profile（SDK/其他工具读）
  #   ~/.aliyun/config.json  → work / self 两个条目（aliyun CLI 只认这个）
  # 两个账号完全独立，默认 profile 仍是 work。
  # 必须等 sops-nix 解密完成（sops-nix.service）后再渲染。
  systemd.services.aliyun-credentials = {
    description = "Render aliyun CLI work+self credentials from sops secrets";
    wantedBy = [ "multi-user.target" ];
    after = [ "sops-nix.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      install -d -o jojo -g users -m 700 /home/jojo/.aliyun

      WORK_ID=$(cat ${config.sops.secrets."vars/aliyun-work/access-key-id".path})
      WORK_SECRET=$(cat ${config.sops.secrets."vars/aliyun-work/access-key-secret".path})
      SELF_ID=$(cat ${config.sops.secrets."vars/aliyun-self/access-key-id".path})
      SELF_SECRET=$(cat ${config.sops.secrets."vars/aliyun-self/access-key-secret".path})

      {
        echo "[work]"
        echo "access_key_id = $WORK_ID"
        echo "access_key_secret = $WORK_SECRET"
        echo "[self]"
        echo "access_key_id = $SELF_ID"
        echo "access_key_secret = $SELF_SECRET"
      } > /home/jojo/.aliyun/credentials
      chown jojo:users /home/jojo/.aliyun/credentials
      chmod 600 /home/jojo/.aliyun/credentials

      # aliyun CLI config.json：凭据直接写入（CLI 只认 config.json 里的字段），
      # credentials 文件供 SDK/其他工具使用。region_id 仅为占位（OSS/RAM 用不到）。
      cat > /home/jojo/.aliyun/config.json <<JSON
      {
        "current": "work",
        "profiles": [
          {
            "name": "default",
            "mode": "AK",
            "output_format": "json",
            "language": "en"
          },
          {
            "name": "work",
            "mode": "AK",
            "access_key_id": "$WORK_ID",
            "access_key_secret": "$WORK_SECRET",
            "region_id": "cn-hangzhou",
            "output_format": "json",
            "language": "en",
            "site": "china"
          },
          {
            "name": "self",
            "mode": "AK",
            "access_key_id": "$SELF_ID",
            "access_key_secret": "$SELF_SECRET",
            "region_id": "cn-hangzhou",
            "output_format": "json",
            "language": "en",
            "site": "china"
          }
        ],
        "meta_path": ""
      }
      JSON
      chown jojo:users /home/jojo/.aliyun/config.json
      chmod 600 /home/jojo/.aliyun/config.json
    '';
  };

  # thunar file manager related options
  programs.thunar = {
    enable = true;
    plugins = with pkgs; [
      thunar-archive-plugin
      thunar-volman
    ];
  };
  services.gvfs.enable = true; # Mount, trash, and other functionalities
  services.tumbler.enable = true; # Thumbnail support for images

  # Steam 声明式安装（此前只在 nix shell 里临时跑）。enable 会连带开启 32 位
  # 图形栈 + steam-hardware udev 规则，并把系统字体（含 Noto CJK）注入 Steam
  # 的 FHS 环境；protontricks 用于给 Proton 前缀装依赖。
  programs.steam = {
    enable = true;
    protontricks.enable = true;
  };

  # 上游 programs.niri 默认用 Nautilus 做 xdg-desktop-portal-gnome 的文件选择器。
  # 关掉后 portal 文件选择器回退到 GTK，同时不再把 Nautilus 拉进 dbus.packages。
  # 注意：portal 进程常驻、缓存了启动时的路由，改这个开关后必须重启才生效：
  #   systemctl --user restart xdg-desktop-portal.service xdg-desktop-portal-gnome.service xdg-desktop-portal-gtk.service
  # 否则旧 portal 仍会去找 Nautilus，报 "Delegated FileChooser call failed"。
  programs.niri.useNautilus = false;



  ${namespace} = {
    user.name = "jojo";

    # CachyOS 7.3.0（server 变体）+ BBR。派生定义在 modules/nixos/kernel，与
    # nova13 共用同一份 override —— 两边必须逐字相同才能命中同一个内核派生，
    # 所以不再各写一遍（过去 zen14 内联、nova13 没有，是漂移的源头）。
    kernel.cachyos.enable = true;

    # Android/Flutter 构建链：SDK + NDK + JDK17 + Gradle + gomobile + apktool。
    # 用途见 modules/nixos/android-dev：从源码重编手机端客户端（改包名）。
    android-dev = {
      enable = true;
      # 官方 Android Emulator（KVM，AMD-V 已开）+ android-36 google_apis x86_64
      # 系统镜像。只装模拟器与 AVD 命令行工具，不装 Android Studio。
      emulator.enable = true;
    };

    # BrowserOS Neo 在两台机器上都是 headless：zen14 跑 nix-snapshotter 容器
    # （modules/nixos/browseros-neo-container），nova13 跑 podman 容器
    # （modules/nixos/browseros-container）。两台都只服务本机 agent，
    # zen14 不对外提供 preview 代理。
    #
    # 容器需要的 containerd + nix-snapshotter 在下方 nix-snapshotter 那段开。
    browseros-neo-container = {
      enable = true;
      user = "jojo";
      dataDir = "/var/lib/browseros-neo";
    };

    # 登录/验证码人工接管地址查询（当前仅本机 loopback noVNC）。
    # 具体 URL 由上面的 BrowserOS 配置推导，共享提示词只引用命令名。
    browseros-handoff.enable = true;

    proxysql = {
      enable = proxysqlEnabled;
      configFile = lib.mkIf proxysqlEnabled config.sops.templates."proxysql.cnf".path;
    };
    # 通用 TCP 转发模块（替代旧的 mysql-proxy）：direct 用 socat，
    # ssh-tunnel 用 ssh -L，上游真实地址全部走 sops，hosts 自动生成。
    tcp-forward = {
      enable = true;
      forwards = {
        test-mysql = {
          listenIp = "127.0.0.2";
          listenPort = 3306;
          upstreamHostSecret = "mysql_proxy/test/target_host";
          upstreamPort = 3306;
          hostnames = [ "test.mysql.local" ];
        };
        prod-mysql = {
          listenIp = "127.0.0.3";
          listenPort = 3306;
          upstreamHostSecret = "mysql_proxy/prod/target_host";
          upstreamPort = 3306;
          hostnames = [ "prod.mysql.local" ];
        };

      };
    };
    # 转发断开会连带系统服务反复重启；需要时手动跑 kubectl port-forward。
    k8s-port-forward.enable = false;
    # kubefwd 先关：两个转发目标都要跨集群上下文维护，收益不抵成本。
    # 重新启用时在下面写 forwards；主机名/上下文名不要带地名。
    kubefwd.enable = false;
    networking.wifi.enable = true;
    tailscale.headscaleAuthkeyFile = "headscale-authkey-zen14.age";
    #builder.enable = true;
    desktop = {
      #kde.enable = true;
      niri.enable = true;
    };

    # 代理客户端三选一：miho (mihomo) / sib (sing-box) / dae (eBPF)。
    # 三者都要接管全机流量（miho/sib 抢 TUN、127.0.0.1:53 和 nftables；
    # dae 抢 tc eBPF 和出网 :53），同时开会被断言拦下。
    # 切 mihomo：miho.enable = true;  sib.enable = false; dae.enable = false;
    # 切 dae   ：miho.enable = false; sib.enable = false; dae.enable = true;
    #           —— 当前不可用：cilium 的 tcx 独占 clsact，dae 的 filter 不执行。
    #              先按 docs/dae-cilium-tcx.md 处理 cilium（bpf.enableTCX=false）
    #              再切，同时在 sops 的 dsh.env 里删掉 HTTP_PROXY/HTTPS_PROXY。
    miho = {
      enable = true;
      # 2026-12-17 试运行 concord（Rust 内核，同一份渲染配置）；
      # 有问题把 core 改回 "mihomo" 或删掉本行再 rebuild。
      core = "concord";
      # build 节点共用配置（zen14 与 nova13 同源，避免两份漂移）。
      extraConfig = import ../../../modules/nixos/miho/build-node-extra-config.nix;
    };
    sib = {
      enable = false;
      # 分组参数是策略不是秘密，放这里才能 review/diff（组定义本身仍在密文里）。
      # 实测（2026-10-28）：节点延迟抖动 190–1358ms，密文里的 tolerance 10ms
      # 低于噪声，urltest 每轮都可能切换，而 interrupt_exist_connections=true
      # 让每次切换都掐断正在传输的连接。
      # sib 关掉时这段不参与求值，保留只为回切时不多一步。
      groupTuning = {
        # 自动选择 已改成 selector（由 proxyQuality 驱动），不再调参：
        # tolerance/interval 只属于 urltest，写进 selector 会被守卫丢弃。
        "美国" = {
          tolerance = 50;
          interval = "5m";
          interruptExistConnections = false;
        };
        "DNS" = {
          interval = "5m";
        };
      };
    };

    # pod 出网捕获：与客户端无关，见 modules/nixos/pod-egress（nft 规则、DNAT
    # 目标、固定端口都在那里；sib / miho 只负责在同一端口开重定向入站）——
    # 不读 proxy 变量的进程（Dockerfile 的 RUN）因此也能出网。
    # ⚠️ 前提是该节点的 cilium 已关 bpf host routing（CiliumNodeConfig
    #    enable-host-legacy-routing=true，声明在本仓 kubenix/build-node-egress.nix），
    #    否则 pod 的包到不了 netfilter，规则计数器永远 0。
    podEgress = {
      enable = true;
      dnatTarget = nodeIp;
      # nodeIp 是 sg-prod 网络的 EasyTier 地址（tun0），两个 ET 实例都在
      # `before=k0sworker.service` 集合里并发启动，必须显式排在本单元之前；
      # 否则冷启动时地址还没落盘 → 本单元校验失败 → pod 出向 TCP 全灭。
      afterUnits = [
        "easytier-zen14-sg-prod.service"
        "easytier-zen14-ali.service"
      ];
    };

    # 按实测冷启动可用性驱动指定 selector 组：url-test 测的是热会话 RTT，
    # 而真实代价是冷启动（实测 5.6s，拥塞时 20s 起不来）。
    # 组名不在仓库里：从 /var/lib/proxy-quality/group 读（见模块选项说明）。
    #
    # 2026-11-04 恢复启用：探针已支持 mihomo（临时实例 + selector 切换，见
    # packages/proxy-quality），不再受 sib-only 断言限制。
    #
    # 探测 URL 从 204 换成 128KB 文件：这条线的分水岭是吞吐不是 RTT ——
    # 实测已退役的日本节点（v6 腿）204 延迟更低（190ms vs 290ms），吞吐却只有
    # 港-hy2-v6 的 1/6（51KB/s vs 180–330KB/s），而 url-test 只按前者选。
    # 代价：128KB × 15 节点 × 2 采样 ≈ 3.8MB/轮，30min 一轮 ≈ 2.5MB/h；
    # 存活检查仍走 204，每分钟一次，可忽略。
    proxyQuality = {
      enable = true;
      interval = "30min";
      probeUrl = "https://speed.cloudflare.com/__down?bytes=131072";
      probeBytes = 131072;
      samples = 2;
      timeout = 10;
      dryRun = false;
      # 全量评分 30min 一轮太慢，节点死了要等一轮才被发现；快速检查只测当前
      # 节点，连续 2 次失败就切到历史最优，感知延迟压到 2 分钟内。
      quickCheck = {
        enable = true;
        interval = "60s";
        fails = 2;
      };
    };
    dae.enable = false;

    # fakeip v6 闸门（2026-10-27 实验性打开，先在 zen14 上验证）。
    # 段刻意不用 sing-box 默认的 fc00::/18：那是 ULA，会被 net-policy 里
    # `ip_is_private → 直连` 那条规则当成内网地址。2001:db8::/32 是文档保留段，
    # 真实网络不会出现，IsPrivate() 也返回 false。
    # 关闭：删掉这行（或设成 null）后 rebuild。
    netPolicy.fakeipInet6Range = "2001:db8:1::/48";
    # 旁路 socks 端口（7899）：固定走代理组，完全不看 rules。
    # 存在理由：rules 把代理服务器自身的地址判成直连，于是经 7890 访问节点
    # 地址永远是直连；节点某地址族被封时就没了可用路径（2026-10-27 实测
    # 某节点 v4 的 22 端口直连超时，经旁路端口可正常登录）。
    # 只绑 127.0.0.1，不开成对外代理。出站默认「自动选择」，关闭：设成 null。
    netPolicy.forcedProxySocksPort = 7899;
    # 服务端的 TUIC 都是 Itsusinn fork（v2 协议），mihomo 自带的 tuic 客户端
    # （v5）在认证阶段被拒（Invalid authentication）。这里跑同源客户端，
    # sib 只把每个实例当成一个本地 socks5 节点。
    #   上游 A → 12190，对应 sib 的一个 tuic 节点
    #   上游 B → 12191，对应 sib 的另一个 tuic 节点
    #   上游 A/B 的 v6 腿 → 12192 / 12193，同一台服务端、只换地址族。
    #   v6 腿用 ipSecret 把 server 固定到 v6 地址：server 仍写主机名（SNI
    #   从它推导），地址族在密文里，公开仓库看不到 v6 字面量。
    # 实例不再手写：由节点 meta（nix-secrets/proxy-nodes.meta.json）里
    # kind=socks 且带 relay 的条目派生，端口取条目的 port，服务端密文取 relay。
    # 新增/退役节点只改清单，两台主机都不会漏（原先 zen14/nova13 各抄一份）。
    tuic-client.enable = true;
    xray-client = {
      enable = true;
      configSecretFile = "xray-client-conf.json.age";
      # 固定 uid/gid，供 nftables 在构建期用数字 skuid 匹配，避免构建沙箱无法解析用户名。
      userId = 983;
      # 同一条 CDN 入口的 v6 冗余腿（127.0.0.1:1088），供 mihomo 的
      # 美-1-vless-xhttp-v6 节点使用。
      v6Fallback.enable = true;
    };
    trojan-go.enable = true;
    ollama.enable = false;
    desktop-programs.enable = false;

    restic = {
      enable = true;
      passwordStore.enable = true;
      orgRoam.enable = true;
    };
    askpass.enable = true; # sudo 时弹出 GUI 密码输入

    home.extraOptions = {
      # Niri 默认接管电源键并只执行 suspend；交还给 logind，统一走下方的
      # suspend-then-hibernate 策略。该设置需覆盖本机所有 Niri 用户会话。
      programs.niri.settings.input.power-key-handling.enable = false;

      ${namespace} = {
        # devpackages.web.enable = lib.mkForce false;
        # devpackages.infra.enable = lib.mkForce false;
        # devpackages.languageServers.enable = lib.mkForce false;
        modules.packages.tools.ai.llmAgents.enable = true;

        # neo 不再以宿主 GUI 进程常驻：它改成 headless 容器，由下方的
        # internal.browseros-neo-container 块负责。两者互斥——都要
        # 127.0.0.1:9010，且 GUI 版会在桌面上弹一个 Chromium 窗口。
        # 模块本身保留：没有容器运行时的主机可以一键切回这条路。
        browseros-neo.enable = false;
      };
    };

  };

  # 电池管理：未接电源（电池放电中）且电量降到 percentageAction 时，
  # upower 自动执行 criticalPowerAction。三个百分比必须严格降序，否则
  # upower 会回退到默认值。
  # 选 Hibernate（挂起到磁盘、完全断电）：依赖 hardware/zen14.nix 里的
  # swap(36G) + resumeDevice + resume_offset 配置。断电后不耗电，
  # 唤醒后恢复所有状态。
  services.upower = {
    enable = true;
    percentageLow = 15;
    percentageCritical = 12;
    percentageAction = 10;
    criticalPowerAction = "Hibernate";
  };

  # 日常操作（电源键/合盖）先走 suspend (s2idle) 秒级恢复。
  # 仅未接电源时，挂起 30 分钟后自动切 hibernate 写盘，避免长时间耗电。
  # 低电量兜底仍走纯 Hibernate（见下方 upower）。
  services.logind.settings.Login = {
    HandlePowerKey = "suspend-then-hibernate";
    HandleLidSwitch = "suspend-then-hibernate";
  };
  systemd.sleep.settings.Sleep = {
    HibernateDelaySec = "2min";
    HibernateOnACPower = false;
  };

  networking.networkmanager.enable = true;
  networking.hosts = {
    "127.0.0.1" = [ "redis.test.local" "dsh-zen14.local" ];
    "10.144.200.3" = [
      "multica.local"
      "multica-api.local"
      "dsh.local"
    ];
  };

  environment.systemPackages = [
    # `k0s` 只被 k0sworker.service 按 store 路径引用，不进系统 profile，
    # `sudo k0s ...` 会报 command not found。放进 profile 才能直接用。
    config.services.k0s.package
    pkgs.grafana-loki
    pkgs.aliyun-cli
    # containerd 的 CLI：nix-snapshotter 镜像只能用 nerdctl 跑（podman 不认识
    # 自定义 snapshotter）。见上方 nix-snapshotter 试验块的注释。
    pkgs.nerdctl
    # Thunar 解压后端：file-roller 自带 thunar-archive-plugin 可识别的 .tap 包装
    pkgs.file-roller

    (pkgs.writeShellScriptBin "pi-as-agent" ''
      # 保存当前用户的 GUI 相关环境变量
      _display="$DISPLAY"
      _wayland="$WAYLAND_DISPLAY"
      _xauthority="$XAUTHORITY"

      # 允许 agent 用户访问当前显示
      ${pkgs.xhost}/bin/xhost +SI:localuser:agent 2>/dev/null || true

      # 以 agent 用户身份运行，并传递 GUI 环境变量和 SUDO_ASKPASS
      exec sudo -u agent \
        DISPLAY="$_display" \
        WAYLAND_DISPLAY="$_wayland" \
        XAUTHORITY="$_xauthority" \
        SUDO_ASKPASS="/run/current-system/sw/bin/sudo-askpass" \
        ${piBin} "$@"
    '')
  ];

  # 本地通过 SSH 隧道推送到集群内 registry（HTTP registry；zot 已退役 2026-08-14）
  virtualisation.containers.registries.insecure = [
    "localhost:5000"
    "10.144.200.2:30002"
  ];


  # 让 zen14 作为集群的 k0s worker（build/proxy 角色）
  system.activationScripts.k0sWritableEtc = {
    deps = [ "specialfs" ];
    text = ''
      if [ -L /etc/k0s ]; then
        rm -f /etc/k0s
      elif [ -e /etc/k0s ] && [ ! -d /etc/k0s ]; then
        rm -f /etc/k0s
      fi
      mkdir -p /etc/k0s
      chmod 0755 /etc/k0s
    '';
  };
  system.activationScripts.etc.deps = lib.mkForce [
    "users"
    "groups"
    "specialfs"
    "k0sWritableEtc"
  ];
  environment.etc."k0s/k0s.yaml".enable = lib.mkForce false;

  # pod 用的 resolv.conf：**不含 search 域**（由 --kubelet-extra-args 的 --resolv-conf 指向）。
  #
  # 为什么不能复用 systemd-resolved 的 uplink 文件：
  #   本机 EasyTier magic DNS 把 `et.net` 注册成 **search domain**
  #   （`resolvectl domain tun0 et.net`，不带 `~`，且网络事件后会重写回来）。
  #   kubelet 默认读 /run/systemd/resolve/resolv.conf，会把该 search 复制进
  #   本机所有 pod；而 et.net 是公网域且有通配符 A 记录（任意 *.et.net →
  #   13.248.169.48 / 76.223.54.146），pod 里任何走搜索列表的短名字都会先命中
  #   通配符 → 连到公网 → 超时/EOF（2026-12-08 registry push 卡死即此）。
  #
  # 给 pod 单独一份干净文件后，宿主机 DNS（含 EasyTier 的 magic DNS）怎么配都
  # 与集群无关。nameserver 必须是上游递归解析器：CoreDNS 是 dnsPolicy: Default，
  # 直接读这份文件；**不能**写 127.0.0.1，否则 CoreDNS 以自己为上游。
  environment.etc."kubelet-resolv.conf".text = ''
    nameserver 223.5.5.5
    nameserver 223.6.6.6
  '';

  environment.etc."k0s/containerd.d/mirrors.toml".text = ''
    # zot.zot mirror 已删（2026-08-14 zot 退役）

    # CI infra 镜像（kubectl-shell-runner / git-cache-clone-runner）走本机 upstream。
    # 节点无法解析 cluster.local（mihomo DNS 链路过 cilium BPF 黑洞，见 modules/nixos/miho/build-node-extra-config.nix），
    # 故直接 mirror 到本机 NodePort（upstream DaemonSet 与 build 节点同机，
    # internalTrafficPolicy=Local ⇒ 只有本节点跑着 upstream pod 时该 NodePort 才应答）。
    #
    # ⚠️ 2026-10-11 zen14 迁入新集群 acme-prod，此处从 旧集群(30003) 改为 新集群(30002)。
    #    改错的表现：pull 被转到本机一个**不存在的** NodePort → 连接被拒 →
    #    clone/deploy step ImagePullBackOff，而镜像名看起来完全正常。
    #
    # ⚠️ 本文件**刻意不含 `registry.local:5000` 的映射**：zen14 只负责 build+push，
    #    不拉业务镜像（业务镜像由 test 节点从 bj/sg 桶拉、prod 节点从 SG COS 拉）。
    #    故无需（也不应）给 zen14 配业务镜像的拉取入口。
    #
    # ⚠️ 插件路径必须是 containerd **v2** 形式 `io.containerd.cri.v1.images`：
    #    k0s 1.36 的 containerd 升到 2.x，启动前的 pre-flight check 会**拒绝**旧写法
    #      Rejected: configuration contains a [plugins."io.containerd.grpc.v1.cri"]
    #      section which is the containerd v1 CRI plugin format
    #    并直接拒绝启动（Error: pre-flight checks failed）。
    #    这与 zen14 本次升级 1.35→1.36 直接相关；对照实现见
    #    system-manager-acme-net/systems/x86_64-linux/acme-net/k0s.nix。
    [plugins."io.containerd.cri.v1.images".registry.mirrors."registry-sg-upstream.registry.svc.cluster.local:5000"]
      endpoint = ["http://127.0.0.1:30002"]

    [plugins."io.containerd.cri.v1.images".registry.configs."registry-sg-upstream.registry.svc.cluster.local:5000".tls]
      insecure_skip_verify = true
  '';

  # ── nix-snapshotter 试验：容器层 = /nix/store 路径 ──────────────────────
  # 目的：browseros-neo 的镜像不复制任何字节（实测镜像 33792 B，只有清单），
  # containerd 用 nix-snapshotter 把 closure 里的 store path 直接挂成层。
  #
  # 与 k0s 的关系：k0sworker 用自己的 containerd（/run/k0s/containerd.sock、
  # /var/lib/k0s），系统 containerd 用 /run/containerd/containerd.sock、
  # /var/lib/containerd，两者路径不重叠，已核对。
  #
  # 回滚：把下方 browseros-neo-container 换成 home 侧的
  # browseros-neo.enable = true（GUI 进程），再删这个块 + imports 里那行
  # nix-snapshotter。
  virtualisation.containerd = {
    enable = true;
    nixSnapshotterIntegration = true;
  };
  services.nix-snapshotter.enable = true;
  # nerdctl 加到下面的 environment.systemPackages（见 `pkgs.nerdctl` 那行）。
  # 消费方是上方 internal 块里的 browseros-neo-container。

  # `k0s` 只被 k0sworker.service 以 store 路径引用，不进系统 profile，
  # 所以 `sudo k0s status` 会报 command not found。补进 PATH，省掉手抄 store 路径。
  services.k0s = {
    enable = true;
    # ⚠️ 显式 pin 到 1.36，**不用** `inputs.k0s-nix.packages.${system}.k0s`：
    #    那个默认值当时是 k0s_1_35，而集群主体（老集群 net/world/test、
    #    新集群 acme-prod-net/world）全是 **1.36.3+k0s**。
    #    zen14 迁入新集群后应与它一致 —— k0s 要求 worker 版本与 controller
    #    相差不超过 1 个 minor，且此处是迁移，对齐版本消除一个变量。
    #    用显式属性名也给 nova13（仍在老集群、刻意不升）留出独立选择。
    package = inputs.k0s-nix.packages.${system}.k0s_1_36;
    role = "worker";
    # 首次 join 需要提前放置 token 文件到 /var/lib/k0s/k0stoken
    tokenFile = "/var/lib/k0s/k0stoken";
    dataDir = "/var/lib/k0s";
    # ⚠️ 2026-10-11 zen14 迁入新集群 acme-prod：
    #    · node-ip 从 10.144.200.2（老 Build ET）改为 10.144.150.3（新集群 ET）
    #    · 标签/tolerations 保持不变（新集群的 buildNodeLabelKey 同为
    #      node-role.kubernetes.io/build，故 buildkitd 能直接调度到本节点）
    #
    # ⚠️ `--cluster-dns`（2026-10-12 加）：本节点不在集群所在 VPC 内，而集群
    #    CoreDNS 会把对象存储域名解析成 VPC 链路本地地址 `169.254.0.47`
    #    （VPC 外不可达）：
    #        集群 kube-dns 10.112.0.10 → 169.254.0.47          ✗
    #        build-local DNS           → 公网地址               ✓
    #    故把本节点**所有** pod 的 DNS 指向本机的 build-local CoreDNS
    #    （`kube-dns-build-local` = 10.119.194.33，internalTrafficPolicy: Local
    #      ⇒ 命中本机实例）。它同时能解集群内名字（Corefile 里带
    #    `kubernetes cluster.local` 插件），是 kube-dns 的完整替代。
    #
    #    第二值 10.112.0.10 是兜底：本机实例没有 endpoint 时是「连接被拒」，
    #    解析器会改用下一个 nameserver（降级期间 COS 域名会拿回 169.254.x）。
    #
    #    ⚠️ k0s **不支持**用 worker profile 覆盖 clusterDNS（官方文档明确列出
    #       clusterDNS / clusterDomain 等不可覆盖），只能走这个 flag；
    #       而 kubelet 的 `--help` 写明「Command-line flags override
    #       configuration from this file」⇒ flag 能压过 k0s 生成的
    #       `clusterDNS: ["10.112.0.10"]`。
    #
    #    对应声明在另一仓库：system-manager-acme-net 的
    #    kubenix/helm/build-local-dns.nix（文件头「三、谁用它」）与
    #    systems/x86_64-linux/acme-prod-net/manifests.nix。
    #    ⚠️ 10.119.194.33 与那边的 `buildLocalDnsServiceIP` **必须一致**。
    extraArgs = ''--kubelet-extra-args="--cluster-dns=10.119.194.33 --resolv-conf=/etc/kubelet-resolv.conf --node-ip=${nodeIp} --node-labels=wants-role/build=,wants-role/proxy= --register-with-taints=dedicated=zen14:NoSchedule --eviction-hard=memory.available<100Mi,nodefs.available<5%,nodefs.inodesFree<5%,imagefs.available<5% --image-gc-high-threshold=95 --image-gc-low-threshold=90 --eviction-pressure-transition-period=5m"'';
    spec.api.address = "0.0.0.0";
    spec.workerProfiles = [
      {
        name = "default";
        values = {
          evictionHard = {
            "memory.available" = "100Mi";
            # 磁盘压力阈值：剩余 5% 时才触发，等价于 95% 使用率
            "nodefs.available" = "5%";
            "nodefs.inodesFree" = "5%";
            "imagefs.available" = "5%";
          };
          # 镜像 GC 默认阈值通常更早触发；显式提高到 95%，避免在 ~85% 使用率就进入磁盘回收/压力流程
          imageGCHighThresholdPercent = 95;
          imageGCLowThresholdPercent = 90;
        };
      }
    ];
  };

  systemd.tmpfiles.rules = [
    "d /etc/k0s 0755 root root -"
    "d /opt/local-path-provisioner 0777 root root -"
    "d /opt/local-path-provisioner/woodpecker-cache 0777 root root -"
    "d /opt/local-path-provisioner/woodpecker-cache/buildkit-cache 0777 root root -"
    "d /opt/local-path-provisioner/woodpecker-cache/npm-cache 0777 root root -"
    "d /opt/local-path-provisioner/woodpecker-cache/mvn-cache 0777 root root -"
    "d /opt/local-path-provisioner/woodpecker-cache/maven-target-cache 0777 root root -"
    "d /var/lib/pi-shared 0750 root agent -"
    "d /var/lib/pi-shared/agent 0750 root agent -"
    "d /var/lib/agent/.pi 0750 agent agent -"
    "d /var/lib/agent/.pi/agent 0750 agent agent -"
    "L+ /var/lib/agent/.pi/agent/skills - - - - /var/lib/pi-shared/agent/skills"
    "L+ /var/lib/agent/.pi/agent/extensions - - - - /var/lib/pi-shared/agent/extensions"
    "L+ /var/lib/agent/.pi/agent/models.json - - - - /var/lib/pi-shared/agent/models.json"
  ];

  systemd.services.woodpecker-buildkit-cache-gc = {
    description = "GC old Woodpecker BuildKit local cache";
    wantedBy = [ "multi-user.target" ];
    path = with pkgs; [
      coreutils
      findutils
      util-linux
      gawk
    ];
    serviceConfig = {
      Type = "oneshot";
    };
    script = ''
      set -euo pipefail

      cache_dir="/opt/local-path-provisioner/woodpecker-cache/buildkit-cache"
      retention_days=7
      high_watermark=85

      if [ ! -d "$cache_dir" ]; then
        echo "cache dir not found: $cache_dir, skip"
        exit 0
      fi

      chmod 0777 "$cache_dir" || true

      echo "gc old buildkit cache files older than $retention_days days"
      find "$cache_dir" -mindepth 1 -mtime +"$retention_days" -print -delete || true

      usage="$(df -P /opt/local-path-provisioner | awk 'NR==2{gsub("%","",$5); print $5}')"
      if [ "''${usage:-0}" -ge "$high_watermark" ]; then
        echo "disk usage ''${usage}% >= ''${high_watermark}%, wipe buildkit cache"
        find "$cache_dir" -mindepth 1 -print -delete || true
      fi
    '';
  };

  systemd.timers.woodpecker-buildkit-cache-gc = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "30m";
      Persistent = true;
    };
  };

  system.activationScripts.agentPiSharedConfig = {
    deps = [
      "users"
      "groups"
    ];
    text = ''
      set -eu
      src_base=/home/jojo/.pi/agent
      dst_base=/var/lib/pi-shared/agent

      ${pkgs.coreutils}/bin/mkdir -p "$dst_base"

      if [ -d "$src_base/skills" ]; then
        ${pkgs.coreutils}/bin/rm -rf "$dst_base/skills"
        ${pkgs.coreutils}/bin/cp -rT "$src_base/skills" "$dst_base/skills"
        ${pkgs.coreutils}/bin/chown -R root:agent "$dst_base/skills"
        ${pkgs.coreutils}/bin/chmod -R u=rwX,g=rX,o= "$dst_base/skills"
      fi

      if [ -d "$src_base/extensions" ]; then
        ${pkgs.coreutils}/bin/rm -rf "$dst_base/extensions"
        ${pkgs.coreutils}/bin/cp -rT "$src_base/extensions" "$dst_base/extensions"
        ${pkgs.coreutils}/bin/chown -R root:agent "$dst_base/extensions"
        ${pkgs.coreutils}/bin/chmod -R u=rwX,g=rX,o= "$dst_base/extensions"
      fi

      if [ -f "$src_base/models.json" ]; then
        ${pkgs.coreutils}/bin/install -D -m 0640 -o root -g agent "$src_base/models.json" "$dst_base/models.json"
      fi
    '';
  };

  # 审计：记录谁读了凭据。auditd 是内核级，管不到"用不用得上"，
  # 但能回答"昨晚是哪个进程把 ~/.aliyun 读走了"。
  #
  # 收窄过一轮（2026-10-25）：最初对 ~/.kube 整目录挂 rwa，实测一小时 8000+
  # 事件，绝大部分来自 kubectl 的 discovery 缓存（`~/.kube/cache/discovery/*`
  # 每次调用读几十个 json，不含量任何凭据），以及 ssh 反复读 id_ed25519。
  # 现在：
  #   - ~/.kube 只挂 config 一个文件（真正存集群凭据的地方）
  #   - 权限位只留 r（读），写/属性变更不记录
  #   - ~/.ssh 保留（私钥价值最高），噪音靠 -p r 压
  # 查看：ausearch -k creds -ts recent
  security.auditd.enable = true;
  security.audit.rules = [
    "-w /home/jojo/.aliyun -p r -k creds"
    "-w /home/jojo/.kube/config -p r -k creds"
    # 不挂 ~/.kube/cache/oidc-login：kubectl 每次调用都让 kubelogin 读一次 token
    # 缓存，实测 60 秒 30 条、全部来自 comm="kubectl-oidc_lo"，没有信号价值。
    # audit 的 -F exe!= 需要精确 store 路径，每次升级都变，不采用。
    "-w /home/jojo/.ssh -p r -k creds"
    "-w /home/jojo/.gnupg -p r -k creds"
    "-w /home/jojo/.local/share/password-store -p r -k creds"
    "-w /run/agenix.d -p r -k agenix"
  ];

  # sudo 规则
  security.sudo.extraRules = [
    # jojo 可以免密码切换到 agent 用户运行 pi
    {
      users = [ "jojo" ];
      runAs = "agent";
      commands = [
        {
          command = piBin;
          options = [ "NOPASSWD" ];
        }
      ];
    }
    # jojo：passwordlessSudo 打开时免密码（与 nova13 同一套规则），
    # 关闭时仍走 SUDO_ASKPASS 弹 GUI。SETENV 允许继承环境变量（包括 SUDO_ASKPASS）。
    {
      users = [ "jojo" ];
      commands = [
        {
          command = "ALL";
          options = (lib.optional passwordlessSudo "NOPASSWD") ++ [ "SETENV" ];
        }
      ];
    }
    # agent 用户执行 sudo 仍需要密码
    {
      users = [ "agent" ];
      commands = [
        {
          command = "ALL";
          options = [ "SETENV" ];
        }
      ];
    }
  ];

}
