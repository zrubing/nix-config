{
  config,
  inputs,
  lib,
  namespace,
  pkgs,
  ...
}:
let
  mysecrets = inputs.mysecrets;
  cfg = config.${namespace}.miho;

  # ── 不变量渲染器（单一事实源：modules/nixos/net-policy）────────────────
  #
  # policy 的条目**优先且取并集**：extraConfig 是「本机代理偏好」，可以调节点、
  # 加规则；但「NTP 直连」「ET/集群网段不进代理」这类不变量不能因为
  # extraConfig 里写了同名字段就被顶掉 —— 所以这里先放 policy，再拼 extra。
  #
  # 顺序上 policy 的规则在最前（rule 表首条匹配），保证它不会被
  # `RULE-SET,geolocation-!cn` 这类宽规则提前命中。
  netPolicy = config.${namespace}.netPolicy;
  policyAddresses = netPolicy.bypassProxyAddresses;

  # mihomo 的 TUN 接口名，唯一声明点。
  tunDevice = "Meta";

  # pod 出网捕获（可选）。nft 规则、DNAT 目标与固定端口住在
  # modules/nixos/pod-egress —— 那条规则与客户端无关，留在客户端模块里会让
  # 「切客户端」把规则一起带走（2026-10-28 在 sib 上实测过这个静默失效）。
  # 这里只负责在同一个端口上开一个 redir 入站。
  #
  # 为什么 redir 入站能接住 DNAT 过来的连接：它靠 SO_ORIGINAL_DST 从 conntrack
  # 取原始目的地址，DNAT 与 REDIRECT 都会留下这条记录（sib 的 redirect 入站同理，
  # 二者对 netfilter 的要求完全一样）。
  podEgress = config.${namespace}.podEgress;
  podEgressListeners = lib.optional podEgress.enable {
    name = "pod-redirect-in";
    type = "redir";
    listen = "0.0.0.0";
    port = podEgress.listenPort;
  };

  # 共享节点清单拆成明文 meta + 密文 creds（见 lib/proxy-nodes-merge.jq 头注释）：
  # meta 决定「节点在不在」，creds 决定「连哪里」。进 store 的只有合并器与方言
  # 转换器，server/密码只以密文形式在运行时解密。
  proxyNodesCredsPath = config.age.secrets."proxy-nodes-creds".path;
  proxyNodesMetaPath = "${mysecrets}/proxy-nodes.meta.json";
  proxyNodesMergeJq = ../../../lib/proxy-nodes-merge.jq;
  proxyNodesJq = ../../../lib/proxy-nodes.jq;

  # v6 探测（脚本、状态路径、是否启用）都在 proxy-v6 模块，sib / miho 共用一份。
  proxyV6 = config.${namespace}.proxyV6;

  mergedExtraConfig = cfg.extraConfig // {
    # 规则主干整份来自 net-policy（单一事实源，含 bypassProxyPorts 的直连规则）。
    # 顺序：不变量 → extraConfig 偏好 → 兜底 MATCH。MATCH 必须最后一条，
    # 因为 mihomo 首条匹配 —— 追加在它后面的规则永远不会生效（曾经就是这么写的）。
    rules = netPolicy.mihoRules
      ++ (cfg.extraConfig.rules or [ ])
      ++ [ "MATCH,${netPolicy.final}" ];
    tun = (cfg.extraConfig.tun or { }) // {
      device = tunDevice;
      route-exclude-address = lib.unique (
        policyAddresses ++ (cfg.extraConfig.tun.route-exclude-address or [ ])
      );
    };
  }
  // lib.optionalAttrs (podEgressListeners != [ ]) {
    # 与 base 里可能存在的 listeners 追加合并（mihomo-render 用 `*+`，数组是追加）。
    listeners = (cfg.extraConfig.listeners or [ ]) ++ podEgressListeners;
  };

  mihomoExtraConfigFile = (pkgs.formats.yaml { }).generate "mihomo-extra.yaml" mergedExtraConfig;

  # 渲染管线的唯一实现。原先这段逻辑内嵌在下面的 systemd unit 里，任何需要
  # “生成一份等价配置”的场合都得复制一遍；抽成脚本后 prepare 与导出共用它。
  mihomoRender = pkgs.callPackage ../../../packages/mihomo-render { };

  # 代理入口的两条不变量（同为 token，prepare 阶段从密文展开，与 sib 同源）：
  #   dnsDirect     → dns.fake-ip-filter + dns.nameserver-policy（真实地址，且不经代理解析）
  #   tunnelExclude → tun.route-exclude-address（连服务器本身不进 TUN）
  #
  # 已验证（2026-10-26 ~ 27，nova13 实际跑 mihomo 期间核对过）：
  #   · /run/mihomo/config-with-secret.yaml 的 dns.fake-ip-filter 含全部节点域名
  #   · tun.route-exclude-address 含 directCidrs 的全部条目
  #   · 密文里没有 dns.fake-ip-filter-mode: whitelist
  #
  # 但三条仍需在回切时复核：它们取决于密文与 net-policy 的内容，而不是本段代码。
  # 密文里一旦有人加上 fake-ip-filter-mode: whitelist，语义就反过来，本段会错。
  netPolicyTokensJson = (pkgs.formats.json { }).generate "miho-net-policy-tokens.json" {
    dnsDirect = netPolicy.dnsDirectDomainTokens;
    tunnelExclude = netPolicy.tunnelExcludeTokens;
    # 必须真实解析的 geosite 类目（mihomo 名，前缀由渲染器加）。
    realAddressGeosites = lib.attrNames netPolicy.dnsRealAddressGeosites;
    # null = 关闭 fakeip v6（不写 fake-ip-range6）
    fakeip6 = netPolicy.fakeipInet6Range;
    # 旁路 socks 端口：固定出站、不看 rules。null = 不开监听。
    forcedProxy =
      if netPolicy.forcedProxySocksPort == null then
        null
      else
        {
          port = netPolicy.forcedProxySocksPort;
          name = "forced-proxy-in";
          proxy = netPolicy.forcedProxyOutbound;
        };
  };
