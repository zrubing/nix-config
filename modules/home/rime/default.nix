{
  config,
  lib,
  pkgs,
  namespace,
  ...
}:
let
  cfg = config.${namespace}.modules.rime;
  hm = config.lib;

  default = ''
    patch:
      schema_list:
        - schema: rime_ice
  '';

  rime_ice_custom = ''

    patch:
      traditionalize/opencc_config: s2hk.json
      # 中英切换只走 rime 的 Shift。不要给 fcitx5 配 IME 开关热键：
      #
      #   1. 微信是 XIM 客户端，按键由它转发给 fcitx5。fcitx5 的 IME 一旦
      #      进入 inactive，微信就停止转发，任何切换热键都送不到 fcitx5 ——
      #      死锁，只能重启 fcitx5 解开。
      #   2. Ctrl+Shift 是 modifier-only 组合，还需要 fcitx5 在 X11 上 grab
      #      键盘；XIM + Xwayland 下 grab 状态也会卡住。
      #
      # Shift 切换发生在 rime 内部，IME 始终保持 active，微信始终转发按键，
      # 不涉及 grab，也没有第二套状态机。CapsLock / Ctrl 不参与切换，避免
      # 打大写或按组合键时被意外切到英文。
      ascii_composer:
        good_old_caps_lock: false
        switch_key:
          Shift_L: commit_code
          Shift_R: commit_code
          Control_L: noop
          Control_R: noop
          Caps_Lock: noop
          Eisu_toggle: noop
      grammar:
        language: amz-v2n3m1-zh-hans
        collocation_max_length: 8         #命中的最长词组
        collocation_min_length: 3         #命中的最短词组，搭配词频健全的词库时候应当最小值设为3避开2字高频词
        collocation_penalty: -10           #默认-12 对常见搭配词组施加的惩罚值。较高的负值会降低这些搭配被选中的概率，防止过于频繁地出现某些固定搭配。
        non_collocation_penalty: -17      #默认-12 对非搭配词组施加的惩罚值。较高的负值会降低非搭配词组被选中的概率，避免不合逻辑或不常见的词组组合。
        weak_collocation_penalty: -24     #默认-24 对弱搭配词组施加的惩罚值。保持默认值通常是为了有效过滤掉不太常见但仍然合理的词组组合。
        rear_penalty: -18                 #默认-18 对词组中后续词语的位置施加的惩罚值。较高的负值会降低某些词语在句子后部出现的概率，防止句子结构不自然。

      translator/contextual_suggestions: false
      translator/max_homophones: 5
      translator/max_homographs: 5



  '';

  # ~/.doom.d/rime.el 里写死的两个路径。保持稳定，内容用软链指向 store，
  # 取代旧配置每次激活 rsync 一份副本的做法。
  emacs-librime = "${config.xdg.dataHome}/emacs/librime";
  emacs-rime-data = "${config.xdg.dataHome}/rime-data/share/rime-data";
  oldCopies = lib.escapeShellArgs [
    emacs-librime
    emacs-rime-data
  ];
in
{
  options.${namespace}.modules.rime = {
    enable = lib.mkEnableOption "rime 输入方案与数据（fcitx5-rime 与 emacs-rime 共用）";
  };

  config = lib.mkIf cfg.enable {
    # 旧配置用 rsync 把 librime / rime-ice 复制到这两个路径。HM 的 home.file
    # 软链盖不住已存在的真实目录（linkGeneration 对目录直接 bail），所以迁移时
    # 先删一次；这两份内容全部来自 store，可重建。软链建立后这个分支不再命中。
    home.activation.rimeMigrateCopies = hm.dag.entryBefore [ "linkGeneration" ] ''
      for dir in ${oldCopies}; do
        if [ -d "$dir" ] && [ ! -L "$dir" ]; then
          run rm -rf "$dir"
        fi
      done
    '';

    xdg.dataFile = {
      # emacs-rime 的 librime（带 lua / octagram 插件）。运行期 librime-emacs.so
      # 的 RUNPATH 已经指向同一个 store 路径，这里主要是给 rime-compile-module
      # 用的头文件和库。
      "emacs/librime" = {
        source = pkgs.librime;
        force = true;
      };

      # 两个前端共用的 shared_data_dir：rime-ice + 万相 LTS 语法模型
      # （见 overlays/rime）。librime 先查 user_data_dir，再回退到这里，
      # 所以 .gram 只需要存一份。
      "rime-data/share/rime-data" = {
        source = "${pkgs.rime-data-wanxiang}/share/rime-data";
        force = true;
      };

      # fcitx5-rime 的 user_data_dir。只放补丁层，build/userdb/sync 由各前端
      # 自己维护。
      "fcitx5/rime/default.custom.yaml".text = default;
      "fcitx5/rime/rime_ice.custom.yaml".text = rime_ice_custom;
    };

    # emacs-rime 的 user_data_dir（~/.doom.d/rime.el 的 rime-user-data-dir）。
    # 与 fcitx5 用同一份补丁文本，但 userdb 分开：两个进程同时写同一个
    # userdb 不安全，词频学习也各记各的。
    xdg.configFile = {
      "rime/default.custom.yaml".text = default;
      "rime/rime_ice.custom.yaml".text = rime_ice_custom;
    };
  };
}
