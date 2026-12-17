{
  config,
  lib,
  pkgs,
  namespace,
  inputs,
  system,
  ...
}:
let
  cfg = config.${namespace}.neomacs;

  neomacs = inputs.neomacs.packages.${system}.default;

  # Doom 自行选择与当前 Emacs 版本匹配的 profile 和 straight 构建目录。
  # 缺少 profile 时用 EMACS=$HOME/.nix-profile/bin/neomacs doom sync 生成。
  doomDir = "${config.xdg.configHome}/emacs.doom";
  shimDir = "${config.xdg.configHome}/neomacs";

  launcher = pkgs.writeShellScriptBin "neomacs" ''
    export NEOMACS_FONT_SIZE=${toString cfg.font-size}
    exec ${neomacs}/bin/neomacs --init-directory=${doomDir} -l ${shimDir}/init.el "$@"
  '';

  # 不加载任何配置，用来对照排查是 Neomacs 本身还是 Doom 配置的问题。
  vanilla = pkgs.writeShellScriptBin "neomacs-vanilla" ''
    exec ${neomacs}/bin/neomacs -Q "$@"
  '';
in
{
  options.${namespace}.neomacs = {
    enable = lib.mkEnableOption "Neomacs (GPU/Rust Emacs fork) driving the Doom config";

    font-size = lib.mkOption {
      type = lib.types.int;
      default = 14;
      description = ''
        Neomacs 侧的逻辑字号（px）。Neomacs 在 Wayland 1.75 下会把逻辑字号
        乘 1.75；GNU Emacs（XWayland）的有效缩放约 1.3，所以 GNU 的 24px
        对应 Neomacs 的约 18px。按实际观感调整。
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [
      launcher
      vanilla
    ];

    xdg.configFile."neomacs/init.el".source = ./init.el;

    # 包自带的 desktop 文件指向 nix store 里的未包装二进制，会用默认 init 启动；
    # 这里覆盖成带 --init-directory/-l 的启动器。
    xdg.desktopEntries.neomacs = {
      name = "Neomacs";
      comment = "GPU-accelerated Emacs (Rust fork) with Doom config";
      exec = "${launcher}/bin/neomacs %F";
      terminal = false;
      categories = [
        "Development"
        "TextEditor"
      ];
      mimeType = [ "text/plain" ];
    };

    # runtime 选 neomacs 时启用 daemon；GNU 的 services.emacs 同时被禁用。
    # socket 是 /run/user/$UID/emacs/neomacs，和 GNU 的 .../emacs/server 不冲突。
    systemd.user.services.neomacs = lib.mkIf (config.${namespace}.editor.runtime == "neomacs") {
      Unit = {
        Description = "Neomacs daemon";
        PartOf = [ "graphical-session.target" ];
        After = [ "graphical-session.target" ];
      };
      Service = {
        ExecStart = "${launcher}/bin/neomacs --fg-daemon=neomacs";
        Restart = "on-failure";
        RestartSec = 2;
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };
  };
}
