# BrowserOS Neo 的本地 headless 容器镜像（自包含版，nova13 在用）。
#
# 为什么不直接用官方 ghcr.io/browseros-ai/neo：
#   · 官方 latest（0.52.1.2）构建于 2026-11-12，claw-server 停在 0.0.93；
#     claw-server 官方已经到 0.0.107，0.0.104（2026-11-27）才带
#     request_human_help/await_human_help。
#   · 我们的桌面包 0.52.1.1 是 11-27 之后的构建，里面就是 0.0.104；
#     用它做镜像，human-help 流程（Hermes 通知 + preview 的「交还控制」）
#     不用丢。
#
# 镜像里跑什么：
#   Xvfb :1 → x11vnc :5900（loopback）→ noVNC/websockify :6080
#   浏览器本体 → MCP :9010 / CDP :9110 / preview API :9210
#   supervisor 只重启浏览器；Xvfb/x11vnc/noVNC 任一退出则容器退出，
#   由 systemd/podman 的 restart policy 拉起。
#
# 与 browseros-neo-container-mini 的区别只有一个：本镜像把整个 closure 打进
# 镜像层（tar 里约等于 closure 大小，`podman load` 后 /var/lib/containers 再
# 占一份）。mini 版改在运行时挂宿主 /nix/store，代价是镜像不能搬去别的机器。
# 容器内跑什么由 ./scripts.nix 唯一决定，两边不重复。
#
# 端口用浏览器自己的 --browseros-*-port 参数钉死（0.52.1.1 实测支持，
# config.json 会写回 {"cdp":9110,"proxy":9010,"server":9210}）。
# 即使端口在容器内被残留进程/TIME-WAIT 占住，supervisor 也会先清进程、
# 等 socket 全部消失再启动，不依赖宿主机的 systemd guard。
#
# 网络由调用方决定：nova13 上用 --network=host，让容器的 socket 直接走
# 宿主的 sib（TUN + nfqueue）。podman bridge 的 FORWARD 会绕过 sib，
# cilium 的 podEgress（iifname lxc*）也不覆盖 podman veth。
{
  lib,
  pkgs,
  namespace,
  ...
}:
let
  scripts = import ./scripts.nix { inherit lib pkgs namespace; };
  inherit (scripts) browser version fontsConf binPath supervisor;
  entrypoint = scripts.entrypoint { };
in
pkgs.dockerTools.buildLayeredImage {
  name = "browseros-neo-headless";
  tag = version;

  contents = [
    pkgs.bash
    pkgs.coreutils
    pkgs.findutils
    pkgs.gnugrep
    pkgs.gnused
    pkgs.iproute2
    pkgs.procps
    pkgs.util-linux
    pkgs.xauth
    pkgs.xvfb
    pkgs.x11vnc
    pkgs.novnc
    pkgs.tini
    pkgs.dejavu_fonts
    pkgs.noto-fonts-cjk-sans
    browser
    entrypoint
  ];

  extraCommands = ''
    mkdir -p etc home/neo data tmp var/run bin

    cat > etc/passwd <<'EOF'
    root:x:0:0:root:/root:/bin/sh
    neo:x:1000:100::/home/neo:/bin/sh
    EOF
    cat > etc/group <<'EOF'
    root:x:0:
    neo:x:100:
    EOF
    cat > etc/nsswitch.conf <<'EOF'
    hosts: files dns
    EOF
    cat > etc/hosts <<'EOF'
    127.0.0.1 localhost
    EOF

    mkdir -p etc/fonts etc/ssl/certs
    cp ${fontsConf} etc/fonts/fonts.conf
    # claw-server 的 reqwest/posthog 直接从系统 CA 目录加载根证书；
    # 缺了会 panic（"No CA certificates were loaded from the system"）。
    cp ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt etc/ssl/certs/ca-certificates.crt

    chmod 1777 tmp
    chmod 0700 data
    ln -sf ${pkgs.bash}/bin/bash bin/sh
  '';

  config = {
    Entrypoint = [
      "${pkgs.tini}/bin/tini"
      "--"
      "${entrypoint}/bin/neo-entrypoint"
    ];
    WorkingDir = "/home/neo";
    Env = [
      "HOME=/home/neo"
      "USER=neo"
      "LOGNAME=neo"
      "PATH=${binPath}"
      "NEO_DATA_DIR=/data"
      "PUID=1000"
      "PGID=100"
      "NEO_SCREEN=1600x1000"
      "FONTCONFIG_FILE=/etc/fonts/fonts.conf"
      "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt"
      "SSL_CERT_DIR=/etc/ssl/certs"
      "CLAW_ANALYTICS_ENABLED=0"
    ];
    ExposedPorts = {
      "6080/tcp" = { };
      "9010/tcp" = { };
    };
    Labels = {
      "org.opencontainers.image.title" = "BrowserOS neo headless";
      "org.opencontainers.image.description" = "Desktop BrowserOS neo (0.52.1.1 / claw-server 0.0.104) on Xvfb + noVNC, with MCP and human help";
      "org.opencontainers.image.version" = version;
      "com.browseros.claw-server.version" = "0.0.104";
    };
  };
}
