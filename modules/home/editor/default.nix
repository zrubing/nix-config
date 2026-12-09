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
  cfg = config.${namespace}.editor;

  emacsPkg = inputs.emacs-overlay.packages.${system}.emacs-igc;
  neomacsPkg = inputs.neomacs.packages.${system}.default;

  # 统一客户端入口：Mod+X、$EDITOR、desktop entry 都指向它。
  # 具体连哪个 daemon 由 build 时的 runtime 决定，rebuild 即切换。
  client = pkgs.writeShellScriptBin "ec" (
    if cfg.runtime == "neomacs" then
      ''
        # daemon 没起时先拉起来；neomacsclient 自己不会 daemonize。
        ${pkgs.systemd}/bin/systemctl --user start neomacs.service 2>/dev/null || true
        exec ${neomacsPkg}/bin/neomacsclient -s neomacs -a "" --create-frame "$@"
      ''
    else
      ''
        exec ${emacsPkg}/bin/emacsclient --create-frame -a "" "$@"
      ''
  );
in
{
  options.${namespace}.editor = {
    runtime = lib.mkOption {
      type = lib.types.enum [
        "gnu"
        "neomacs"
      ];
      default = "gnu";
      description = ''
        Which editor daemon Mod+X / $EDITOR / the emacsclient desktop entry use.
        "gnu" runs services.emacs; "neomacs" runs the Neomacs daemon.
        Switching requires a rebuild.
      '';
    };

    client = lib.mkOption {
      type = lib.types.str;
      default = "emacsclient";
      description = "Absolute path to the editor client wrapper (set by this module).";
    };
  };

  config = lib.mkIf config.${namespace}.emacs.enable {
    home.packages = [ client ];

    ${namespace}.editor.client = "${client}/bin/ec";

    home.sessionVariables.EDITOR = "${client}/bin/ec";

    # 覆盖 services.emacs.client 生成的同名 entry（那边已禁用），保证
    # fuzzel/桌面菜单启动的也是当前 runtime 的 client。
    xdg.desktopEntries.emacsclient = {
      name = "Emacs";
      comment = "Edit files in the running editor daemon";
      exec = "${client}/bin/ec %F";
      terminal = false;
      categories = [
        "Development"
        "TextEditor"
      ];
      mimeType = [ "text/plain" ];
    };
  };
}
