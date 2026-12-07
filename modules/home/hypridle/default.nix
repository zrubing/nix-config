{
  config,
  lib,
  pkgs,
  namespace,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.hypridle;

  # 唯一来源：默认是 swaylock，shell 自带锁屏时由那个模块覆盖
  # （见 modules/home/niri 的 internal.desktop.lockCommand）。
  lockCmd = config.${namespace}.desktop.lockCommand;
  # niri 关闭显示器命令
  powerOffMonitors = "${pkgs.niri}/bin/niri msg action power-off-monitors";
in
{
  options.${namespace}.hypridle = with types; {
    enable = mkBoolOpt false "Enable hypridle";

    # 电池模式下的超时设置
    battery = {
      lockTime = mkOpt types.int 300 "Seconds before lock on battery";
      dpmsTime = mkOpt types.int 180 "Seconds before dpms off on battery";
      suspendTime = mkOpt types.int 600 "Seconds before suspend on battery";
    };

    # 插电模式下的超时设置
    ac = {
      lockTime = mkOpt types.int 600 "Seconds before lock on AC";
      dpmsTime = mkOpt types.int 300 "Seconds before dpms off on AC";
      suspendTime = mkOpt types.int 0 "Seconds before suspend on AC (0 = disabled)";
    };
  };

  config = mkIf cfg.enable {
    home.packages = with pkgs; [
      hypridle
    ];

    xdg.configFile."hypr/hypridle.conf".text = ''
      general {
          lock_cmd = ${lockCmd}
          before_sleep_cmd = ${lockCmd}
          # 不设 after_sleep_cmd：原来每次唤醒都立刻 power-off-monitors，
          # 结果唤醒后屏幕是黑的，得先盲按一个键才亮——那一秒里打字看不见反馈，
          # 很容易重按/漏字符，密码就错了。锁屏本身已经挡住了内容。
          ignore_dbus_inhibit = false
      }

      # 插电模式 (AC)
      listener {
          # 检测是否插电，如果插电则设置较长的超时
          timeout = ${toString cfg.ac.dpmsTime}
          on-timeout = if grep -q "discharging" /sys/class/power_supply/BAT*/status 2>/dev/null; then exit; fi; ${powerOffMonitors}
      }

      listener {
          timeout = ${toString cfg.ac.lockTime}
          on-timeout = if grep -q "discharging" /sys/class/power_supply/BAT*/status 2>/dev/null; then exit; fi; ${lockCmd}
      }

      # 电池模式
      listener {
          timeout = ${toString cfg.battery.dpmsTime}
          on-timeout = if grep -q "discharging" /sys/class/power_supply/BAT*/status 2>/dev/null; then ${powerOffMonitors}; fi
      }

      listener {
          timeout = ${toString cfg.battery.lockTime}
          on-timeout = if grep -q "discharging" /sys/class/power_supply/BAT*/status 2>/dev/null; then ${lockCmd}; fi
      }

      # 先挂起，并由 systemd 在 HibernateDelaySec 后休眠到磁盘（仅电池模式）。
      listener {
          timeout = ${toString cfg.battery.suspendTime}
          on-timeout = if grep -q "discharging" /sys/class/power_supply/BAT*/status 2>/dev/null; then systemctl suspend-then-hibernate; fi
      }
    '';

    # systemd 服务
    systemd.user.services.hypridle = {
      Unit = {
        Description = "Hypridle idle daemon";
        After = [ "graphical-session.target" ];
        PartOf = [ "graphical-session.target" ];
      };
      Service = {
        ExecStart = "${pkgs.hypridle}/bin/hypridle";
        Restart = "on-failure";
        RestartSec = "5";
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };
  };
}
