# BrowserOS Neo 的本地 headless 容器镜像。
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
#   浏览器本体 → MCP :9010 / CDP :9110 / preview API :9210（loopback）
#   supervisor 只重启浏览器；Xvfb/x11vnc/noVNC 任一退出则容器退出，
#   由 systemd/podman 的 restart policy 拉起。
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
  browser = pkgs.${namespace}.browseros-neo;
  version = browser.version;

  # 容器里的 /etc 是镜像自己的，没有 NixOS 生成的 fonts.conf；不显式给
  # 一份，Chromium 的 Skia 会在 SkFontMgr_FontConfigInterface 里 FATAL。
  # 字体选 DejaVu（拉丁）+ Noto CJK（中文页面）。
  fontsConf = pkgs.makeFontsConf {
    fontDirectories = [
      pkgs.dejavu_fonts
      pkgs.noto-fonts-cjk-sans
    ];
  };

  binPath = lib.makeBinPath [
    pkgs.bash
    pkgs.coreutils
    pkgs.findutils
    pkgs.gawk
    pkgs.gnugrep
    pkgs.gnused
    pkgs.iproute2
    pkgs.procps
    pkgs.util-linux
    pkgs.xauth
    pkgs.xvfb
    pkgs.x11vnc
    pkgs.novnc
    browser
  ];

  # 浏览器 supervisor：清残留 → 等端口 → 起浏览器；浏览器退出就重来。
  # 单独成脚本是为了 setsid：容器停止时 entrypoint 可以按进程组收掉
  # 浏览器和它拉起的 claw-server 子进程，不留孤儿占 9210。
  supervisor = pkgs.writeShellApplication {
    name = "neo-browser-supervisor";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.iproute2
      pkgs.procps
      pkgs.util-linux
      browser
    ];
    text = ''
      set -euo pipefail

      data="''${NEO_DATA_DIR:-/data}"
      puid="''${PUID:-1000}"
      pgid="''${PGID:-100}"
      profile="$data/profile"
      proxy_port="''${NEO_PROXY_PORT:-9010}"
      cdp_port="''${NEO_CDP_PORT:-9110}"
      server_port="''${NEO_SERVER_PORT:-9210}"
      home_dir=/home/neo
      xdg_dir=/tmp/neo-xdg
      auth=/tmp/neo-xauth
      display_num="''${NEO_DISPLAY:-:1}"

      port_re=":(''${proxy_port}|''${server_port}|''${cdp_port})$"

      ports_free() {
        ! ss -tanH 2>/dev/null | awk -v re="$port_re" '$4 ~ re' | grep -q .
      }

      wait_ports_free() {
        for _ in $(seq 1 120); do
          ports_free && return 0
          sleep 1
        done
        echo "BrowserClaw ports still occupied after 120s" >&2
        ss -tanH 2>/dev/null | awk -v re="$port_re" '$4 ~ re' >&2 || true
        return 1
      }

      cleanup_stale() {
        pkill -f 'browseros-claw-server' 2>/dev/null || true
        pkill -f 'opt/browserclaw/browserclaw' 2>/dev/null || true
      }

      spawn_browser() {
        local extra=()
        if [ "''${NEO_NO_SANDBOX:-0}" = "1" ]; then
          extra+=(--no-sandbox)
        fi
        setpriv --reuid="$puid" --regid="$pgid" --clear-groups \
          env -i \
            HOME="$home_dir" USER=neo LOGNAME=neo LANG=C.UTF-8 PATH="$PATH" \
            FONTCONFIG_FILE=/etc/fonts/fonts.conf \
            SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
            SSL_CERT_DIR=/etc/ssl/certs \
            CLAW_ANALYTICS_ENABLED=0 \
            DISPLAY="$display_num" XAUTHORITY="$auth" XDG_RUNTIME_DIR="$xdg_dir" \
            BROWSERCLAW_DIR="$data/browserclaw" \
            BROWSERCLAW_HOSTED_MODE=0 \
            BROWSEROS_OUTPUT_DIR="$data/tool-output" \
            ${lib.escapeShellArg "${browser}/bin/browseros-neo"} \
              --user-data-dir="$profile" \
              --browseros-proxy-port="$proxy_port" \
              --browseros-cdp-port="$cdp_port" \
              --browseros-server-port="$server_port" \
              --no-first-run --no-default-browser-check \
              --disable-gpu --disable-dev-shm-usage \
              --window-size=1440,900 --window-position=0,0 \
              "''${extra[@]}"
      }

      cleanup_stale
      wait_ports_free

      while true; do
        # 上次崩溃留下的 singleton 锁会让 Chromium 以为已有实例在跑。
        rm -f "$profile/SingletonLock" "$profile/SingletonSocket" "$profile/SingletonCookie"
        spawn_browser || true
        cleanup_stale
        wait_ports_free || true
        sleep 1
      done
    '';
  };

  # 容器入口：准备 data/Xauth/display，起 Xvfb → x11vnc → noVNC，
  # 然后把浏览器交给 supervisor。任何基础设施进程退出都让容器退出。
  entrypoint = pkgs.writeShellApplication {
    name = "neo-entrypoint";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
      pkgs.xauth
      pkgs.xvfb
      pkgs.x11vnc
      pkgs.novnc
      supervisor
    ];
    text = ''
      set -euo pipefail

      data="''${NEO_DATA_DIR:-/data}"
      puid="''${PUID:-1000}"
      pgid="''${PGID:-100}"
      screen="''${NEO_SCREEN:-1600x1000}"
      display_num="''${NEO_DISPLAY:-:1}"
      display_short="''${display_num#:}"
      vnc_port="''${NEO_VNC_PORT:-5900}"
      viewer_port="''${NEO_VIEWER_PORT:-6080}"
      home_dir=/home/neo
      xdg_dir=/tmp/neo-xdg
      auth=/tmp/neo-xauth

      prepare() {
        mkdir -p "$data/profile" "$data/browserclaw" "$data/downloads" \
          "$data/tool-output" "$xdg_dir" "$home_dir" /tmp/.X11-unix
        chmod 1777 /tmp/.X11-unix
        chown -R "$puid:$pgid" "$data" "$home_dir" "$xdg_dir"
        chmod 700 "$data" "$data/tool-output" "$xdg_dir"

        # 容器重启后 /tmp 可能还留着上一轮的 display 锁/套接字。
        rm -f "/tmp/.X''${display_short}-lock" "/tmp/.X11-unix/X''${display_short}"

        # Xvfb 只把 display 交给同一个 cookie；x11vnc/browser 都读这个文件。
        rm -f "$auth"
        cookie="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
        xauth -f "$auth" add "$display_num" . "$cookie"
        chown "$puid:$pgid" "$auth"
        chmod 600 "$auth"

        rm -f "$data/profile/SingletonLock" "$data/profile/SingletonSocket" \
          "$data/profile/SingletonCookie"
      }

      spawn() {
        setpriv --reuid="$puid" --regid="$pgid" --clear-groups \
          env -i \
            HOME="$home_dir" USER=neo LOGNAME=neo LANG=C.UTF-8 PATH="$PATH" \
            DISPLAY="$display_num" XAUTHORITY="$auth" XDG_RUNTIME_DIR="$xdg_dir" \
            "$@"
      }

      shutdown() {
        local code="''${1:-0}"
        trap - TERM INT EXIT
        if [ -n "''${supervisor_pid:-}" ]; then
          kill -TERM -- "-$supervisor_pid" 2>/dev/null || true
        fi
        for pid in "''${xvfb_pid:-}" "''${vnc_pid:-}" "''${novnc_pid:-}"; do
          if [ -n "$pid" ]; then
            kill -TERM "$pid" 2>/dev/null || true
          fi
        done
        wait 2>/dev/null || true
        exit "$code"
      }

      prepare
      trap 'shutdown 0' TERM INT

      spawn Xvfb "$display_num" -screen 0 "''${screen}x24" \
        -nolisten tcp -auth "$auth" -noreset &
      xvfb_pid=$!

      for _ in $(seq 1 50); do
        [ -S "/tmp/.X11-unix/X''${display_short}" ] && break
        sleep 0.2
      done
      if [ ! -S "/tmp/.X11-unix/X''${display_short}" ]; then
        echo "Xvfb did not come up on $display_num" >&2
        shutdown 1
      fi

      spawn x11vnc -display "$display_num" -rfbport "$vnc_port" \
        -localhost -forever -shared -nopw -noxdamage &
      vnc_pid=$!

      spawn novnc --listen "0.0.0.0:$viewer_port" \
        --vnc "127.0.0.1:$vnc_port" --file-only &
      novnc_pid=$!

      setsid ${lib.escapeShellArg "${supervisor}/bin/neo-browser-supervisor"} &
      supervisor_pid=$!

      wait -n "$xvfb_pid" "$vnc_pid" "$novnc_pid" "$supervisor_pid" || true
      echo "an infrastructure process exited; shutting down" >&2
      shutdown 1
    '';
  };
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
