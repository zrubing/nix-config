{
  config,
  lib,
  pkgs,
  namespace,
  inputs,
  system,
  ...
}:
with lib;
let
  emacsPkg = inputs.emacs-overlay.packages.${system}.emacs-igc;
in
{
  config = mkIf pkgs.stdenv.isLinux {
    home.packages = [ emacsPkg ];
    services.emacs = {
      # runtime 选 neomacs 时只保留 GNU Emacs 包，不启用它的 daemon。
      enable = config.${namespace}.editor.runtime == "gnu";
      package = emacsPkg;
      client = {
        # desktop entry 统一由 modules/home/editor 提供，指向当前 runtime 的 client。
        enable = false;
        arguments = [ " --create-frame" ];
      };
      startWithUserSession = "graphical";
    };

    # 不让 Emacs 连 fcitx 的 XIM：中文输入走 emacs-rime（进程内，跟 XIM 无关）。
    #
    # 起因：lucid + CAIRO 的构建里，切系统输入法会触发一次带 preedit 的重绘，
    # 而 ftcrfont_encode_char -> cairo_scaled_font_text_to_glyphs 这条路径会
    # SIGSEGV（2026-12-07 14:03:30 与 2026-12-04 16:52 各崩了一次 daemon，栈顶
    # 都是 ftcrfont_encode_char；这是 cairo + GC 的历史雷区，见 debbugs #20890 /
    # #42943）。XIM 是这条路径的主要触发源，去掉它代价为零。
    #
    # XMODIFIERS=@im=none 是 Xlib 层面的“没有输入法”，只想给 daemon 设：其它
    # 程序的 fcitx 不受影响。直接在 shell 里另起的 emacs 仍会用会话里的
    # @im=fcitx。
    # 只有启用 GNU Emacs daemon 时才写这个 override；否则 services.emacs.enable=false
    # 时仍会生成一个只有 Environment、没有 ExecStart 的坏 emacs.service，卡死
    # Home Manager 激活（systemd 报 bad-setting，switch 返回 status 4）。
    systemd.user.services.emacs = mkIf (config.${namespace}.editor.runtime == "gnu") {
      Service.Environment = [ "XMODIFIERS=@im=none" ];
    };
  };
}
