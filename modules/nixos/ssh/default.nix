{ config, inputs, lib, namespace, ... }:
let
  mysecrets = inputs.mysecrets;
  cfg = config.${namespace}.ssh;

  # ── 机器间 SSH 信任（唯一事实源）─────────────────────────────────────
  #
  # 每台登记在表里的机器，自动接受表里**其它**机器的公钥 —— 双向信任由一张表
  # 派生，而不是「A 的配置里抄一遍 B 的公钥」。
  #
  # 2026-12-04 之前就是后者：nova13 的系统配置里硬编码了 zen14 的公钥，zen14
  # 那边一个字都没写（靠手写的 ~/.ssh/authorized_keys 撑着，里面只有它自己）。
  # 于是 zen14 → nova13 通、nova13 → zen14 报 Permission denied，而且两台机器
  # 的信任关系无法从代码里读出来。
  #
  # 公钥不是凭据（与本仓库既有的 nova13 authorizedKeys 条目同类），可入库。
  hostPubKeys = {
    zen14 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILMrn032wZrsH01z36zJLqXRIVDiXK9Xx0gNXVClMhbT rd@jojo";
    nova13 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEx/6PhpyCzr4QWkw9Ou2iIuahQ0Zj70iGdaXnW0PiFy jojo@nixos";
  };

  # 只给登记在表里的机器发信任：没登记的（如 vm1/bootstrap）不会被凭空造出
  # 一个用户来。optionalAttrs 返回 {} = 不产生任何定义，而 `users.users.jojo =
  # {}` 会真的建一个用户。
  peerKeys = lib.optionalAttrs (hostPubKeys ? ${config.networking.hostName}) {
    ${cfg.user}.openssh.authorizedKeys.keys =
      lib.mapAttrsToList (_: key: key)
        (lib.removeAttrs hostPubKeys [ config.networking.hostName ]);
  };
in
{
  options.${namespace}.ssh = {
    user = lib.mkOption {
      type = lib.types.str;
      default = "jojo";
      description = ''
        本模块按普通用户落文件的那个用户名：agent-skills deploy key 的 owner
        （root 另有一份 0400 的 —— ssh 只接受 owner 为 root 或当前用户的私钥），
        以及机器间互信写进 authorized_keys 的目标用户。
      '';
    };
  };

  config = {
    services.gnome.gcr-ssh-agent.enable = false;

    # root 拉 nix-secrets 的凭据：GitHub repo 级、只读 deploy key。
    #
    # ⚠️ 不要换回 /etc/ssh/ssh_host_ed25519_key（原方案）。主机密钥是「机器身份」，
    # 机器重装 / 换机 / 重生成主机密钥后，GitHub 上那条 deploy key 就作废，恢复手段
    # 是把新主机公钥再注册进 GitHub —— 一个纯本地操作被外部服务卡住。
    # 2026-10-22 就是这么坏的：`sudo nixos-rebuild`（root 身份 fetch）报
    # Permission denied (publickey)，而 jojo 的交互式 git 一切正常。
    #
    # 按主机分文件：吊销粒度到单机，换机器不用动其它机器。
    # 收件人仍是 secrets.nix 的 publicKeys（谁有权解密），与「谁能 fetch」无关。
    age.secrets.nix-secrets-deploy = {
      file = "${mysecrets}/ssh/nix-secrets-deploy-${config.networking.hostName}.age";
      mode = "0400";
      owner = "root";
    };

    # agent-skills（私有 skill 仓库）的只读凭据。
    # GitHub 的 deploy key 不能跨仓库复用（Key is already in use），所以单独一把；
    # 也不能和 nix-secrets 那把共用一个 host —— GitHub 只认第一个认证成功的 key，
    # 两把一起出示时 agent-skills 会报 Repository not found（2026-11-20 实测），
    # 因此下面用独立 Host 别名 github-agent-skills 只出示这一把。
    #
    # ⚠️ 权限必须 0400：ssh 会拒绝 group/other 可读的私钥（UNPROTECTED PRIVATE KEY
    # FILE，实测 0440 连不上），且只接受 owner 为 root 或自己的文件。
    # 所以 root 和普通用户各一份，同一份密文解出两个文件。
    age.secrets.agent-skills-deploy = {
      file = "${mysecrets}/ssh/agent-skills-deploy.age";
      mode = "0400";
      owner = "root";
    };
    age.secrets.agent-skills-deploy-user = {
      file = "${mysecrets}/ssh/agent-skills-deploy.age";
      mode = "0400";
      owner = cfg.user;
      group = "users";
    };

    # 机器间互信：落成 /etc/ssh/authorized_keys.d/<user>（sshd 的
    # AuthorizedKeysFile 含这个路径），与手写的 ~/.ssh/authorized_keys 并存。
    # 自己的公钥不放进来 —— ssh 到自己走 loopback，不需要。
    users.users = peerKeys;

    programs.ssh = {
      startAgent = true;
      extraConfig = ''
        # 只对 root 生效：/run/agenix/* 是 0400 root，jojo 的交互式 ssh 读不到，
        # 挂全局会让每次 git push 先报一次 Permission denied 再回落。
        #
        # ⚠️ 不能用 `Match user root`：ssh_config 里 Match 的 user 判据比的是
        # **远端用户名**（这里是 git），不是本地用户，写 user root 永远不命中。
        # 2026-10-22 实测：root 那次只加载了 /root/.ssh/id_* 默认身份，
        # /run/agenix/nix-secrets-deploy 根本没出现在 debug 输出里。
        # 判本地用户只能用 exec + %u（%u 展开为本地用户名）。
        #
        # ⚠️ Match 里必须用 originalhost：host 判据比的是 HostName 替换后的名字
        # （github-agent-skills 会变成 github.com），写 host 永远不命中，实测 2026-11-20。
        Match originalhost github.com exec "test %u = root"
          IdentityFile /run/agenix/nix-secrets-deploy
          IdentitiesOnly yes

        # agent-skills 专用别名：只出示它自己的 deploy key，避开 github.com 上的身份冲突。
        # 别名对所有人可用，但 key 文件按本地用户分。
        Host github-agent-skills
          HostName github.com
          User git

        Match originalhost github-agent-skills exec "test %u = root"
          IdentityFile /run/agenix/agent-skills-deploy
          IdentitiesOnly yes

        Match originalhost github-agent-skills exec "test %u != root"
          IdentityFile /run/agenix/agent-skills-deploy-user
          IdentitiesOnly yes
      '';
    };
  };
}
