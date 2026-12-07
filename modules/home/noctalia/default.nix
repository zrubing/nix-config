{
  config,
  pkgs,
  inputs,
  namespace,
  lib,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.noctalia;

  # 版本跟 flake 输入的 noctalia-shell（nightly，cachix 有二进制）。
  # 不用 nixpkgs 的 pkgs.noctalia：那是另一个版本线，和下面的配置键对不上。
  noctaliaPkg = inputs.noctalia.packages.${pkgs.stdenv.hostPlatform.system}.default;

  # 锁屏时钟：v5 把 v4 锁屏上的日期/时间挪进了 lockscreen widget，
  # 每个 widget 的 cx/cy 是**该输出上的逻辑像素**（docs/user/desktop/widgets），
  # 所以按 internal.desktop.outputs 推导，不写死每块屏的坐标。
  lockClockWidgets = lib.mapAttrs' (
    name: output:
    lib.nameValuePair "clock_${name}" {
      type = "clock";
      output = name;
      cx = output.mode.width / output.scale / 2.0;
      cy = output.mode.height / output.scale * 0.15;
      settings.format = "{:%H:%M}";
    }
  ) config.${namespace}.desktop.outputs;
in
{
  options.${namespace}.noctalia = with types; {
    enable = mkBoolOpt false "Enable noctalia shell";
  };

  config = mkIf cfg.enable {
    # 锁屏命令的唯一来源在 modules/home/niri（internal.desktop.lockCommand），
    # idle 守护从那里取。这里把它换成 shell 自己的 IPC：hypridle 不会再拿
    # swaylock 去抢同一个 ext-session-lock 锁面。
    ${namespace}.desktop.lockCommand = "${lib.getExe noctaliaPkg} msg session lock";

    # niri 配置（输出 / 工作区 / 窗口规则 / keybind）的唯一来源在
    # modules/home/niri；这个模块只负责 shell 进程和它自己的 bar 配置。
    #
    # 用 systemd 用户单元而不是 niri 的 spawn-at-startup：崩溃能被 Restart 拉回，
    # 也不会被会话里某个进程组的退出带走（手工后台启动就会被带走）。
    systemd.user.services.noctalia = {
      Unit = {
        Description = "Noctalia Wayland shell";
        BindsTo = [ "graphical-session.target" ];
        PartOf = [ "graphical-session.target" ];
        After = [ "graphical-session.target" ];
        Requisite = [ "graphical-session.target" ];
      };

      Install.WantedBy = [ "graphical-session.target" ];

      Service = {
        ExecStart = lib.getExe noctaliaPkg;
        Restart = "on-failure";
        RestartSec = 2;
        StandardOutput = "journal";
        StandardError = "journal";
        Environment = [ "DISPLAY=:0" ];
      };
    };

    programs.noctalia = {
      enable = true;
      package = noctaliaPkg;

      # 单元由上面这个定义，不用模块自带的（它依赖 wayland.systemd.target）。
      systemd.enable = false;

      settings = {
        accessibility.ui_scale = 1.0;

        shell = {
          font_family = "sans-serif";
          time_format = "{:%H:%M}";
          # 剪贴板归 modules/home/clipboard（cliphist + fuzzel），
          # 不在这里再挂一套历史。
          clipboard_enabled = false;
        };

        theme = {
          mode = "dark";
          source = "builtin";
          builtin = "Noctalia";
        };

        # 壁纸归 modules/home/swaybg（systemd 用户服务），noctalia 不接管。
        wallpaper.enabled = false;

        # 锁屏归 noctalia 自己（v5 的 ext-session-lock 实现）：
        #   - 认证走 PAM 的 login 服务，NixOS 默认就有，不需要额外 pam.service；
        #   - 它自己监听 logind 的 Session.Lock，所以 loginctl lock-session
        #     （Mod+Alt+L）不用改就能锁；
        #   - blurred_desktop 用 wlr-screencopy 截当前桌面当背景，等价于
        #     swaylock-effects 的 screenshots；niri 26.04 实现了该协议。
        lockscreen = {
          enabled = true;
          grace_period_seconds = 2;
          blurred_desktop = true;
          # 空列表 = 不做入场动画，和原来一样瞬间锁上。
          transition = [ ];
        };

        lockscreen_widgets = {
          enabled = true;
          widget = lockClockWidgets;
        };

        bar.main = {
          position = "top";
          thickness = 34;
          background_opacity = 1.0;
          radius = 12;
          margin_ends = 180;
          margin_edge = 10;
          padding = 14;
          widget_spacing = 6;
          scale = 1.0;
          capsule = false;
          shadow = true;

          start = [
            "launcher"
            "workspaces"
          ];
          center = [ "clock" ];
          end = [
            "network"
            "bluetooth"
            "volume"
            "battery"
            "notifications"
            "tray"
            "control-center"
          ];
        };

        # 通知守护：替掉 wayle 的。[notification] 没有"正文行数"选项——
        # toast 固定 3 行正文（源码 kToastMaxBodyLines），完整正文在通知中心
        # 的卡片里，点一下展开到底。
        notification = {
          enable_daemon = true;
          show_app_name = true;
          show_actions = true;
          layer = "top";
          scale = 1.0;
          offset_x = 20;
          offset_y = 8;
        };
      };
    };
  };
}
