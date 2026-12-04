{
  config,
  inputs,
  lib,
  pkgs,
  system,
  ...
}:
let
  pkgs-unstable = import inputs.nixpkgs-unstable {
    inherit system;
    overlays = [ (import ../../../overlays/easytier-bin { }) ];
  };

  hostName = config.networking.hostName;

  # ── 每台机器加入的 ET 网络（**唯一事实源**）─────────────────────────────
  #
  # 一台机器可以同时在**多个** ET 网络里：每个网络 = 一个独立实例 = 一个 tun 设备。
  # 由 nixpkgs 的 `services.easytier.instances` 渲染成「一实例一 systemd service」
  # （`easytier-<实例名>.service`），无需手写 portal/启动脚本。
  #
  # 字段：
  #   ipv4      该实例在本网络的虚拟 IP（网内可见，非秘密，故留在代码里）
  #   portBase  监听端口基数，占用 portBase..portBase+3（tcp/udp、wg、quic、faketcp）
  #
  # ⚠️ **端口必须逐实例错开**：所有实例跑在同一台机器上，绑同一组端口必然冲突。
  #    判据见 `networks` 下方的 assertion —— 冲突会在求值阶段就报错，不会等到运行时。
  #
  # ⚠️ 为什么需要「一台机器多个网络」：
  #    zen14 迁入新集群（sg-prod）后，若只留在 sg-prod，就**再也够不到 nova13**
  #    （nova13 在 ali 网络里）—— 两机分属不同 ET 网络时，它们之间连 relay 都没有
  #    （relay 只存在于同一网络内部）。实测：`ping 10.144.200.3` 100% 丢包、
  #    `easytier-cli peer` 里 nova13 出现 0 次。
  #    两台都是家用机，需要经 ali 中转互通，故让它们共处 ali 网络。
  etNetworksByHost = {
    zen14 = [
      # 新集群 acme-prod 的集群 ET（网关 acme-prod-net）。
      # kubelet 的 --node-ip 用的是这个地址，**不可随意改动**。
      {
        network = "sg-prod";
        ipv4 = "10.144.150.3";
        portBase = 11010;
      }
      # 老集群的 Build ET（网关 ali）。恢复 zen14 迁走前的地址 10.144.200.2，
      # 使 zen14 ↔ nova13 重新同网络，从而能直连/经 ali 中转。
      {
        network = "ali";
        ipv4 = "10.144.200.2";
        portBase = 12010;
      }
    ];
    nova13 = [
      # 老集群 Build ET（原有归属，保持不变）。
      {
        network = "ali";
        ipv4 = "10.144.200.3";
        portBase = 11010;
      }
      # 新集群 SG-prod（2026-10-12 加入，成为该集群第二个 build 节点）。
      # kubelet 的 --node-ip 用这个地址。
      {
        network = "sg-prod";
        ipv4 = "10.144.150.4";
        portBase = 12010;
      }
    ];
  };

  # 本机的实例列表；未登记的机器 = 不参与任何 ET 网络。
  myNetworks = etNetworksByHost.${hostName} or [ ];

  # ── 机器间按主机名互访（/etc/hosts）───────────────────────────────────
  #
  # 两机之间没有 DNS：mDNS / LLMNR 是链路本地组播，过不了 ET 的三层 tun
  # （nova13 上 `getent hosts zen14` 为空就是这个原因）。
  #
  # 所以主机名 → ET 地址必须落成 /etc/hosts，且地址**从上面的拓扑表派生**，
  # 不在别处再抄一遍 IP —— 抄一遍就是下次漂移。
  #
  # 一个主机名只能映射一个地址，故要挑网络：取 peerNetworkPriority 里第一个
  # **双方都在**的网络。ali 排在 sg-prod 前，因为 ali 正是为「zen14 ↔ nova13
  # 互通」专门保留的（见 etNetworksByHost 的注释）；sg-prod 内两机互通要绕
  # SG 网关（2026-12-04 实测 323~551ms，同路径 ali 93ms / 0% 丢包）。
  peerNetworkPriority = [ "ali" "sg-prod" ];

  myNetworkNames = map (n: n.network) myNetworks;

  # 两台机器共同参与的网络名，按 peerNetworkPriority 的顺序过滤（过滤保持原序，
  # 故结果天然按优先级排好）；没有共同网络 = 不互通。
  sharedNetworkName =
    peer:
    let
      theirs = map (n: n.network) peer;
    in
    lib.findFirst
      (name: lib.elem name myNetworkNames && lib.elem name theirs)
      null
      peerNetworkPriority;

  peerHosts = lib.foldlAttrs (
    acc: peer: nets:
    let
      name = sharedNetworkName nets;
      net = if name == null then null else lib.findFirst (n: n.network == name) null nets;
    in
    if peer == hostName || net == null then
      acc
    else
      acc // { ${net.ipv4} = (acc.${net.ipv4} or [ ]) ++ [ peer ]; }
  ) { } etNetworksByHost;

  # 端口不重叠校验 —— 同一台机器内两两比较。
  # 放在求值阶段：配错网络时 `nixos-rebuild` 立刻失败，而不是运行时才暴露
  # 「第二个实例起不来、第一个实例被顶掉」这类静默故障。
  portRange = n: lib.range n.portBase (n.portBase + 3);
  overlaps = a: b: lib.any (p: lib.elem p (portRange b)) (portRange a);
  # 取所有两两组合（i < j），保留网络属性本身而非下标。
  allPairs = lib.concatLists (
    lib.imap0 (i: a: map (b: { inherit a b; }) (lib.drop (i + 1) myNetworks)) myNetworks
  );
  portConflicts = map (p: "${p.a.network} ↔ ${p.b.network} (${toString p.a.portBase}/${toString p.b.portBase})") (
    lib.filter (p: overlaps p.a p.b) allPairs
  );

  # ── ET 网络凭据来源 ───────────────────────────────────────────────────
  #
  # 三个值（network_name / network_secret / peer）**全部来自 sops**：
  # peer 里含网关公网 IP，而本仓库是公开 GitHub 仓库，写进代码即全球可见。
  #
  # ⚠️ 新增网络必须**同时**改两处，缺一处 `nixos-rebuild` 直接失败：
  #      1. ./default.nix（本文件）的 etNetworksByHost
  #      2. modules/nixos/sops/default.nix（声明解密哪些 key）
  secretPrefix = network: "easytier/${network}";

  # P2P 行为参数 —— 所有节点、所有网络的单一来源。
  #
  # 结论：**不建 P2P，全部走中继**（ali 28ms / sg 网关 107~274ms）。
  #
  # 演进史（别再翻烧饼，两条都实测过）：
  #   2026-05-12（7b0b323）关 P2P —— 为压制「ET 拿 cilium/Meta 虚拟地址当候选拨号」，
  #                          但当时认定 bind_device 就够，于是……
  #   2026-10-11 开 need_p2p —— 想恢复直连。
  #   2026-10-22 回退到「只走中继」—— 递归路径**根本挡不住**，见下。
  #
  # 根因（2026-10-22 实测，两个独立缺陷叠加）：
  #   1) 候选地址污染：ET 的候选 = 本机所有「非 p2p、非 tun、up、有 IP」的网卡
  #      （easytier/src/common/network.rs: InterfaceFilter::filter_iface）。
  #      tun0/tun1/Meta 被正确排除，但 **cilium_host（10.246.x）符合条件**，
  #      于是被当 P2P 候选广播出去。对端居然连得上 —— 因为 cilium overlay
  #      本身就跑在 ET 隧道（tun0）上，形成自指链：
  #          ali ET → cilium(vxlan) → sg-prod ET → nova13
  #      另外 local_ipv4() 用 connect 8.8.8.8 探测本机地址，被 mihomo TUN
  #      劫持成 198.18.0.1，这个假地址也被当成本机地址广播（日志可见对
  #      udp://198.18.0.1:12010 的拨号，甚至两个实例互连）。
  #   2) 选路只看 cost 不看质量：p2p(0) 恒优于 relay(2)，且死链上报
  #      lat=0.00ms —— 越烂的链路看起来越优，永不回落到中继。
  #      （所以 latency_first 也救不了：它会优先选那条 0.00ms 的死链。）
  #
  # bind_device 挡不住 1)：它只约束发包网卡，往本机虚拟地址拨号不需要出物理网卡。
  # ET 2.6.4 的 FlagsInConfig 里没有候选地址过滤项，1) 无法从配置侧修。
  #
  # 实测症状（2026-10-22 16:00）：
  #   · ping 10.144.200.3 → 90% 丢包，RTT 397~1003ms；ssh 三次 28.4s/0.22s/0.23s
  #   · ali 网络 nova13：p2p 308→1024ms、62~66% 丢包，remote 全是 10.246.3.53；
  #     10 分钟重连 77 次
  #   · sg-prod 网络 zen14↔nova13：p2p 0.00ms / 100% 丢包；tun0 TX 13.1GB、
  #     dropped 405 万 —— cilium vxlan 被灌进死链
  #   · 同期 ali 网关 28.9ms / 0% 丢包，中继一直是健康的
  #
  # 代价（已知并接受）：sg-prod 内 zen14↔nova13 的 cilium vxlan 要绕 SG 网关，
  # 跨节点 pod 流量延迟上升；但此前那条直连是 100% 丢包的，绕路至少可用。
  #
  # 若将来真要恢复直连，前提是让 ET 不把 cilium/Meta 地址当候选 —— 2.6.4 做不到。
  etFlags = {
    accept_dns = true;
    bind_device = true;
    # 不主动连普通节点，也不对任何广播候选拨号。
    disable_p2p = true;
    # 必须缺省：disable_p2p 下 need_p2p 仍会触发互连，等于把 P2P 又打开。
    need_p2p = false;
  };
  # 渲染成 TOML `[flags]` 段。所有实例共用，避免"同一语义两处各写一份"
  # （改一次 flag 要同时改 TOML 与 CLI 两处，正是过去漂移的成因）。
  renderFlags = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (k: v: "${k} = ${lib.boolToString v}") etFlags
  );

  # 单个实例名的渲染：`<主机名>-<网络名>`，便于在 `easytier-cli` 与
  # `systemctl status` 里一眼看出「哪台机器的哪个网络」。
  instanceName = net: "${hostName}-${net.network}";

  # 实例配置（TOML 全文）。用 configFile 方式而非模块的 settings：
  # 因为 network_secret 是 sops 占位符，只有经 sops.templates 渲染才会被替换成真值。
  instanceConfig = net: ''
    instance_name = "${instanceName net}"
    ipv4 = "${net.ipv4}"
    listeners = [
      "tcp://0.0.0.0:${toString net.portBase}",
      "udp://0.0.0.0:${toString net.portBase}",
      "wg://0.0.0.0:${toString (net.portBase + 1)}",
      "quic://0.0.0.0:${toString (net.portBase + 2)}",
      "ws://0.0.0.0:${toString (net.portBase + 1)}/",
      "wss://0.0.0.0:${toString (net.portBase + 2)}/",
      "faketcp://0.0.0.0:${toString (net.portBase + 3)}",
    ]

    [network_identity]
    network_name = "${config.sops.placeholder."${secretPrefix net.network}/network_name"}"
    network_secret = "${config.sops.placeholder."${secretPrefix net.network}/network_secret"}"

    [[peer]]
    uri = "${config.sops.placeholder."${secretPrefix net.network}/peer"}"

    [flags]
    ${renderFlags}
  '';

  # ── 自愈：网络切换后重启卡死的实例 ────────────────────────────────────
  #
  # 2026-11-10 实测：Wi-Fi 漫游换了 IP 之后，ET 进程活着、但到中转的 connect
  # 全部 2s 超时，持续 2 分钟以上不恢复；`systemctl restart` 立刻恢复。
  # 上游只修过「卡在 relay(2) 不出流量」那一类（#1697 / PR #1593），不覆盖这一
  # 类；ET 本身没有 watchdog，也没有 SIGHUP 重载，重试一旦卡住只能靠外部重启。
  #
  # 判据：`peer list` 里除 Local 外一个 peer 都没有 = 与整个 ET 网络失联。
  # **不**做「relay 但 0 字节」判定 —— 空闲节点本来就没有流量，那会误杀。
  #
  # 两条触发路径：
  #   1. NetworkManager dispatcher（主路径）：网络事件后 15s 检查，失败即重启。
  #      对应根因触发点（换 IP），恢复时间 ~20s。
  #   2. systemd timer（兜底）：每 60s 一次，连续 2 次失联才重启，防误杀。
  #
  # 冷却 5 分钟：网络真断时重启也没用，避免每轮都重启一遍。
  watchdog = pkgs.writeShellApplication {
    name = "easytier-watchdog";
    runtimeInputs = [
      pkgs-unstable.easytier
      pkgs.jq
      pkgs.iproute2
      pkgs.systemd
      pkgs.coreutils
      pkgs.gnugrep
    ];
    text = ''
      set -uo pipefail

      threshold=2
      grace=0
      while [ $# -gt 0 ]; do
        case "$1" in
          --threshold) threshold="$2"; shift 2 ;;
          --grace) grace="$2"; shift 2 ;;
          *) echo "unknown argument: $1" >&2; exit 2 ;;
        esac
      done

      state=/var/lib/easytier-watchdog
      mkdir -p "$state"
      if [ "$grace" -gt 0 ]; then sleep "$grace"; fi

      log() { printf '%s easytier-watchdog: %s\n' "$(date -Is)" "$*"; }

      # 没有默认路由 = 断网，重启解决不了，跳过（等网络回来再说）。
      if ! ip -4 route show default | grep -q .; then
        log "no default route, skip"
        exit 0
      fi

      rc=0
      for spec in ${lib.concatStringsSep " " (map (n: "'${instanceName n}:${toString (n.portBase + 10)}'") myNetworks)}; do
        inst="''${spec%%:*}"
        port="''${spec##*:}"
        unit="easytier-$inst.service"

        systemctl is-active --quiet "$unit" || continue

        last="$state/$inst.last"
        if [ -f "$last" ] && [ $(( $(date +%s) - $(cat "$last") )) -lt 300 ]; then
          continue
        fi

        # 先区分「RPC 门户连不上」和「门户通但一个 peer 都没有」：
        # 前者是 ET 的控制面问题（重启数据面没用，反而会误杀健康隧道），
        # 只有后者才是与网络失联。2026-11-10 nova13 上实测到 rpc 门户
        # 监听正常却拒绝连接，直接把隧道判死会每 5 分钟踢一次。
        if ! peers=$(easytier-cli -p "127.0.0.1:$port" -o json peer list 2>/dev/null); then
          log "$inst rpc portal unreachable, skip"
          continue
        fi
        if ! count=$(printf '%s' "$peers" | jq '[.[] | select(.cost != "Local")] | length' 2>/dev/null); then
          log "$inst peer list unparsable, skip"
          continue
        fi

        if [ "$count" -gt 0 ]; then
          rm -f "$state/$inst.fail"
          log "$inst healthy"
        else
          n=$(( $(cat "$state/$inst.fail" 2>/dev/null || echo 0) + 1 ))
          printf '%s\n' "$n" > "$state/$inst.fail"
          log "$inst has no remote peer ($n/$threshold)"
          if [ "$n" -ge "$threshold" ]; then
            log "restarting $unit"
            date +%s > "$last"
            rm -f "$state/$inst.fail"
            systemctl restart "$unit" || rc=1
          fi
        fi
      done
      exit "$rc"
    '';
  };
