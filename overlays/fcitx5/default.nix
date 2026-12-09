# Snowfall Lib provides access to additional information via a primary argument of
# your overlay.
{
  ...
}:

final: prev: {
  # rime 的数据集（rime-ice + 万相语法模型）由 overlays/rime 统一提供，
  # 与 emacs-rime 共用同一份 shared_data_dir。
  fcitx5-rime = prev.fcitx5-rime.override {
    rimeDataPkgs = [ final.rime-data-wanxiang ];
  };

  # # 小鹤音形配置，配置来自 flypy.com 官方网盘的鼠须管配置压缩包「小鹤音形“鼠须管”for macOS.zip」
  # # 我仅修改了 default.yaml 文件，将其中的半角括号改为了直角括号「 与 」。
  # rime-data = ./rime-data-flypy;
  # # used by macOS Squirrel
  # flypy-squirrel = ./rime-data-flypy;
}
