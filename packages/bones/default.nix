{
  lib,
  fetchFromGitHub,
  rustPlatform,
  versionCheckHook,
}:

rustPlatform.buildRustPackage rec {
  pname = "bones";
  version = "0.1.0";

  src = fetchFromGitHub {
    owner = "eval-exec";
    repo = "bones";
    rev = "5ba170fcfcd10e4808211c3a4de343f7ef893a5c";
    hash = "sha256-KHAW8wMsPDFD7JLG88STCDnNwE8AaQfKLAkWhxGJXEM=";
  };

  # 上游 .gitignore 把 Cargo.lock 排除了，仓库里没有锁文件；而 vendored 依赖
  # 要求 Cargo.lock 才能 cargo vendor。这里用 importCargoLock 直接读随派生带的
  # 锁文件（不依赖 src 里有没有），postPatch 再把它放进源码树供 cargo 使用。
  # 上游 Cargo.toml 改动（增删/升级依赖）后必须重新生成，否则解包 vendor 失败：
  #   git clone https://github.com/eval-exec/bones && cd bones && cargo generate-lockfile
  #   cp Cargo.lock <本目录>/Cargo.lock
  cargoDeps = rustPlatform.importCargoLock {
    lockFile = ./Cargo.lock;
  };

  postPatch = ''
    cp ${./Cargo.lock} Cargo.lock
  '';

  strictDeps = true;

  # 上游 #[cfg(test)] 读 test/test.rs，但该文件没有提交进仓库，cargo test 必挂
  # （parse_definitions 读文件直接 panic）。测试不构成构建门禁。
  doCheck = false;

  nativeInstallCheckInputs = [ versionCheckHook ];
  versionCheckProgramArg = "--version";
  doInstallCheck = true;

  meta = {
    description = "Print tree-sitter definitions as path/line records for rg, fzf and Emacs";
    homepage = "https://github.com/eval-exec/bones";
    mainProgram = "bones";
    # 上游没有 LICENSE 文件，README 也没声明许可证；按「未授予任何权利」处理。
    license = lib.licenses.unfree;
  };
}