in
{
  assertions = [
    {
      assertion = portConflicts == [ ];
      message = ''
        ${hostName} 的 ET 实例监听端口冲突（每个实例占 portBase..portBase+3）：
        ${lib.concatMapStringsSep "\n" (c: "  ${c}") portConflicts}
        请给 etNetworksByHost.${hostName} 的实例分配不重叠的 portBase。
      '';
    }
  ];

  # 一实例一 sops 模板 —— sops-nix 在激活时把占位符替换成真值，
  # 落到 /run/secrets/rendered/easytier-<实例名>（0400 root）。
  #
  # `restartUnits` 是 sops-nix 的机制（**模板**上的选项，不是服务上的）：
  # 渲染结果变化时重启对应实例 —— 否则模板换了文件、进程仍读旧配置，
  # 表现为「配置对了但 ET 行为没变」。
  sops.templates = lib.genAttrs (map instanceName myNetworks) (name: {
    content = instanceConfig (lib.findFirst (n: instanceName n == name) null myNetworks);
    restartUnits = [ "easytier-${name}.service" ];
  });

  # 经 nixpkgs 原生 `services.easytier.instances` 启动：每实例一个 systemd service
  # （`easytier-<实例名>.service`），无需手写 portal / 启动脚本。
  #
  # ⚠️ 不走模块的 `settings`：network_secret 是 sops 占位符，只有 sops.templates
  #    渲染后的文件才含真值，故整份 TOML 走 `configFile`。
  services.easytier = lib.mkIf (myNetworks != [ ]) {
    enable = true;
    package = pkgs-unstable.easytier;
    instances = lib.genAttrs (map instanceName myNetworks) (name: {
      configFile = config.sops.templates."${name}".path;
      extraArgs = [
        "--rpc-portal"
        # 逐实例错开的 RPC 端口（portBase + 10），便于 `easytier-cli -p` 分别查询。
        "127.0.0.1:${toString ((lib.findFirst (n: instanceName n == name) null myNetworks).portBase + 10)}"
      ];
    });
  };

  # 对端主机名 → ET 地址。与 tcp-forward / kubefwd / 各系统自己的 networking.hosts
  # 并存：networking.hosts 是 attrsOf (listOf str)，同名 IP 的主机名列表自动合并。
  networking.hosts = lib.mkIf (peerHosts != { }) peerHosts;

  # 让 easytier-cli 进入系统 PATH，便于直接调试和查询实例。
  # watchdog 也放进来：NetworkManager dispatcher 脚本里按绝对路径调用它
  # （/run/current-system/sw/bin/easytier-watchdog），不放进 PATH 会变成空跑。
  environment.systemPackages = lib.mkIf (myNetworks != [ ]) [
    pkgs-unstable.easytier
    watchdog
  ];

  # ⚠️ 必须 before k0sworker：kubelet 通过 ET 隧道访问 apiserver。
  #    隧道未就绪时 k0s 先起，kubelet 会连不上 apiserver 并反复重试。
  systemd.services = lib.mkMerge [
    (lib.genAttrs (map (n: "easytier-${instanceName n}") myNetworks) (_: {
      before = [ "k0sworker.service" ];
    }))

    # 兜底轮询：连续 2 次（≈2 分钟）看不到任何远端 peer 才重启，防误杀。
    (lib.mkIf (myNetworks != [ ]) {
      easytier-watchdog = {
        description = "Restart EasyTier instances that lost every remote peer";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${watchdog}/bin/easytier-watchdog --threshold 2";
          StateDirectory = "easytier-watchdog";
        };
      };
    })
  ];

  systemd.timers."easytier-watchdog" = lib.mkIf (myNetworks != [ ]) {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "60s";
      AccuracySec = "10s";
      Unit = "easytier-watchdog.service";
    };
  };

  # 主路径：换 IP 的那一刻就检查（等 15s 让网络和 ET 都安定），失败立刻重启。
  # 用 systemd-run 拉起，避免 dispatcher 被这 15s 阻塞，也避免 NM 退出时把子进程带走。
  networking.networkmanager.dispatcherScripts = lib.mkIf (myNetworks != [ ]) [
    {
      type = "basic";
      source = pkgs.writeText "90-easytier-watchdog" ''
        #!/bin/sh
        case "$2" in
          up | dhcp4-change) ;;
          *) exit 0 ;;
        esac
        [ -x /run/current-system/sw/bin/easytier-watchdog ] || exit 0
        exec ${pkgs.systemd}/bin/systemd-run --quiet --collect --no-block \
          --description="EasyTier watchdog (network event)" \
          /run/current-system/sw/bin/easytier-watchdog --threshold 1 --grace 15
      '';
    }
  ];
}
