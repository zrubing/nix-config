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

    # 裸 `emacsclient'（shell 别名 e/et、dsh-file-open、脚本里写死的 emacsclient）
    # 默认只找 $XDG_RUNTIME_DIR/emacs/server；Neomacs daemon 的 socket 叫
    # `neomacs'（modules/home/neomacs 的 --fg-daemon=neomacs），runtime 切过去后
    # 这些调用一律 "can't find socket"。EMACS_SOCKET_NAME 是 emacsclient 自己的
    # 选 socket 变量，但三条环境通道各管一段，缺一不可：
    #   bashrcExtra                 -- 终端里的交互式非登录 bash 只读 ~/.bashrc，
    #                                  不读 hm-session-vars.sh（ghostty 启的就是它），
    #                                  新终端不改 .bashrc 拿不到新变量；
    #   sessionVariables            -- 登录 shell 与会话继承（写 hm-session-vars.sh）；
    #   systemd.user.sessionVariables -- user 单元（dsh-file-open 作为 BROWSER 跑在
    #                                  dsh-web 服务里，那套环境无 DISPLAY/tty）。
    # 切回 gnu 时三处一起消失，仍走默认 server socket。
    programs.bash.bashrcExtra = lib.mkAfter (
      lib.optionalString (cfg.runtime == "neomacs") "export EMACS_SOCKET_NAME=neomacs\n"
    );

    home.sessionVariables = {
      EDITOR = "${client}/bin/ec";
    } // lib.optionalAttrs (cfg.runtime == "neomacs") {
      EMACS_SOCKET_NAME = "neomacs";
    };

    systemd.user.sessionVariables = lib.optionalAttrs (cfg.runtime == "neomacs") {
      EMACS_SOCKET_NAME = "neomacs";
    };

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
