{ config, lib, namespace, pkgs, ... }:
let
  cfg = config.${namespace}.greetd;

  desktopsDir = config.services.displayManager.sessionData.desktops;
  desktopSessions =
    lib.concatMapStringsSep ":" (dir: "${desktopsDir}/share/${dir}") [
      "wayland-sessions"
      "xsessions"
    ];
in {
  options.${namespace}.greetd = with lib; {
    enable = mkEnableOption "Use Wayland desktop";
  };

  config = lib.mkIf cfg.enable {
    # home.${namespace}.linux.desktop.displayServer = "wayland";

    services.greetd = {
      enable = true;
      settings = {
        default_session = {
          user = "${config.${namespace}.user.name}";
          command =
            "${pkgs.tuigreet}/bin/tuigreet --time --sessions ${desktopSessions}";
        };
      };
    };

    # PAM 给 swaylock 用：wayle 那台没有 shell 自带锁屏；noctalia 走的是
    # /etc/pam.d/login（NixOS 默认生成），不需要额外服务。
    security.pam.services.swaylock = { };
  };
}
