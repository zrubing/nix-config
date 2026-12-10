# BrowserOS Neo 的 headless 容器（本地构建镜像）。
#
# 为什么不用官方 ghcr.io/browseros-ai/neo：
#   官方 latest（0.52.1.2）构建于 2026-11-12，claw-server 停在 0.0.93；
#   claw-server 官方已经到 0.0.107，0.0.104（2026-11-27）才带
#   request_human_help/await_human_help。本地 packages/browseros-neo-container
#   用桌面包 0.52.1.1（claw-server 0.0.104）构建，human-help、Hermes 通知、
#   preview 的「交还控制」都保留。
#
# 容器内：
#   Xvfb :1 → x11vnc :5900（loopback）→ noVNC :6080
#   浏览器 → MCP :9010 / CDP :9110 / preview :9210（--browseros-*-port 钉死）
#   supervisor 只重启浏览器；Xvfb/x11vnc/noVNC 任一退出则容器退出，由
#   systemd/podman 的 restart policy 拉起。
#
# 网络：必须 --network=host。
#   nova 的浏览器流量走 sib（TUN + nfqueue）。podman 默认 bridge 的转发走
#   FORWARD，绕开 sib 的 OUTPUT 捕获，浏览器会静默直连；cilium 的 podEgress
#   只匹配 `iifname "lxc*"`，不覆盖 podman 的 veth。host 网络让容器的 socket
#   直接是宿主 OUTPUT，sib 原样接住（实测 google.com 可开）。
#
# 端口暴露：host 网络下 viewer 6080 / MCP 9010 绑 0.0.0.0（都无鉴权），
# preview 9210 绑 127.0.0.1。nftables 把 6080/9010/9210 在非 loopback 入向
# 全部 drop；对外只留 neo-preview 在 ET 地址上的 9212。
{
  config,
  lib,
  pkgs,
  namespace,
  ...
}:
let
  cfg = config.${namespace}.browseros-container;
  user = config.users.users.${cfg.user};
  group = config.users.groups.${user.group};
  imageTag = "browseros-neo-headless:${pkgs.${namespace}.browseros-neo.version}";
in
{
  options.${namespace}.browseros-container = with lib; {
    enable = mkEnableOption "BrowserOS Neo headless container";

    image = mkOption {
      type = types.str;
      default = imageTag;
      description = ''
        传给 podman run 的镜像 tag，必须与 imageFile 里镜像的 tag 一致。
      '';
    };

    imageFile = mkOption {
      type = types.nullOr types.path;
      default = pkgs.${namespace}.browseros-neo-container;
      description = ''
        本地构建的镜像 tarball；oci-containers 在启动前 podman load。
        设为 null 可改用 image 指定的外部镜像（例如官方 digest）。
      '';
    };

    user = mkOption {
      type = types.str;
      default = "jojo";
      description = "data 目录的属主；PUID/PGID 由该用户/组派生。";
    };

    dataDir = mkOption {
      type = types.str;
      default = "/home/jojo/neo-nix-data";
      description = "挂到容器 /data 的目录（profile、browserclaw、downloads、tool-output）。";
    };

    screen = mkOption {
      type = types.str;
      default = "1600x1000";
      description = "Xvfb 屏幕几何（WxH；容器入口会追加 x24）。";
    };

    sandbox = mkOption {
      type = types.bool;
      default = true;
      description = ''
        true：浏览器保留 Chromium sandbox（FHS bwrap + 容器 seccomp=unconfined）。
        false：给浏览器追加 --no-sandbox，排障用。
      '';
    };

    extraOptions = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "追加给 podman run 的参数。";
    };
  };

  config = lib.mkIf cfg.enable {
    virtualisation.podman.enable = true;
    virtualisation.oci-containers.backend = "podman";

    systemd.tmpfiles.rules = [
      "d ${cfg.dataDir} 0700 ${cfg.user} ${user.group} -"
    ];

    virtualisation.oci-containers.containers.neo = {
      inherit (cfg) image imageFile;
      autoStart = true;
      volumes = [ "${cfg.dataDir}:/data" ];
      environment = {
        PUID = toString user.uid;
        PGID = toString group.gid;
        NEO_SCREEN = cfg.screen;
      }
      // lib.optionalAttrs (!cfg.sandbox) { NEO_NO_SANDBOX = "1"; };
      extraOptions = [
        "--network=host"
        "--shm-size=1g"
        # FHS 包装器（bwrap）要在容器内建 user namespace；默认 seccomp
        # profile 会把它挡掉。browser sandbox 是否启用由 sandbox 选项决定。
        "--security-opt=seccomp=unconfined"
      ]
      ++ cfg.extraOptions;
    };

    # 容器和宿主同 netns，无鉴权的 6080/9010 会直接出现在所有接口上。
    # 只放行 loopback：对外入口是 neo-preview 的 9212（绑 ET 地址）。
    networking.nftables = {
      enable = true;
      tables.neo-guard = {
        family = "inet";
        content = ''
          chain input {
            type filter hook input priority -200; policy accept;
            iifname != "lo" tcp dport { 6080, 9010, 9210 } drop
          }
        '';
      };
    };
  };
}
