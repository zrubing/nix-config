# zen14 的 neo：跑 nix-snapshotter 镜像的 **headless 容器**，不是宿主 GUI 窗口。
#
# 仓库里四条路的分工（别混）：
#   modules/home/browseros-neo            宿主原生 GUI（bwrap FHS 包），绑桌面会话；
#                                         屏幕上必有一个 Chromium 窗口，关窗即退出。
#   modules/nixos/browseros-headless      宿主进程 + 宿主 Xvfb。
#   modules/nixos/browseros-container     podman + 自包含镜像（nova13 在用）。
#   modules/nixos/browseros-neo-container（本文件）
#                                         containerd + nix-snapshotter 的清单镜像；
#                                         桌面无窗口，人工接管走 127.0.0.1:6080。
#
# ── 为什么不用 virtualisation.oci-containers ───────────────────────────
# 它只驱动 podman/docker。本镜像的"层"是一组 /nix/store 路径而不是 tar，只有
# `nerdctl --snapshotter nix` 能把它们挂成 rootfs，podman 看到的是空壳。
#
# ── 网络：默认 bridge，可选 host ───────────────────────────────────────
# bridge（默认）给容器独立 netns，好处是 **TIME-WAIT 随 netns 一起消失**：
# 浏览器崩了 supervisor 立刻重起，不用再等 60 秒让宿主上的残留 socket 散掉。
# 代价与前提：
#   1. 出网仍需进代理。zen14 上 mihomo 的 auto-route 是**策略路由**
#      （`ip rule 9002: not iif lo lookup 2022`），天然覆盖 veth 的转发流量，
#      所以桥接容器照样走 TUN —— 2026-12-11 实测：容器内 curl 直连 IP 301、
#      DNS 拿到 fakeip、Meta 计数器增长。sing-box 的 auto_redirect 抓不到转发
#      流量（那是 nftables OUTPUT），这条结论不适用于它，见 modules/nixos/sib。
#   2. MCP 端点会看到**非 loopback 来源**（端口映射把源地址换成网桥网关），
#      BrowserOS 默认 `browseros.server.allow_remote_in_mcp=false` 会直接 RST。
#      所以启动前把该偏好写进 profile（见下方 seedPref），只在这里开：
#      MCP 只发布到宿主 127.0.0.1，容器网段里只有它自己。
#   3. noVNC 在容器里必须绑 0.0.0.0 才能被 portmap 投递（见
#      packages/browseros-neo-nsp）；宿主侧只发布 127.0.0.1:6080，等价于原来的
#      loopback-only。
#   4. 容器 DNS 显式给公共解析器：宿主 resolv.conf 指向 127.0.0.53，在容器里
#      是它自己的 loopback。查询会被 mihomo 的 TUN 劫持并返回 fakeip。
# host 模式保留给排障与回滚：与宿主共享 netns，MCP 来源是 127.0.0.1（不需要
# 上面那条偏好），但要付 TIME-WAIT 的等时代价（启动前用 ss -K 清掉，实测 1.8s）。
#
# ── CNI 配置为什么要放 /etc/cni/net.d/default/ ────────────────────────
# cilium 的 CNI 管理会把 /etc/cni/net.d 下别人的 conflist 改名成
# `*.cilium_bak`（实测：本模块先前放的 99-neotest.conflist 和 nerdctl 自己生成的
# nerdctl-bridge.conflist 都被搬走了）。nerdctl 自己的网络住在 net.d/default/
# 子目录，cilium 不动那里，所以本模块也放那里。
#
# ── 镜像从哪来 ────────────────────────────────────────────────────────
# packages/browseros-neo-nsp。每次启动用 `nix2container load` 登记一遍：只写
# containerd 元数据、不复制字节（幂等）；升级浏览器或 nixpkgs 后 rebuild 会算出
# 新 tar 路径，单元重启时自动换掉镜像。
#
# ── 端口（宿主侧）──────────────────────────────────────────────────────
#   9010  BrowserClaw MCP（发布到 127.0.0.1）—— servers.nix 写死的就是这个
#   6080  noVNC（发布到 127.0.0.1）
# 容器内部的 9110（CDP）/9210（claw-server）不发布，只在容器 netns 内。
#
# ── 数据 ──────────────────────────────────────────────────────────────
# <dataDir>/{profile,browserclaw,downloads,tool-output}，默认 /var/lib/browseros-neo。
# 目录由容器 entrypoint 自己建并 chown 到 PUID:PGID。
# 下载经受管策略固定到 /data/downloads（宿主 <dataDir>/downloads），
# /home/neo/Downloads 软链到同一目录，容器可写层里不留下载文件。
{
  config,
  lib,
  pkgs,
  namespace,
  ...
}:
let
  cfg = config.${namespace}.browseros-neo-container;

  user = config.users.users.${cfg.user};
  group = config.users.groups.${user.group};

  # 容器名固定：ExecStart 的 --name 与 ExecStopPost 的 rm -f 必须指向同一个。
  containerName = "browseros-neo";

  # bridge 模式要发布到宿主 loopback 的两个端口；host 模式什么都不发布。
  networkArgs =
    if cfg.network == "bridge" then
      [
        "--network"
        cfg.networkName
        "--publish"
        "127.0.0.1:${toString cfg.mcpPort}:9010"
        "--publish"
        "127.0.0.1:${toString cfg.viewerPort}:6080"
        "--dns"
        cfg.dns
      ]
    else
      [
        "--network"
        "host"
      ];

  # 一次启动的全部动作放在一个脚本里：清旧容器 → load 镜像 → 建 data 目录
  # →（bridge 模式）预置偏好 → exec nerdctl run。
  # exec 是必须的：让 systemd 的 MainPID 就是 nerdctl，stop 时的 SIGTERM
  # 才会被转发进容器（不 exec 的话信号只打到 shell）。
  run = pkgs.writeShellApplication {
    name = "browseros-neo-container";
    runtimeInputs = [
      pkgs.nerdctl
      # nix2container 是 nix-snapshotter 自带的 loader。不能用 `nerdctl load`：
      # 它要按 platform 解包镜像，而这类镜像的层是 store 路径（非常规 tar），
      # 实测直接死在 "unable to initialize unpacker: no unpack platforms defined"。
      pkgs.nix-snapshotter
      pkgs.coreutils
      pkgs.jq
      pkgs.iproute2
      # nerdctl 走 bridge 网络时要自己调 iptables 读写 portmap/隔离规则，
      # 它只认 PATH 里的可执行文件（不在 nix store 里硬编码）。缺了会在启动时
      # 直接 "failed to load networking flags: exec: iptables: ... not found"。
      pkgs.iptables
    ];
    text = ''
      set -eu
      image_tar="$1"
      data_dir="$2"
      image_ref="$3"
      puid="$4"
      pgid="$5"

      # 上一轮可能留下同名容器：nerdctl 被 SIGKILL、或容器退出时 --rm 没跑完。
      # 不清掉这一轮会直接死在 "container name already in use"。
      nerdctl rm -f ${lib.escapeShellArg containerName} >/dev/null 2>&1 || true

      nix2container load "$image_tar" >/dev/null

      install -d -m 0700 "$data_dir"

      ${lib.optionalString (cfg.network == "host") ''
        # host 模式：清掉上一轮留在 9010/9110/9210/6080/5900 上的 TIME-WAIT。
        #
        # --network host 与宿主共享网络命名空间，上一轮浏览器退出时它和
        # claw-server/客户端之间的连接会以 TIME-WAIT 停在宿主上。容器里的
        # supervisor 会等到这些 socket 全部消失才敢起浏览器（BrowserClaw 的 bind
        # 不带 SO_REUSEADDR，撞上就顺延端口，9010 一漂 MCP 就废）。实测：不清时
        # 单元重启要等满 60s（TIME_WAIT 的固定时长），清了之后是 2s。
        #
        # 只匹配这五个端口、只匹配 time-wait 状态 —— 都是已关闭连接的残壳。
        ss -K -tan state time-wait \
          'sport = :9010 or sport = :9210 or sport = :9110 or sport = :6080 or sport = :5900' \
          >/dev/null 2>&1 || true
      ''}

      ${lib.optionalString (cfg.network == "bridge") ''
        # bridge 模式：让 MCP 接受来自网桥网关的连接。
        #
        # 端口映射把宿主 127.0.0.1 的连接换成网桥网关地址送进容器，BrowserOS
        # 默认拒绝非 loopback 来源（allow_remote_in_mcp=false），表现是 TCP 建连
        # 就被 RST，客户端只看到 "connection reset"。
        #
        # 这个偏好住在 **Local State**（browser 级），不是 Default/Preferences：
        # 2026-12-11 对照实测 —— 只写 Default/Preferences 时 MCP 仍然 reset；
        # 写进 Local State 之后 2.5s 就 200。别"顺手"改成另一份。
        #
        # 代价被边界锁死了：MCP 只发布到宿主 127.0.0.1，容器网段里只有它自己。
        prefs="$data_dir/profile/Local State"
        mkdir -p "$(dirname "$prefs")"
        [ -s "$prefs" ] || printf '%s\n' '{}' > "$prefs"
        if jq -e . "$prefs" >/dev/null 2>&1; then
          tmp="$(mktemp "$prefs.XXXXXX")"
          if jq '.browseros.server.allow_remote_in_mcp = true' "$prefs" > "$tmp"; then
            chmod --reference="$prefs" "$tmp"
            mv -f "$tmp" "$prefs"
          else
            rm -f "$tmp"
          fi
        fi
        chown "$puid:$pgid" "$prefs"
      ''}

      # --security-opt seccomp=unconfined 不是可选优化：浏览器是 bwrap 包装器，
      #   要在容器内建 user namespace，containerd 的默认 seccomp profile 会挡，
      #   表现为满屏 "bwrap: No permissions to create a new namespace"。
      # --shm-size：容器默认 /dev/shm 只有 64 MiB，Chromium 多标签时会在那儿
      #   崩；supervisor 已经加了 --disable-dev-shm-usage 兜底，这里给足更稳。
      exec nerdctl --snapshotter nix run \
        --rm \
        --name ${lib.escapeShellArg containerName} \
        ${lib.escapeShellArgs networkArgs} \
        --security-opt seccomp=unconfined \
        --shm-size 1g \
        --env PUID="$puid" \
        --env PGID="$pgid" \
        --env NEO_SCREEN=${lib.escapeShellArg cfg.screen} \
        ${lib.escapeShellArgs (lib.optionals (!cfg.sandbox) [ "--env" "NEO_NO_SANDBOX=1" ])} \
        --volume "$data_dir:/data" \
        "$image_ref"
    '';
  };
