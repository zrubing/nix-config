{
  lib,
  config,
  pkgs,
  namespace,
  inputs,
  ...
}:

let
  cfg = config.${namespace}.modules.fcitx5;
in
{

  options.${namespace}.modules.fcitx5 = {
    enable = lib.mkEnableOption "fcitx5";
  };

  config = lib.mkIf cfg.enable {

    # fcitx5 只在进程构造时建立一次 X11 连接（xcbmodule.cpp 的 XCBModule 构造函数
    # 调用 openConnection），Xwayland 换进程后它不会自行重连 —— 于是 X11 应用就永久
    # 失去输入法。而且"事后重连"救不回来：已经建立的输入上下文绑死在旧的 X11 UI 上，
    # 2026-09-29 实测 `fcitx5-remote -x` 重连成功后（日志有 Created classicui for x11
    # display::0）微信依旧弹不出候选窗，重启 fcitx5 才立刻恢复。
    # 所以让 fcitx5 的生命周期跟随 Xwayland：After 保证启动顺序，PartOf 保证
    # xwayland-satellite 重启时（每次 switch 改到该单元、或它崩溃重启）fcitx5 一起重启。
    # 用 Wants 而不是 Requires：fcitx5 还要服务 Wayland 应用，不该被 Xwayland 拖死。
    systemd.user.services.fcitx5-daemon = {
      Unit = {
        After = lib.mkAfter [ "xwayland-satellite.service" ];
        Wants = [ "xwayland-satellite.service" ];
        PartOf = [ "xwayland-satellite.service" ];
      };
      Install.WantedBy = lib.mkForce [ "graphical-session.target" ];
      Service = {
        Environment = [ "DISPLAY=:0" ];
        # on-failure misses clean exits (fcitx5 exits with status 0 when its
        # dbus/wayland frontend wedges), leaving the bus name free for a
        # dbus-activated rogue instance. Restart unconditionally instead.
        Restart = lib.mkForce "always";
        RestartSec = "2";
        # Kill rogue instances so the managed one can claim org.fcitx.Fcitx5.
        # On NixOS the running process has comm '.fcitx5-wrapped' while its
        # cmdline still reads 'fcitx5 ...', so neither 'pkill -x fcitx5' nor
        # 'pkill -f fcitx5-wrapped' can catch it. Match the real comm.
        # '-' ignores failure when nothing is running.
        ExecStartPre = "-${pkgs.procps}/bin/pkill -x .fcitx5-wrapped";
      };
    };



    xdg = {
      configFile = {
        # Create a disabled autostart desktop file which takes precedence of
        # /etc/profiles/per-user/meowking/etc/xdg/autostart/org.fcitx.Fcitx5.desktop
        # which is created by fcitx5 package:
        # https://github.com/NixOS/nixpkgs/blob/nixos-unstable/pkgs/tools/inputmethods/fcitx5/with-addons.nix
        "autostart/org.fcitx.Fcitx5.desktop".text = ''
          [Desktop Entry]
          Name=Fcitx 5
          Hidden=true
        '';

        # Redirect dbus activation to the systemd unit, so a rogue instance
        # can never be spawned outside of systemd management.

        # Make Fcitx5 work on XWayland (e.g. wechat)
        # Niri used xwayland-satellite doesn't support IME yet.
        # https://github.com/Supreeeme/xwayland-satellite/issues/92#issuecomment-2881949607
        # [XIM] 组头不能省：fcitx5 的 ini 解析器遇到组头之前的键会挂到配置根
        # （iniparser.cpp: readFromIni 里 currentGroup 为空时走 config.get(name)），
        # 而 xim 插件读的是 XIM/UseOnTheSpot，少了组头这行会被静默丢弃。
        "fcitx5/conf/xim.conf".text = ''
          [XIM]
          UseOnTheSpot=True
        '';

        # fcitx5 主配置。热键由 nix 固定，不用 configtool 改 —— 原因是这几个键
        # 必须成套出现，单独在 GUI 里改很容易只改一半：
        #
        #   TriggerKeys    只留一个可手动触发的应急组合（Ctrl+Alt+Shift+F12），
        #                  日常中英切换不用它，走 rime 的 Shift（见 modules/home/rime 的
        #                  rime_ice_custom）。
        #   AltTriggerKeys 必须为空。它默认是 Shift_L（按住 Shift 临时切英文），
        #                  会和 rime 的 Shift 抢同一个键。
        #   ActiveByDefault=True：IME 启动即 active，且永不进入 inactive，
        #                  保证 XIM 客户端（微信）一直转发按键。
        "fcitx5/config" = {
          force = true;
          text = ''
            [Hotkey]
            EnumerateWithTriggerKeys=True
            EnumerateForwardKeys=
            EnumerateBackwardKeys=
            EnumerateSkipFirst=False
            ModifierOnlyKeyTimeout=250

            [Hotkey/TriggerKeys]
            0=Control+Alt+Shift+F12
            1=Zenkaku_Hankaku
            2=Hangul

            [Hotkey/AltTriggerKeys]

            [Hotkey/EnumerateGroupForwardKeys]
            0=Super+space

            [Hotkey/EnumerateGroupBackwardKeys]
            0=Shift+Super+space

            [Hotkey/ActivateKeys]
            0=Hangul_Hanja

            [Hotkey/DeactivateKeys]
            0=Hangul_Romaja

            [Hotkey/PrevPage]
            0=Up

            [Hotkey/NextPage]
            0=Down

            [Hotkey/PrevCandidate]
            0=Shift+Tab

            [Hotkey/NextCandidate]
            0=Tab

            [Hotkey/TogglePreedit]
            0=Control+Alt+P

            [Behavior]
            ActiveByDefault=True
            resetStateWhenFocusIn=No
            ShareInputState=No
            PreeditEnabledByDefault=True
            ShowInputMethodInformation=True
            showInputMethodInformationWhenFocusIn=False
            CompactInputMethodInformation=True
            ShowFirstInputMethodInformation=True
            DefaultPageSize=5
            OverrideXkbOption=False
            CustomXkbOption=
            EnabledAddons=
            DisabledAddons=
            PreloadInputMethod=True
            AllowInputMethodForPassword=False
            ShowPreeditForPassword=False
            AutoSavePeriod=30
          '';
        };

      };

      dataFile = {
        # Redirect dbus activation to the systemd unit, so a rogue instance
        # can never be spawned outside of systemd management.
        # Overrides the file shipped in /etc/profiles/per-user/*/share/dbus-1/services.
        "dbus-1/services/org.fcitx.Fcitx5.service".text = ''
          [D-BUS Service]
          Name=org.fcitx.Fcitx5
          Exec=${config.i18n.inputMethod.package}/bin/fcitx5
          SystemdService=fcitx5-daemon.service
        '';
      };
    };

    home.sessionVariables = {
      GLFW_IM_MODULE = lib.mkForce "ibus"; # IME support in kitty and fuzzel
      XMODIFIERS = "@im=fcitx";
      GTK_IM_MODULE = lib.mkForce "";
      QT_IM_MODULE = lib.mkForce "";

    }
    //
      # Only KDE needs the legacy toolkit variables (kimpanel). On niri they
      # make apps bypass the compositor text-input protocol and cause
      # 'Toolkit specific environment variable detected' warnings.
      lib.optionalAttrs config.${namespace}.desktop.kde.enable {
        GTK_IM_MODULE = lib.mkForce "fcitx";
        QT_IM_MODULE = lib.mkForce "fcitx";
      };

    i18n.inputMethod = {
      type = "fcitx5";
      enable = true;
      fcitx5.addons = with pkgs; [
        # for flypy chinese input method
        fcitx5-rime
        # needed enable rime using configtool after installed
        qt6Packages.fcitx5-chinese-addons
        qt6Packages.fcitx5-configtool
        # fcitx5-mozc    # japanese input method
        fcitx5-gtk # gtk im module
        qt6Packages.fcitx5-skk-qt
      ];
    };

  };
}
