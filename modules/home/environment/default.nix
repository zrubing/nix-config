{
  config,
  namespace,
  ...
}:
let
  username = config.snowfallorg.user.name;

in
{

  config = {

    home.sessionVariables = {

      # used by browser for wireshark
      SSLKEYLOGFILE = "/home/${username}/.ssl-key.log";

      # Force apps to use wayland
      NIXOS_OZONE_WL = 1;

      # 统一走 internal.editor.runtime 选中的 client（ec 包装器已带
      # --create-frame 与 -a '' 兜底）。
      SUDO_EDITOR = config.${namespace}.editor.client;

      # kubectl edit 默认编辑器：走 ec 包装器（绝对路径，非交互子 shell 也能找到）。
      KUBE_EDITOR = config.${namespace}.editor.client;

      # Rust / Cargo
      CARGO_HOME = "/home/${username}/.cargo";
      RUSTUP_HOME = "/home/${username}/.rustup";
      RUSTUP_DIST_SERVER = "https://rsproxy.cn";
      RUSTUP_UPDATE_ROOT = "https://rsproxy.cn/rustup";
      CARGO_REGISTRIES_CRATES_IO_PROTOCOL = "sparse";
      CARGO_NET_GIT_FETCH_WITH_CLI = "true";
    };

    home.sessionPath = [ "/home/${username}/.cargo/bin" ];

    xdg.configFile."cargo/config.toml".text = ''
      [source.crates-io]
      replace-with = "rsproxy-sparse"

      [source.rsproxy-sparse]
      registry = "sparse+https://rsproxy.cn/index/"

      [registries.rsproxy]
      index = "sparse+https://rsproxy.cn/index/"

      [net]
      git-fetch-with-cli = true
    '';

  };

}
