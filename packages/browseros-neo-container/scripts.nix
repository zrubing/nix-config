# BrowserOS neo 容器内部跑的脚本，两个镜像共用：
#
#   browseros-neo-container        完整镜像：整个 closure 打进镜像层，镜像自包含
#                                  （nova13 在用，跟官方镜像等价）
#   browseros-neo-container-mini   最小镜像：镜像里只有 /etc、/home、/data 这些
#                                  目录骨架和指向 store 的符号链接，二进制本身靠
#                                  运行时 `-v /nix/store:/nix/store:ro` 提供
#
# 抽出来是为了让"容器里到底跑什么"只有一份定义。两个镜像的差异只应在镜像层，
# 不该在入口脚本上分叉。
{
  lib,
  pkgs,
  namespace,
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
  #
  # 注意这里的 `wait_ports_free`：宿主上 BrowserClaw 撞到 TIME-WAIT 会顺延端口
  # 并写回 config.json（见 modules/home/browseros-neo 的实测记录）。容器里由
  # supervisor 先等到端口（含 TIME-WAIT）全部消失再启动，所以容器内端口永远
  # 是 9010/9110/9210，不会漂。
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
  #
  # viewerBind：noVNC 的监听地址。完整镜像沿用 0.0.0.0，由宿主 nftables 限流；
  # 最小镜像给自己传 127.0.0.1，不依赖宿主的防火墙配置（zen14 的 firewall
  # 是整体关闭的，没有地方能兜住 6080）。
  entrypoint =
    { viewerBind ? "0.0.0.0" }:
    pkgs.writeShellApplication {
      name = "neo-entrypoint";
      runtimeInputs = [
        pkgs.coreutils
        pkgs.util-linux
        pkgs.jq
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
        downloads="$data/downloads"

        prepare() {
          mkdir -p "$data/profile" "$data/browserclaw" "$downloads" \
            "$data/tool-output" "$xdg_dir" "$home_dir" /tmp/.X11-unix
          # /tmp 本身也要 1777：Xvfb 由 uid 1000 启动，要在 /tmp 里写
          # .X<n>-lock；镜像层的 /tmp 可能被规范化成 0755（nix-snapshotter
          # 的 copyToRoot 实测会掉权限），只 chmod 子目录不够。
          chmod 1777 /tmp /tmp/.X11-unix
          chown -R "$puid:$pgid" "$data" "$home_dir" "$xdg_dir"
          chmod 700 "$data" "$data/tool-output" "$xdg_dir"

          # 下载必须落在挂载卷里，否则会写进容器可写层：宿主看不到，
          # 容器重启即丢。两道约束，和上游 docker entrypoint 一致：
          #   1) /home/neo/Downloads 软链到 $data/downloads，覆盖按 HOME
          #      推导出的默认下载目录；
          #   2) Chromium 受管策略固定 DownloadDirectory，避免复用的
          #      profile 记住旧目录，或 Save As 弹窗把文件写到别处。
          rm -rf "$home_dir/Downloads"
          ln -sfn "$downloads" "$home_dir/Downloads"
          mkdir -p /etc/chromium/policies/managed
          jq -n --arg directory "$downloads" \
            '{DownloadDirectory: $directory, PromptForDownloadLocation: false}' \
            > /etc/chromium/policies/managed/neo-downloads.json
          chmod 644 /etc/chromium/policies/managed/neo-downloads.json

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

        spawn novnc --listen "${viewerBind}:$viewer_port" \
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
{
  inherit
    browser
    version
    fontsConf
    binPath
    supervisor
    entrypoint
    ;
}
