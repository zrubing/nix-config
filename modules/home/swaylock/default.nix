{ pkgs, ... }:
{
  # 独立锁屏器。shell 自带锁屏的会话（jojo/noctalia）不再用它锁屏，
  # 但保留安装：wayle 那台没有锁屏实现，且它也是锁面崩掉后的应急接管。
  # 锁屏命令本身由 internal.desktop.lockCommand 决定，不在这里写。
  programs.swaylock = {
    enable = true;
    package = pkgs.swaylock-effects;
    settings = {
      daemonize = true;

      screenshots = true;

      clock = true;
      indicator = true;
      indicator-radius = 100;
      indicator-thickness = 7;
      effect-blur = "7x5";
      effect-vignette = "0.5:0.5";

      timestr = "%H:%M:%S";
      datestr = "%Y/%m/%d";

      grace = 2;
      #

    };
  };
}