in
{
  options.${namespace}.browseros-neo-container = with lib; {
    enable = mkEnableOption "BrowserOS neo as a headless container (nix-snapshotter image)";

    network = mkOption {
      type = types.enum [
        "bridge"
        "host"
      ];
      default = "bridge";
      description = ''
        bridge：容器独立 netns（TIME-WAIT 不污染宿主，浏览器自愈重起立即生效），
        需要允许 remote MCP，端口经 portmap 发布到宿主 loopback。
        host：与宿主共享 netns（MCP 来源天然是 loopback），代价是重启要等
        TIME-WAIT 散掉。排障与回滚用。
      '';
    };

    networkName = mkOption {
      type = types.str;
      default = "neo";
      description = "bridge 模式下使用的 CNI 网络名（同时是 conflist 的 name）。";
    };

    subnet = mkOption {
      type = types.str;
      default = "10.77.0.0/24";
      description = "bridge 网络的 IPv4 子网。不要和 k0s/cilium、EasyTier 的段重叠。";
    };

    gateway = mkOption {
      type = types.str;
      default = "10.77.0.1";
      description = "bridge 网络的网关地址（必须是 subnet 内的可用地址）。";
    };

    mcpPort = mkOption {
      type = types.port;
      default = 9010;
      description = "宿主 loopback 上的 MCP 端口（官方契约，servers.nix 写死）。";
    };

    viewerPort = mkOption {
      type = types.port;
      default = 6080;
      description = "宿主 loopback 上的 noVNC 端口。";
    };

    dns = mkOption {
      type = types.str;
      default = "223.5.5.5";
      description = ''
        容器内的 nameserver。宿主的 127.0.0.53 在容器里是它自己的 loopback，
        所以必须显式给一个可达的地址；查询会被 mihomo 的 TUN 劫持成 fakeip。
      '';
    };

    user = mkOption {
      type = types.str;
      default = "jojo";
      description = ''
        容器内浏览器进程的 uid/gid 来源（PUID/PGID），也是 dataDir 的属主。
      '';
    };

    dataDir = mkOption {
      type = types.str;
      default = "/var/lib/browseros-neo";
      description = ''
        宿主上挂给容器 /data 的目录。浏览器 profile 在 <dataDir>/profile，
        它等价于 GUI 实例的 ~/.config/browser-claw。
      '';
    };

    screen = mkOption {
      type = types.str;
      default = "1600x1000";
      description = "容器内 Xvfb 的屏幕几何（WxH；入口脚本会追加 x24）。";
    };

    sandbox = mkOption {
      type = types.bool;
      default = true;
      description = ''
        true：保留 Chromium sandbox（容器内 bwrap + seccomp=unconfined）。
        false：给浏览器追加 --no-sandbox，仅排障用。
      '';
    };

    image = mkOption {
      type = types.package;
      default = pkgs.${namespace}.browseros-neo-nsp;
      defaultText = literalExpression "pkgs.${namespace}.browseros-neo-nsp";
      description = "nix-snapshotter 镜像（tar 形式的清单）。";
    };

    imageRef = mkOption {
      type = types.str;
      # name/tag 定义在 packages/browseros-neo-nsp：name = "browseros-neo-headless"，
      # tag = "<version>-nsp"。版本从浏览器包取，避免两处各写一遍。
      default = "browseros-neo-headless:${pkgs.${namespace}.browseros-neo.version}-nsp";
      defaultText = literalExpression ''"browseros-neo-headless:<version>-nsp"'';
      description = ''
        load 之后用来 run 的镜像引用。改 packages/browseros-neo-nsp 的
        name/tag 时必须同步这里。
      '';
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      # neo-clip：把宿主剪贴板推进容器里那个 X display 的 CLIPBOARD，之后在
      # noVNC 窗口里对目标输入框按 Ctrl+V 即可。绕开 noVNC 1.7 剪贴板面板的
      # 五步流程（点图标 → 打开隐藏面板 → 粘进 textarea → **失焦**触发 change
      # 事件 → 再点回远端按 Ctrl+V），漏一步就是"粘不进去"。
      #
      # 端口在这里注入：使用者不该为了粘一段文本去记 viewerPort 是多少。
      # 注入的 --port 放在前面，命令行上再给一个 --port 会覆盖它（argparse 取后者）。
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "neo-clip" ''
          exec ${pkgs.${namespace}.browseros-neo-clip}/bin/neo-clip --port ${toString cfg.viewerPort} "$@"
        '')
      ];

      systemd.services.${containerName} = {
      description = "BrowserOS neo (headless container, MCP 127.0.0.1:${toString cfg.mcpPort}, noVNC 127.0.0.1:${toString cfg.viewerPort})";

      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [
        "containerd.service"
        "nix-snapshotter.service"
        "network-online.target"
      ];
      requires = [
        "containerd.service"
        "nix-snapshotter.service"
      ];
      # 不用 BindsTo：containerd 重启（升级、崩溃）时 BindsTo 会把本单元**停掉**
      # 且不再拉起，neo 于是一直缺席到下次 reboot。改成靠 Restart=always 自愈。
      #
      # 显式给失败预算：默认 5 次/10 秒在 RestartSec=5 下永远打不满，会变成
      # 每 5 秒重试一次且永不失败。10 次/5 分钟之后单元进 failed，留痕。
      startLimitIntervalSec = 300;
      startLimitBurst = 10;

      path = [
        pkgs.nerdctl
        pkgs.coreutils
        # ExecStopPost 里的 `nerdctl rm -f` 也要拆 CNI 网络（删 portmap 规则），
        # 同样需要 iptables 在 PATH 里。
        pkgs.iptables
      ];

      serviceConfig = {
        Type = "simple";
        Restart = "always";
        RestartSec = 5;

        # 容器 entrypoint 最多等 120s 让 9010/9110/9210 的 TIME-WAIT 散掉；
        # 默认 90s 的启动超时会把正在等的进程掐死。
        TimeoutStartSec = 180;
        TimeoutStopSec = 60;

        # 容器进程不在本单元的 cgroup 里（containerd shim 托管），stop 时只杀
        # nerdctl 会留下孤儿容器，下一轮就撞名。这条负责收尾。
        ExecStopPost = [
          "-${pkgs.nerdctl}/bin/nerdctl rm -f ${containerName}"
        ];

        ExecStart = lib.escapeShellArgs [
          "${run}/bin/browseros-neo-container"
          "${cfg.image}"
          cfg.dataDir
          cfg.imageRef
          (toString user.uid)
          (toString group.gid)
        ];
      };
    };
    })

    # cilium 会重命名 /etc/cni/net.d 下的其他 conflist（见文件头），所以放
    # net.d/default/ —— nerdctl 自己的网络也在那儿，cilium 不碰。
    (lib.mkIf (cfg.enable && cfg.network == "bridge") {
      environment.etc."cni/net.d/default/nerdctl-${cfg.networkName}.conflist".text = builtins.toJSON {
        cniVersion = "1.0.0";
        name = cfg.networkName;
        plugins = [
          {
            type = "bridge";
            bridge = "${cfg.networkName}0";
            isGateway = true;
            # 保留 masquerade：容器→公网在进 TUN 前会被改写源地址，回程由
            # conntrack 还原。关掉也能通（实测），但与 nerdctl 默认行为不一致，
            # 排查时容易踩到"为什么只有这一台机器行为不同"。
            ipMasq = true;
            hairpinMode = true;
            ipam = {
              type = "host-local";
              ranges = [
                [
                  {
                    inherit (cfg) subnet gateway;
                  }
                ]
              ];
              routes = [
                { dst = "0.0.0.0/0"; }
              ];
            };
          }
          {
            type = "portmap";
            capabilities.portMappings = true;
          }
          {
            type = "firewall";
            ingressPolicy = "same-bridge";
          }
          { type = "tuning"; }
        ];
      };
    })
  ];
}
