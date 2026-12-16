{
  pkgs,
  config,
  lib,
  inputs,
  namespace,
  ...
}:
with lib;
with lib.${namespace};
let
  cfg = config.${namespace}.restic;
  homedir = "/home/jojo";
  mysecrets = inputs.mysecrets;
  rcloneConfigFile = "/run/agenix/rclone.conf";
  passwordFile = "/run/agenix/restic-password";
in
{
  options.${namespace}.restic = with types; {
    enable = mkBoolOpt false "Enable restic backup support";
    passwordStore.enable = mkBoolOpt false "Backup ~/.local/share/password-store (enable on one host only)";
    orgRoam.enable = mkBoolOpt false "Backup ~/org-roam-dir (enable on one host only)";
    hermesMemory.enable = mkBoolOpt false "Backup Hermes memory (~/.hermes/dreaming + ~/.hermes/memories)";
  };

  config = mkIf cfg.enable {

    environment.systemPackages = with pkgs; [
      rclone
      restic
    ];

    # restic 服务以 root 运行，需要 root 可读的 rclone.conf 和 restic-password。
    # zen14 由 modules.secrets.desktop 提供；其它开启了 restic 的主机在这里声明，
    # 复用 mysecrets 里同一份 age 密文，路径仍保持 /run/agenix/...。
    age.secrets = mkIf (!config.modules.secrets.desktop.enable) {
      "rclone.conf" = {
        file = "${mysecrets}/rclone.conf.age";
        mode = "0500";
        owner = "root";
      };
      "restic-password" = {
        file = "${mysecrets}/restic-password.age";
        mode = "0500";
        owner = "root";
      };
    };

    services.restic.backups =
      lib.optionalAttrs cfg.passwordStore.enable {
        password-store = {
          paths = [ "${homedir}/.local/share/password-store" ];
          repository = "rclone:ali:password-store/";
          initialize = true;
          inherit rcloneConfigFile passwordFile;
        };
      }
      // lib.optionalAttrs cfg.orgRoam.enable {
        org-roam-dir = {
          paths = [ "${homedir}/org-roam-dir" ];
          repository = "rclone:ali:org-roam-backup/";
          initialize = true;
          inherit rcloneConfigFile passwordFile;
        };
      }
      // lib.optionalAttrs cfg.hermesMemory.enable {
        hermes-memory = {
          # dreaming 的 index/notes/wiki/transcripts/dream 状态 + 旧内置记忆。
          paths = [
            "${homedir}/.hermes/dreaming"
            "${homedir}/.hermes/memories"
          ];
          repository = "rclone:ali:hermes-memory-backup/";
          initialize = true;
          inherit rcloneConfigFile passwordFile;
        };
      };
  };

}
