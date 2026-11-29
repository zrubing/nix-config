{
  lib,
  writeShellApplication,
  nodejs,
  git,
  nativeDsh,
  dshVersion,
}:

# Multica 的 DSH stdio 代理：顶替 `dsh` 的 `--stdio` 入口，只改写 execute 帧的
# `cwd` 与 `resume_session_id`，让 worktree 模式下每轮新建的工作树共享同一个 DSH
# 会话。设计说明与「为什么不能靠改 multica 版本解决」见 ./proxy.mjs。
writeShellApplication {
  name = "dsh-multica-stdio-proxy";

  # git 是对话 key 的来源（仓库 common dir + 分支名）；缺它时代理会退化成透明透传。
  runtimeInputs = [
    nodejs
    git
  ];

  text = ''
    export DSH_MULTICA_NATIVE_DSH=${lib.getExe nativeDsh}
    export DSH_MULTICA_PROXY_DSH_VERSION=${dshVersion}
    exec ${lib.getExe nodejs} ${./proxy.mjs} "$@"
  '';

  meta = with lib; {
    description = "Multica stdio proxy that keeps one DSH session across per-task worktrees";
    platforms = platforms.unix;
    mainProgram = "dsh-multica-stdio-proxy";
  };
}
