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
        ExecStart = lib.escapeShellArgs (
          [ "${browserPackage}/bin/browseros-neo" ] ++ cfg.extraArgs
        );
        # 用户从 noVNC 关掉窗口也算正常退出，这里仍要拉起来：
        # 它是 DSH 的浏览器后端，不是一次性的桌面应用。
        Restart = "always";
        RestartSec = 5;
        TimeoutStopSec = 20;
      };
    };

    systemd.services.browseros-vnc = lib.mkIf cfg.vnc.enable {
      description = "x11vnc for headless BrowserOS Neo";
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
