{ inputs, lib, config, pkgs, ... }:
let
  isNixOS = config ? systemd;

  # cargo-nix-plugin 曾在这里全局注入（nix.settings.plugin-files），给 nix 进程加
  # primop builtins.resolveCargoWorkspace，供 Rust 包做 crate 级构建。
  #
  # 2026-10 移除，原因：plugin-files 是全局状态，它假设「机器上所有 nix 都和插件
  # 同版本」。实际上 clan-cli 自带 nix 2.31.5、nixpkgs 的 nix 是 2.34.9、系统 nix
  # 是 2.35.3，任何外来 nix 读到这份配置都会 dlopen 失败，报
  #   undefined symbol _ZTVN3nix9EvalErrorE
  # 而且此时所有 nix 命令都不可用，很难定位。
  #
  # 另外本仓库已经没有消费方了（cliphist-gui 已改回 rustPlatform.buildRustPackage）。
  # 若将来要用，按上游作者的方式「插件与 nix 成对」提供，不要全局写：
  #   nix build .#myPackage --option plugin-files <plugin>/lib/nix/plugins
  # 组织内两个仓库目前都没有消费方：nix-config-vps 的 tuic 也已改用上游 release
  # 二进制，那边的 cargo-nix-plugin 打包链路一并删除了。
in
{
  nix = {
    extraOptions = ''
      trusted-users = root jojo

      extra-substituters = https://devenv.cachix.org https://noctalia.cachix.org
      extra-trusted-public-keys = devenv.cachix.org-1:w1cLUi8dv3hnoSPGAuibQv+f9TZLr6cv/Hm9XgU50cw= noctalia.cachix.org-1:pCOR47nnMEo5thcxNDtzWpOxNFQsBRglJzxWPp3dkU4=
    '';
    # TODO try this?
    # enable = config.host.role != "cloud-server";

    # Disable channels
    channel.enable = false;

    # Pin <nixpkgs> for nix-shell and so on
    nixPath = [ "nixpkgs=${inputs.nixpkgs}" ];

    # Pin nixpkgs in the registry to this flake's version
    registry.nixpkgs.flake = inputs.nixpkgs;

    # From flake-utils-plus
    # TODO enable and delete the line above
    # generateRegistryFromInputs = true;

    settings = {
      experimental-features = [
        "nix-command"
        "flakes"
      ];
      log-lines = 50;
      use-xdg-base-directories = true;
      warn-dirty = false;
      trusted-users = [
        "@wheel"
        "jojo"
      ]; # TODO revise this?

      allow-import-from-derivation = true;
      accept-flake-config = true;
      substituters = [
        "https://cache.nixos.org"
        "https://nix-community.cachix.org"
        "https://niri.cachix.org"

        "https://numtide.cachix.org"
        "https://cache.numtide.com"
        # lantian（nix-cachyos-kernel）：2026-10-15 起作者遭入侵关停全部服务器
        # （xddxdd/nix-cachyos-kernel#110），恢复后如需再启用这两行。
        # "https://attic.xuyh0120.win/lantian"
        "https://noctalia.cachix.org"

        # dsh 打包仓（Moraxyc/deepseek-harness.nix）自己推的缓存。kernel 从源码构建
        # 整个 monorepo，本地命中它才不用重建 76 个 derivation；dsh-tui 这类 bundle
        # 的 pnpm 构建同样在里面。放末位：它只覆盖 dsh 一族，热路径（nixpkgs）先命中
        # cache.nixos.org，不必让每个 path 都先问一次小缓存。
        "https://deepseek-harness-nix.cachix.org"

        # 自建缓存（cachix 账号 zrubing，公开可读）：放本仓库自有的派生包
        # （cliphist-gui 等 nixpkgs 里没有的东西），zen14 构建后 cachix push，
        # nova13 直接替代、不必重建。nixpkgs 里已有的依赖不必推——两台机器
        # 都从 cache.nixos.org 命中。放在末位，理由同上。
        "https://zrubing.cachix.org"
      ];

      trusted-public-keys = [
        "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
        "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
        "niri.cachix.org-1:Wv0OmO7PsuocRKzfDoJ3mulSl7Z6oezYhGhR+3W2964="
        "numtide.cachix.org-1:2ps1kLBUWjxIneOy1Ik6cQjb41X0iXVXeHigGmycPPE="
        "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
        # "lantian:EeAUQ+W+6r7EtwnmYjeVwx5kOGEBpjlBfPlzGlTNvHc="
        "noctalia.cachix.org-1:pCOR47nnMEo5thcxNDtzWpOxNFQsBRglJzxWPp3dkU4="
        "deepseek-harness-nix.cachix.org-1:5NrkwLN9veNMhiINtU5ZeV4isXFhFsOwn6Ms7J1M+TA="
        "zrubing.cachix.org-1:UhoPG6Vn30/rA1Wb5CB8dWMHH6rnk64J31SSibqxVcA="
      ];
    };

    gc = {
      automatic = lib.mkDefault false;
      options = "--delete-older-than 1d";
    };
  };

  services.fast-nix-gc = lib.mkIf isNixOS {
    enable = lib.mkDefault true;
    automatic = lib.mkDefault false;
    dates = lib.mkDefault "03:15";
    randomizedDelaySec = lib.mkDefault "45min";
    persistent = lib.mkDefault true;
    deleteOlderThan = lib.mkDefault "7d";
    keepRecent = lib.mkDefault "1d";
    extraArgs = lib.mkDefault [ "--delete-old" ];
  };

  # fast-nix-gc 以 root 跑，profile_dirs 默认只扫 /nix/var/nix/profiles。
  # use-xdg-base-directories=true 使 jojo 的 home-manager profile 位于
  # $XDG_STATE_HOME/nix/profiles，不指过去则旧代永远不会被清理
  # （nova13 实测：home-manager 339 代堆积，system 仅 1 代）。
  systemd.services.fast-nix-gc.serviceConfig.Environment = lib.mkIf isNixOS [
    "XDG_STATE_HOME=/home/jojo/.local/state"
  ];
}
