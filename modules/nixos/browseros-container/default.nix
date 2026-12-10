# BrowserOS Neo 的官方 headless 容器。
#
# 为什么不是 Nix 包 + Xvfb + x11vnc + noVNC 的手工栈：
#   · 官方镜像的 entrypoint 已经把 CDP/ claw-server / MCP 端口**钉死**在
#     9110/9210/9010，并且重启时由 supervisor 只重启 Neo；容器重启则是新
#     netns，不存在我们在宿主机上遇到的「旧 claw-server + TIME_WAIT 把 9210
#     漂到 9211」。
#   · viewer 是官方 noVNC（websockify :6080），openbox 负责最大化与
#     viewer 驱动的分辨率，手机接管体验比手工 x11vnc + novnc 好。
#   · 一个 data 目录只跑一个容器；profile/logins/agent 数据都在 /data。
#
# 网络：必须 --network=host。
#   nova 的浏览器流量走 sib（TUN + nfqueue）。podman 默认 bridge 的转发走
#   FORWARD，绕开 sib 的 OUTPUT 捕获，浏览器会**静默直连**；而 cilium 的
#   podEgress 规则只匹配 `iifname "lxc*"`，不覆盖 podman 的 veth。host 网络
#   让容器的 socket 直接是宿主 OUTPUT，sib 原样接住（实测 google.com 可开）。
#
# 端口暴露：host 网络下 viewer 6080 / MCP 9010 绑 0.0.0.0（都无鉴权），
# claw-server 9210 绑 127.0.0.1。这里用 nftables 把 6080/9010/9210 在
# 非 loopback 入向上全部 drop；对外只留 neo-preview 在 ET 地址上的 9212。
#
# 与桌面版 0.52.1.1 的差异：官方镜像的 claw-server 是 0.0.93，MCP 工具里
# 没有 request_human_help/await_human_help（宿主版 0.0.104 有）。官方设计
# 是让 agent 自己的 harness（DSH）在聊天里向人要登录，viewer 只负责人工
# 接管；所以 nova 上的 neo-help-notify 停用，preview 页只保留「接管」。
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
in
{
  options.${namespace}.browseros-container = with lib; {
    enable = mkEnableOption "Official BrowserOS Neo headless container";

    image = mkOption {
      type = types.str;
      default = "ghcr.io/browseros-ai/neo@sha256:61d9427a2658b4e676ab3bd68d22d42e1f866c4a40197c185d439bfc5d64775d";
      description = ''
        固定到 digest，避免 latest 漂移。升级：podman pull 新 tag，取
        RepoDigests，改这里后 rebuild。
      '';
    };

    user = mkOption {
      type = types.str;
      default = "jojo";
      description = "data 目录的属主；PUID/PGID 由该用户/组派生。";
    };

    dataDir = mkOption {
      type = types.str;
      default = "/home/jojo/neo-data";
      description = "挂到容器 /data 的目录（profile、browserclaw、downloads）。";
    };

    screen = mkOption {
      type = types.str;
      default = "1600x1000";
      description = "Xvnc 初始分辨率（viewer 连上后会跟随标签页大小）。";
    };

    hostedMode = mkOption {
      type = types.bool;
      default = false;
      description = ''
        false = BROWSERCLAW_HOSTED_MODE=0（桌面模式：save_skill / 密码保存等）；
        true = 1（hosted：只给浏览器工具，隐藏 skills）。
      '';
    };

    sandbox = mkOption {
      type = types.bool;
      default = true;
      description = ''
        true 时传 NEO_SANDBOX=true 并 --security-opt=seccomp=unconfined，
        让 Chromium 保留 sandbox（实测容器内可用）；false 走镜像默认的
        --no-sandbox。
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
      inherit (cfg) image;
      autoStart = true;
      volumes = [ "${cfg.dataDir}:/data" ];
      environment = {
        PUID = toString user.uid;
        PGID = toString group.gid;
        NEO_SCREEN = cfg.screen;
        NEO_SANDBOX = if cfg.sandbox then "true" else "false";
        BROWSERCLAW_HOSTED_MODE = if cfg.hostedMode then "1" else "0";
      };
      extraOptions = [
        "--network=host"
        "--shm-size=1g"
      ]
      ++ lib.optional cfg.sandbox "--security-opt=seccomp=unconfined"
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
