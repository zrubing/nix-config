{
  config,
  lib,
  pkgs,
  inputs,
  system,
  namespace,
  ...
}: let
  pkgs-nix-ai = inputs.llm-agents.packages.${system};
  agent-browser = pkgs-nix-ai.agent-browser.override {
    # Override llm-agents' stale pnpm dependency hash.
    fetchPnpmDeps = args:
      pkgs.fetchPnpmDeps (args
        // {
          hash = "sha256-tkEhkGO5/JTkzySDEsTmjr5+SEXzk8V0217iQhFhfCw=";
        });
  };

  cfg = config.${namespace}.modules.packages;
in {
  options.${namespace}.modules.packages = {
    enable = lib.mkEnableOption "packages";

    tools.dev.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable general development toolchain packages.";
    };
    tools.ai.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable AI coding and agent toolchain packages.";
    };
    tools.ai.llmAgents.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable packages provided by the llm-agents flake.";
    };
    tools.ai.ollama.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable Ollama client packages.";
    };
    tools.network.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable networking and remote access helper packages.";
    };
    tools.database.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable database client and management packages.";
    };
    tools.office.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable office/document desktop applications.";
    };

    gui.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable GUI desktop applications in package set.";
    };
    emacsTools.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable Emacs helper tools in package set.";
    };
    ocr.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable OCR tools in package set.";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = with pkgs;
      [
        # home-manager CLI 跟 flake 的 input 同源：`nix run github:...` 每次都要
        # 重新求值/取包，且过期后被 GC；装一份进 profile 才能直接 `home-manager switch`。
        inputs.home-manager.packages.${system}.home-manager

        # claude sandbox
        socat
        bubblewrap

        lsof

        jujutsu
      ]
      ++ lib.optionals cfg.emacsTools.enable [
        pkgs.${namespace}.emacs-lsp-proxy

        # Doom 的 consult-bones（packages/eval-exec/consult-bones）调用的
        # tree-sitter 定义索引器。装进 profile 后 base name 就叫 bones，
        # Emacs 里 consult-bones-program 用默认值即可命中 PATH。
        pkgs.${namespace}.bones
      ]
      ++ lib.optionals cfg.tools.dev.enable [
        conda
        pkgs.unstable.mise
        devenv
        devpod
        devbox
        mprocs
        # k8s SealedSecret 交互式编辑工具（封装 kubeseal）
        pkgs.${namespace}.rkseal
      ]
      ++ lib.optionals cfg.tools.ai.enable [
        # for aider（暂时停用，避免无用编译）
        # python312Packages.playwright
        pkgs.unstable.tdlib
        # pkgs.${namespace}.aider
        pkgs.aider-chat
        # pkgs.unstable.aider-chat
        # pkgs.unstable.claude-code
        pkgs.${namespace}.zli
        pkgs.${namespace}.chrome-devtools-mcp
        # 腾讯 CodeBuddy Code（npm @tencent-ai/codebuddy-code，见 packages/codebuddy-code）
        pkgs.${namespace}.codebuddy-code
      ]
      ++ lib.optionals (cfg.tools.ai.enable && cfg.tools.ai.ollama.enable) [
        ollama-rocm
      ]
      ++ lib.optionals (cfg.tools.ai.enable && cfg.tools.ai.llmAgents.enable) [
        #pkgs.${namespace}.claude-code
        #pkgs-nix-ai.claude-code-router
        pkgs-nix-ai.pi
        #pkgs-nix-ai.omp
        pkgs-nix-ai.codex
        pkgs-nix-ai.semble
        pkgs-nix-ai.workmux
        # openskills 已被上游删除（numman-ali/openskills 停更），换用维护中的
        # vercel-labs/skills；~/.agents/.skill-lock.json 即该 CLI 的产物。
        pkgs-nix-ai.skills
        #pkgs-nix-ai.beads
        #pkgs-nix-ai.catnip
        pkgs-nix-ai.opencode
        # Google Antigravity CLI（unfree 预编译二进制，命令名 agy）
        pkgs-nix-ai.antigravity-cli
        pkgs-nix-ai.but
        pkgs-nix-ai.agent-browser
        #pkgs-nix-ai.coding-agent-search
        #pkgs-nix-ai.claude-code-acp
        pkgs-nix-ai.openspec
        # cc-switch-cli disabled: Codex provider/catalog config is managed by
        # modules/home/codex instead.
        #pkgs.${namespace}.trojan-go
        pkgs-nix-ai.eca
      ]
      ++ lib.optionals cfg.tools.network.enable [
        pkgs.unstable.tailscale
        sshuttle
        mirrord
      ]
      ++ lib.optionals cfg.tools.database.enable [
        mysql84
      ]
      ++ lib.optionals cfg.ocr.enable [
        pkgs.${namespace}.wl-ocr
        tesseract
      ]
      ++ lib.optionals cfg.gui.enable (with pkgs;
        [
          # view image
          imv
          grim
          satty
          feishu
          vscode
          code-cursor
          # agent 浏览器：Chromium fork，agent 走 MCP 用你的登录态，各自独立 tab group。
          # 源码 AGPL-3.0，这里用的是官方 AppImage 发布产物（见 packages/browseros-neo）。
          pkgs.${namespace}.browseros-neo
          wireshark
          pkgs.unstable.localsend
          sioyek
          pkgs.unstable.zed-editor
          libnotify
        ]
        ++ lib.optionals cfg.tools.database.enable [
          # redisinsight 先停用，避免本地编译 redisinsight/nodejs-slim
          # mongodb-compass 先停用，避免本地编译
          # mongodb-compass
          pkgs.unstable.dbeaver-bin
        ]
        ++ lib.optionals cfg.tools.office.enable [
          libreoffice
        ]);

    programs = {
      direnv = {
        enable = true;
        enableBashIntegration = true;
        enableZshIntegration = true;
        nix-direnv.enable = true;
      };
    };

    xdg.desktopEntries =
      lib.mkIf (cfg.gui.enable && cfg.tools.database.enable) {
        # mongodb-compass 先停用，避免本地编译
        # 创建自定义桌面项
        # mongodb-compass = {
        #   name = "MongoDB Compass";
        #   exec = "env XDG_CURRENT_DESKTOP=GNOME mongodb-compass --password-store=gnome-libsecret --ignore-additional-command-line-flags %U";
        #   icon = "mongodb-compass";
        #   comment = "MongoDB GUI";
        #   categories = [
        #     "Development"
        #     "Database"
        #   ];
        #   terminal = false;
        # };
      };
  };
}