in
{

  options.${namespace}.miho = with lib; {
    enable = mkEnableOption "Enable mihomo";
    core = mkOption {
      type = types.enum [ "mihomo" "concord" ];
      default = "mihomo";
      description = ''
        实际运行的代理内核。两者都读同一份渲染后的 Clash 配置：
        · mihomo  —— 原实现，NixOS services.mihomo 提供 systemd 单元；
        · concord —— Rust 实现，仍复用 mihomo.service 这个单元名与
          /run/mihomo/config-with-secret.yaml 配置路径，net-policy /
          proxy-quality / proxy-v6 / dae 的单元引用无需改动。
      '';
    };
    extraConfig = mkOption {
      type = types.attrs;
      default = { };
    };

    # 渲染产物路径，无条件求值（不随 enable 开关变化）：导出工具需要它们，
    # 但启用与否不该决定“能不能拿到输入”。internal 是因为它们只是内部管道。
    rendered = {
      extraConfigFile = mkOption {
        type = types.path;
        readOnly = true;
        internal = true;
        description = "合并后的 extraConfig（含 net-policy 规则），YAML 文件";
      };
      tokensFile = mkOption {
        type = types.path;
        readOnly = true;
        internal = true;
        description = "net-policy 的 token 声明（dnsDirect/tunnelExclude/fakeip6/forcedProxy）";
      };
    };
  };

  config = lib.mkMerge [
    {
      ${namespace}.miho.rendered = {
        extraConfigFile = mihomoExtraConfigFile;
        tokensFile = netPolicyTokensJson;
      };
    }

    (lib.mkIf cfg.enable {

    # 捕获面契约（modules/nixos/pod-egress 据此断言：nft 规则 DNAT 的端口真的
    # 有人监听）。这里是那个端口的**唯一**声明点 —— 上面 podEgressListeners
    # 也读同一个值。
    ${namespace}.podEgress.capture.tcpRedirectPort = lib.mkIf podEgress.enable podEgress.listenPort;

    environment.systemPackages =
      [ pkgs.${namespace}.mihomo ]
      ++ lib.optional (cfg.core == "concord") pkgs.${namespace}.concord;

    age.secrets.miho-conf.file = "${mysecrets}/miho-conf/zen14-test.age";

    # 节点凭据由 sib / miho 共用；两个模块同时声明同一份文件时只是合并，不冲突。
    age.secrets."proxy-nodes-creds".file = "${mysecrets}/proxy-nodes.creds.json.age";

    # 中转凭据与配置分离：加密的 miho-conf 里只留占位符，真实值在激活时注入。
    # 轮换密码只需要换 nix-secrets 里的 relay/*.age，不用重写整份 YAML。
    # tuic 的凭据不在这里：mihomo 已经没有 tuic 节点，它连的是本机 tuic-client
    # 开的 socks5（见 modules/nixos/tuic-client），uuid/password 由那边读。
    age.secrets."relay/hysteria-password".file = "${mysecrets}/relay/hysteria-password.age";

    services.mihomo = {
      enable = cfg.core == "mihomo";
      package = pkgs.${namespace}.mihomo;
      configFile = "/run/mihomo/config-with-secret.yaml";
      tunMode = true;
    };

    systemd.services.mihomo-prepare-config = {
      description = "Prepare merged mihomo config";
      before = [ "mihomo.service" ];
      after = [ "run-agenix.d.mount" ];
      # 注意：agenix 在本仓库是 activation script 安装的（/run/agenix 指向
      # /run/agenix.d/<generation>），并没有 agenix.service 这个单元。
      # 写成 Requires=agenix.service 会让 mihomo 直接起不来：
      #   Failed to restart mihomo.service: Unit agenix.service not found.
      requires = [ "run-agenix.d.mount" ];
      # 重启 mihomo 时连带重跑本单元，这样换完密钥只需 systemctl restart mihomo
      partOf = [ "mihomo.service" ];
      path = with pkgs; [
        coreutils
        iproute2
        jq
        yq-go
      ];
      serviceConfig = {
        Type = "oneshot";
      };
      script = ''
        set -euo pipefail

        # 两个输入都要就绪：主配置 + hysteria2 密码 + 节点清单 + 敏感地址表
        for f in miho-conf relay/hysteria-password proxy-nodes-creds net-policy-addresses; do
          i=0
          while [ "$i" -lt 60 ]; do
            [ -s "/run/agenix/$f" ] && break
            i=$((i + 1))
            sleep 1
          done
          if [ ! -s "/run/agenix/$f" ]; then
            echo "/run/agenix/$f is missing or empty after 60s" >&2
            ls -la /run/agenix /run/agenix.d 2>/dev/null || true
            exit 1
          fi
        done

        ip -4 addr show dev lo | grep -q '169.254.53.53/32' || ip addr add 169.254.53.53/32 dev lo

        install -d -m 0700 /run/mihomo

        # ── 合并节点清单（明文 meta + 密文 creds）──────────────────────
        # 与 sib 同一条管线：merge → 方言转换。这里只产出中间文件，不再手写节点。
        jq -f ${proxyNodesMergeJq} --slurpfile c /run/agenix/proxy-nodes-creds \
          ${proxyNodesMetaPath} > /run/mihomo/nodes.json

        # ── v6 可用性探测 ─────────────────────────────────────────────
        # 目标取节点清单里所有 v6 字面量（server6 与本身就是 v6 的 server）。
        # socks 节点是 127.0.0.1，不会命中 test(":")。
        drop_args=()
        ${lib.optionalString proxyV6.enable ''
          install -d -m 0700 ${proxyV6.stateDir}
          jq -r '.nodes[] | ((.server6 // empty), (.server // empty)) | select(test(":"))' \
            /run/mihomo/nodes.json | sort -u > ${proxyV6.targetsPath}
          v6="$(${proxyV6.checkScript})"
          printf '%s\n' "$v6" > ${proxyV6.availablePath}
          if [ "$v6" = 0 ]; then
            drop_args=(--drop-suffix '-v6')
          else
            # 有 v6 时剔除「本机 provider 提供的 v4 socks 上游」，只留它的 v6
            # 孪生腿：2026-12-09 18:03:58 本机 v4 到该节点的路径失联约 4 分钟
            # （同一台服务器的 v6 腿全程正常、服务端进程未重启），这 4 分钟里
            # url-test 组仍把 6 次拨号全交给 v4 腿，17 秒的重试预算用尽 →
            # turn error。两族同时在场时选谁由测速决定，测速没能及时摘掉死腿，
            # 就把 v4 腿直接移出候选集合；v6 没了会重新渲染，恢复 v4 腿并剔除
            # -v6（两条分支互斥，选族权留在 proxyV6 的可用性判断）。
            #
            # 不写死节点名：从明文节点清单派生（kind=socks、带 relay 描述、
            # 以 -v6 结尾，且同名 v4 节点存在）。改名、增减节点都不用改这里。
            # 限定 relay：只有本机 relay 客户端那条 v4 腿是固定走 v4 的；
            # xray 的 socks 上游自己按域名解析（实测 v4/v6 都在用），不在这条
            # 规则里。读 meta 而不是 /run/mihomo/nodes.json：合并器会把 relay
            # 字段删掉（那是实例声明，不是 mihomo 方言的一部分）。
            v4_twins="$(jq -r '
              [ .nodes[] | select(.enabled != false) | .name ] as $all
              | .nodes[]
              | select(.enabled != false)
              | select(.kind == "socks" and has("relay"))
              | .name
              | select(endswith("-v6"))
              | rtrimstr("-v6")
              | select(. as $b | $all | index($b))
            ' ${proxyNodesMetaPath} | paste -sd, -)"
            if [ -n "$v4_twins" ]; then
              drop_args=(--drop-name "$v4_twins")
            fi
          fi
        ''}

        # 渲染：base（age 密文）+ extraConfig（nix 侧声明）+ 节点清单 + token 展开。
        # 全部交给 mihomo-render —— 这是这段逻辑的唯一实现，导出工具用的是同一份。
        # 合并语义与几个必须保持一致的细节（对象深合并、数组追加、rules 整份来自
        # extra、base 里出现 rules 直接报错、__NETPOLICY_<键>__ 展开成多条）都写在
        # 那个脚本里，这里只负责把四份运行时输入喂进去。
        # 不把节点清单放进 nix 求值——那会把 server/密码落进世界可读的 /nix/store。
        ${mihomoRender}/bin/mihomo-render \
          --base /run/agenix/miho-conf \
          --extra ${mihomoExtraConfigFile} \
          --nodes-raw /run/mihomo/nodes.json \
          --nodes-jq ${proxyNodesJq} \
          --tokens ${netPolicyTokensJson} \
          --addresses ${netPolicy.addressTokenFile} \
          --dump-addresses ${netPolicy.directCidrsArtifact} \
          --url-test-eager \
          "''${drop_args[@]}" \
          --out /run/mihomo/config.merged.yaml
        # 中间文件里有节点地址明文，用完即删（最终配置在 /run/mihomo/config-with-secret.yaml）。
        rm -f /run/mihomo/nodes.json

        # 占位符替换。密码由 token_urlsafe 生成，只含 [A-Za-z0-9_-]，
        # sed 的替换串里不会出现需要转义的字符。
        #
        # 命名约定：中间产物（合并后、仍是占位符）叫 config.merged.yaml，
        # 只有替换过密码的最终文件才叫 config-with-secret.yaml —— 让任何人
        # （包括 agent）一眼看出哪份文件含明文凭据，不会误 cat。
        hy2_pw="$(tr -d '\n' < ${config.age.secrets."relay/hysteria-password".path})"
        sed \
          -e "s|__RELAY_HYSTERIA_PASSWORD__|$hy2_pw|g" \
          /run/mihomo/config.merged.yaml > /run/mihomo/config-with-secret.yaml.tmp

        if grep -q "__RELAY_" /run/mihomo/config-with-secret.yaml.tmp; then
          echo "mihomo 配置里仍有未替换的占位符" >&2
          exit 1
        fi

        chmod 0600 /run/mihomo/config-with-secret.yaml.tmp
        mv /run/mihomo/config-with-secret.yaml.tmp /run/mihomo/config-with-secret.yaml
        rm -f /run/mihomo/config.merged.yaml
      '';
    };

    systemd.services.mihomo = {
      # xray-client 提供 1086/1087 两个本地 socks5（xhttp 与 reality 节点靠它）。
      # 用 wants 而不是 requires：xray 挂了不该连累整个代理起不来，那两条节点
      # 交给 url-test 跳过即可；但启动顺序上先等它，缩短「代理已起、节点还没
      # 监听」的窗口。只在启用了 xray-client 的机器上加，避免无意义依赖。
      after =
        [ "mihomo-prepare-config.service" ]
        ++ lib.optional config.${namespace}.xray-client.enable "xray-client.service";
      wants = lib.optional config.${namespace}.xray-client.enable "xray-client.service";
      requires = [ "mihomo-prepare-config.service" ];
      # 密文 / extraConfig 内容变了要重启。agenix 路径是稳定的 /run/agenix/...，
      # unit 文本不变时 nixos-rebuild 不会动服务；用内容哈希做触发器，避免
      # 换无关 secrets 时被连带重启。
      restartTriggers = [
        (builtins.hashFile "sha256" "${mysecrets}/miho-conf/zen14-test.age")
        (builtins.hashFile "sha256" "${mysecrets}/relay/hysteria-password.age")
        (builtins.hashFile "sha256" "${mysecrets}/proxy-nodes.creds.json.age")
        (builtins.hashFile "sha256" "${mysecrets}/proxy-nodes.meta.json")
        (builtins.hashFile "sha256" "${mysecrets}/net-policy-addresses.json.age")
        mihomoExtraConfigFile
        netPolicyTokensJson
      ];
      serviceConfig = {
        AmbientCapabilities = lib.mkForce "CAP_NET_ADMIN CAP_NET_BIND_SERVICE";
        CapabilityBoundingSet = lib.mkForce "CAP_NET_ADMIN CAP_NET_BIND_SERVICE";
      };
    };

    # mihomo 不会写 resolved 的 per-link DNS（sing-box 会），这个单元补那一步。
    systemd.services.mihomo-dns-owner = {
      description = "Hand mihomo the system resolver's default route (resolved per-link DNS)";
      wantedBy = [ "multi-user.target" ];
      # resolved 重启会丢掉全部 per-link 状态，tun 重建也会 —— 两种都要重跑。
      after = [
        "mihomo.service"
        "systemd-resolved.service"
      ];
      partOf = [
        "mihomo.service"
        "systemd-resolved.service"
      ];
      path = with pkgs; [
        coreutils
        gnugrep
        iproute2
        systemd
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -u
        dev=${tunDevice}

        # 进程起来 ≠ tun 已建好。
        i=0
        while [ "$i" -lt 20 ]; do
          [ -d "/sys/class/net/$dev" ] && break
          i=$((i + 1))
          sleep 1
        done
        if [ ! -d "/sys/class/net/$dev" ]; then
          echo "mihomo-dns-owner: $dev 20s 内没出现（tun 没起来？）" >&2
          exit 1
        fi

        # 再等 DNS 监听就绪（ciphertext 里的 dns.listen，实测 127.0.0.1:53）。
        ready=0
        i=0
        while [ "$i" -lt 20 ]; do
          if ss -lunH 2>/dev/null | grep -qE '127\.0\.0\.1:53[[:space:]]'; then
            ready=1
            break
          fi
          i=$((i + 1))
          sleep 1
        done
        if [ "$ready" != 1 ]; then
          echo "mihomo-dns-owner: 127.0.0.1:53 20s 内没有监听，保持 resolved 现有上游" >&2
          exit 1
        fi

        resolvectl dns "$dev" 127.0.0.1
        resolvectl domain "$dev" '~.'

        # 验结果，不验文本：resolved 不认这条作用域就等于没做。
        if ! resolvectl domain "$dev" | grep -q '~\.'; then
          echo "mihomo-dns-owner: $dev 上没有挂上 ~. 路由域" >&2
          exit 1
        fi
        if ! resolvectl dns "$dev" | grep -q '127\.0\.0\.1'; then
          echo "mihomo-dns-owner: $dev 的 DNS 不是 127.0.0.1" >&2
          exit 1
        fi
      '';
    };
    })

    # concord 跑在同一份渲染配置上。v0.1.0+3 不识别 tun.auto-redirect 及其
    # mark（main 分支 2026-12-16 才加入，未发行），会降级为普通 TUN
    # auto-route（带用户态 TCP 栈）；实测转发、fake-ip、redir 监听均正常，
    # 只在日志里留 info/warning 级提示。
    (lib.mkIf (cfg.enable && cfg.core == "concord") {
      systemd.services.mihomo = {
        description = "Concord daemon, a Clash-profile-compatible proxy core in Rust";
        documentation = [ "https://github.com/concord-net/concord" ];
        requires = [ "network-online.target" ];
        after = [ "network-online.target" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          # 复用原 mihomo 的 StateDirectory：provider 规则缓存与 geodata 已在里面，
          # 首次启动不必重新从外网拉取，回切 mihomo 也不丢状态。
          ExecStart = "${pkgs.${namespace}.concord}/bin/concord run -c \${CREDENTIALS_DIRECTORY}/config.yaml -d /var/lib/private/mihomo";
          DynamicUser = true;
          StateDirectory = "mihomo";
          LoadCredential = "config.yaml:/run/mihomo/config-with-secret.yaml";

          ### Hardening（与 nixpkgs services.mihomo 的 tunMode 变体一致，例外见 ProcSubset）
          DeviceAllow = "";
          LockPersonality = true;
          MemoryDenyWriteExecute = true;
          NoNewPrivileges = true;
          PrivateDevices = false;
          PrivateMounts = true;
          PrivateTmp = true;
          PrivateUsers = false;
          # 不能用 nixpkgs mihomo 单元的 ProcSubset=pid：concord 的
          # auto-detect-interface 读 /proc/net/route 找默认出口网卡，
          # subset=pid 会把 /proc/net 整个藏掉，所有直连报
          # "no interface outside TUN reaches ..."。
          ProcSubset = "all";
          ProtectClock = true;
          ProtectControlGroups = true;
          ProtectHome = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          ProtectProc = "invisible";
          ProtectSystem = "strict";
          RestrictAddressFamilies = "AF_INET AF_INET6 AF_NETLINK";
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
          SystemCallFilter = "@system-service bpf";
          UMask = "0077";
        };
      };
    })
  ];

}
