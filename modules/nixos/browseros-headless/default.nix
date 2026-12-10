# BrowserOS Neo 的 headless 实例：给没有桌面的常开机器跑一个真实 Chromium，
# agent 通过 BrowserClaw MCP 驱动，手机通过 preview/noVNC 接管。
#
# 为什么是 Xvfb 而不是 Chromium 的 --headless：
#   · preview 走 CDP 截图，两种方式都能出图；
#   · 但登录/2FA/扫码需要真实键盘输入，noVNC 只能接 X display；
#   · Xvfb 下浏览器行为与桌面实例一致，排障时看到的画面和 GUI 一样。
#
# 端口（同一台机器只跑一个 BrowserOS 实例时）：
#   BrowserClaw MCP   0.0.0.0:9010   （服务端对非 loopback 来源直接 reset）
#   preview API       127.0.0.1:9210 （只读，交给 neo-preview 代理）
#   CDP               127.0.0.1:9110
#   x11vnc            127.0.0.1:5900
#   noVNC/websockify  127.0.0.1:6080
# 如果 journal 里出现 9012/9211/9111，说明这台机器上有第二个实例（通常是
# 上次残留的进程）。先清掉再谈改端口：neo-preview 的 upstream 固定 9210。
#
# 进程边界：
#   xvfb-browseros     Xvfb；-noreset 保证浏览器重启时 display 不消失
#   browseros-headless 浏览器本体；systemd 的 control-group 会连带收掉它拉起的
#                      claw-server 子进程（只 kill 主进程会留下 9210 孤儿）
#   browseros-vnc      x11vnc；-localhost，外部入口只经 neo-preview 的 Caddy
#   browseros-novnc    noVNC 静态页 + WebSocket；同样只绑 loopback
{
  config,
  lib,
  pkgs,
  namespace,
  ...
}:
let
  cfg = config.${namespace}.browseros-headless;

  # Xvfb 的锁文件/套接字按 display 编号命名（:99 → /tmp/.X99-lock）。
  displayNum = lib.removePrefix ":" cfg.display;

  browserPackage = pkgs.${namespace}.browseros-neo;

  # Xvfb 默认不开访问控制，同一台机器上的其他用户也能连上 display 并
  # 操作这个浏览器（profile 里有登录态）。用 xauth cookie 把 display
  # 锁给服务用户；cookie 文件在 RuntimeDirectory 里，只有该用户可读。
  # BrowserClaw 会把上次选中的端口写回 config.json。重启时旧 claw-server 不
  # 是主进程，可能比浏览器晚几百毫秒退出；新实例看到 9210 还被占，就会把
  # server 漂到 9211 并写回配置——neo-preview 的 upstream 是固定 9210，从此
  # 预览 API 全 404。所以每次启动前先等三个端口空出来，再把端口钉回去。
  portGuard = pkgs.writeShellApplication {
    name = "browseros-headless-ports";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.iproute2
      pkgs.jq
      pkgs.procps
    ];
    text = ''
      set -eu
      config="$1"
      profile="$(dirname "$(dirname "$config")")"

      # 同机只应该有一个 headless 实例。旧实例的 claw-server 是 detached
      # 子进程，实测会活过 systemd 的 stop，继续占着 9210/9211；新实例发现
      # 端口被占就把 server 漂到 9212，而 neo-preview 的 upstream 固定 9210。
      # 这台机器没有桌面实例（GUI 在 zen14），可以安全地按名字清场。
      pkill -f 'browseros-claw-server' 2>/dev/null || true
      pkill -f 'opt/browserclaw/browserclaw' 2>/dev/null || true
      # 不能只 sleep 2：pkill 是异步的，旧 server 可能在 socket 检查之后才
      # 退出，于是检查通过、浏览器启动时又撞上刚生成的 TIME-WAIT。先等
      # 进程真的消失，socket 已经进入终态，后面的状态检查才有意义。
      for _ in $(seq 1 30); do
        if ! pgrep -f 'browseros-claw-server' >/dev/null 2>&1 &&
           ! pgrep -f 'opt/browserclaw/browserclaw' >/dev/null 2>&1; then
          break
        fi
        sleep 1
      done

      # 不能只探测“有没有人在 listen”：旧 claw-server 被 kill 后，它和
      # Caddy/Hermes 之间的连接会在 9210 上留下 TIME-WAIT，而 BrowserClaw
      # 的 bind 不带 SO_REUSEADDR，照样 EADDRINUSE，于是端口漂到 9211/9212。
      # 所以按 socket 状态等：本地端口上任何状态（LISTEN/TIME-WAIT/...）
      # 都算占用，直到全部消失（TIME-WAIT 最长 60s）。
      # 9212 故意不查：Caddy 自己监听 10.144.200.3:9212，不是浏览器端口。
      port_busy() {
        ss -tanH | awk -v p=":$1" '$4 ~ p"$" {found=1} END {exit !found}'
      }

      busy=0
      for _ in $(seq 1 120); do
        busy=0
        for port in 9010 9011 9012 9013 9210 9211 9213 9110 9111 9112 9113; do
          if port_busy "$port"; then
            busy=1
          fi
        done
        [ "$busy" = 0 ] && break
        sleep 1
      done
      if [ "$busy" != 0 ]; then
        echo "BrowserClaw ports still occupied after 120s" >&2
        ss -tanH | awk '$4 ~ /:(901[0-9]|921[0-9]|911[0-9])$/ {print}' >&2 || true
        exit 1
      fi

      # 端口是 BrowserClaw 写回的运行期状态；上一次漂移会留在 config 里。
      # 每次启动前钉回固定端口组，保证 preview upstream 永远是 9210。
      if [ -s "$config" ] && jq -e . >/dev/null 2>&1 < "$config"; then
        tmp="$(mktemp "$config.XXXXXX")"
        if jq '.ports = {"cdp":9110,"proxy":9010,"server":9210}' "$config" > "$tmp"; then
          chmod --reference="$config" "$tmp"
          mv -f "$tmp" "$config"
        else
          rm -f "$tmp"
        fi
      fi

      # 旧进程留下的 singleton 锁会让 Chromium 以为已有实例在跑。
      rm -f "$profile/SingletonLock" "$profile/SingletonSocket" "$profile/SingletonCookie"
    '';
  };

  # 端口钉死之后还要确认 preview API 真的在 9210：BrowserClaw 的端口选择
  # 是黑盒，失败要显式让 unit 失败并重来，而不是让 Caddy 静默 502。
  waitServer = pkgs.writeShellApplication {
    name = "browseros-headless-wait-server";
    text = ''
      set -eu
      for _ in $(seq 1 30); do
        if (exec 3<>/dev/tcp/127.0.0.1/9210) 2>/dev/null; then
          exit 0
        fi
        sleep 1
      done
      echo "preview API 9210 not listening after 30s" >&2
      exit 1
    '';
  };

  xauthSetup = pkgs.writeShellApplication {
    name = "xvfb-browseros-xauth";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.xauth
    ];
    text = ''
      set -eu
      auth="$1"
      display="$2"
      if [ ! -s "$auth" ]; then
        # xauth 的 key 必须是偶数个十六进制字符；base64 会被拒绝
        # （"key contains odd number of or non-hex characters"）。
        cookie="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
        xauth -f "$auth" add "$display" . "$cookie"
      fi
      chmod 0600 "$auth"
    '';
  };
in
{
  options.${namespace}.browseros-headless = with lib; {
    enable = mkEnableOption "Headless BrowserOS Neo instance on a virtual X display";

    user = mkOption {
      type = types.str;
      default = "jojo";
      description = ''
        运行浏览器的用户。profile 落在该用户的 ~/.config/browser-claw，
        MCP/preview 端口也按这个 profile 里的 config.json 分配。
      '';
    };

    display = mkOption {
      type = types.str;
      default = ":99";
      description = ''
        Xvfb 的 display，必须是 :N 形式。noVNC/x11vnc 都接这个 display。
      '';
    };

    screen = mkOption {
      type = types.str;
      default = "1600x1000x24";
      description = "Xvfb 的屏幕几何（WxHxD）。";
    };

    extraArgs = mkOption {
      type = types.listOf types.str;
      default = [
        "--no-first-run"
        "--no-default-browser-check"
        "--disable-gpu"
        "--disable-dev-shm-usage"
        "--window-size=1440,900"
        "--window-position=0,0"
      ];
      description = ''
        追加给 browseros-neo 的命令行参数。--disable-gpu 是必须的：
        Xvfb 没有 GPU，留着它只会刷初始化错误。
      '';
    };

    vnc = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          起 x11vnc + noVNC，给手机做人工接管（登录、2FA、扫码）。
          只绑 loopback；对外由 neo-preview 的 /vnc* 路由暴露。
        '';
      };

      port = mkOption {
        type = types.port;
        default = 5900;
        description = "x11vnc 的 RFB 端口（只绑 127.0.0.1）。";
      };

      webPort = mkOption {
        type = types.port;
        default = 6080;
        description = "noVNC/websockify 的 HTTP 端口（只绑 127.0.0.1）。";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.hasPrefix ":" cfg.display;
        message = "${namespace}.browseros-headless.display 必须是 :N 形式";
      }
    ];

    systemd.services.xvfb-browseros = {
      description = "Xvfb display for headless BrowserOS Neo";
      startLimitIntervalSec = 0;
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        User = cfg.user;
        Group = config.users.users.${cfg.user}.group;
        RuntimeDirectory = "xvfb-browseros";
        RuntimeDirectoryMode = "0700";
        Environment = [ "XAUTHORITY=/run/xvfb-browseros/Xauthority" ];
        # 上次崩溃可能留下锁文件和套接字；Xvfb 看到锁会直接退出。
        # 这台机器上 :N 只属于本服务，删掉不会碰到别的 X server。
        # "+" 前缀让这条以 root 跑：/tmp 是 sticky，服务用户删不掉上次
        # 以别的用户留下的锁。
        ExecStartPre = [
          "+${pkgs.coreutils}/bin/rm -f /tmp/.X${displayNum}-lock /tmp/.X11-unix/X${displayNum}"
          (lib.escapeShellArgs [
            "${xauthSetup}/bin/xvfb-browseros-xauth"
            "/run/xvfb-browseros/Xauthority"
            cfg.display
          ])
        ];
        ExecStart = lib.escapeShellArgs [
          "${pkgs.xvfb}/bin/Xvfb"
          cfg.display
          "-screen"
          "0"
          cfg.screen
          "-nolisten"
          "tcp"
          "-auth"
          "/run/xvfb-browseros/Xauthority"
          "-noreset"
        ];
        Restart = "always";
        RestartSec = 2;
      };
    };

    systemd.services.browseros-headless = {
      description = "BrowserOS Neo headless browser (BrowserClaw MCP + preview API)";
      startLimitIntervalSec = 0;
      wantedBy = [ "multi-user.target" ];
      wants = [ "xvfb-browseros.service" ];
      after = [
        "xvfb-browseros.service"
        "network.target"
      ];
      serviceConfig = {
        User = cfg.user;
        Group = config.users.users.${cfg.user}.group;
        WorkingDirectory = config.users.users.${cfg.user}.home;
        # 浏览器 profile 里有 cookie/token，别让同机其他用户读到。
        UMask = "0077";
        RuntimeDirectory = "browseros-headless";
        RuntimeDirectoryMode = "0700";
        Environment = [
          "HOME=${config.users.users.${cfg.user}.home}"
          "DISPLAY=${cfg.display}"
          "XAUTHORITY=/run/xvfb-browseros/Xauthority"
          "XDG_RUNTIME_DIR=/run/browseros-headless"
        ];
        ExecStartPre = lib.escapeShellArgs [
          "${portGuard}/bin/browseros-headless-ports"
          "${config.users.users.${cfg.user}.home}/.config/browser-claw/.browseros/config.json"
        ];
        ExecStart = lib.escapeShellArgs (
          [ "${browserPackage}/bin/browseros-neo" ] ++ cfg.extraArgs
        );
        ExecStartPost = "${waitServer}/bin/browseros-headless-wait-server";
        # 用户从 noVNC 关掉窗口也算正常退出，这里仍要拉起来：
        # 它是 DSH 的浏览器后端，不是一次性的桌面应用。
        Restart = "always";
        RestartSec = 5;
        # ExecStartPre 最多等 120s 的 TIME-WAIT，ExecStartPost 再等 30s；
        # 默认的 90s 启动超时会把正在等端口的进程杀掉。
        TimeoutStartSec = 180;
        TimeoutStopSec = 20;
      };
    };

    systemd.services.browseros-vnc = lib.mkIf cfg.vnc.enable {
      description = "x11vnc for headless BrowserOS Neo";
      startLimitIntervalSec = 0;
      wantedBy = [ "multi-user.target" ];
      wants = [ "xvfb-browseros.service" ];
      after = [ "xvfb-browseros.service" ];
      serviceConfig = {
        User = cfg.user;
        Group = config.users.users.${cfg.user}.group;
        Environment = [ "XAUTHORITY=/run/xvfb-browseros/Xauthority" ];
        ExecStart = lib.escapeShellArgs [
          "${pkgs.x11vnc}/bin/x11vnc"
          "-display"
          cfg.display
          "-rfbport"
          (toString cfg.vnc.port)
          "-localhost"
          "-forever"
          "-shared"
          "-nopw"
          "-noxdamage"
        ];
        Restart = "always";
        RestartSec = 5;
      };
    };

    systemd.services.browseros-novnc = lib.mkIf cfg.vnc.enable {
      description = "noVNC for headless BrowserOS Neo";
      startLimitIntervalSec = 0;
      wantedBy = [ "multi-user.target" ];
      wants = [ "browseros-vnc.service" ];
      after = [ "browseros-vnc.service" ];
      # novnc 的启动脚本用 ps 确认 websockify 还活着；systemd 的默认 PATH
      # 里没有 procps，缺了它会报 "ps: command not found" 然后退出。
      path = [ pkgs.procps ];
      serviceConfig = {
        ExecStart = lib.escapeShellArgs [
          "${pkgs.novnc}/bin/novnc"
          "--listen"
          "127.0.0.1:${toString cfg.vnc.webPort}"
          "--vnc"
          "127.0.0.1:${toString cfg.vnc.port}"
          "--file-only"
        ];
        DynamicUser = true;
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
