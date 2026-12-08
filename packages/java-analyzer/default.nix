{
  lib,
  stdenv,
  stdenvNoCC,
  fetchurl,
  autoPatchelfHook,
  gzip,
}:

let
  # 上游只发单文件二进制（Rust 实现，无 JVM），版本即 release tag。
  # 升级：改 version，然后
  #   nix store prefetch-file --json \
  #     https://github.com/l0ng-ai/java-analyzer/releases/download/v<ver>/java-analyzer-linux-x86_64.gz
  version = "0.3.19";

  binaries = {
    x86_64-linux = {
      artifact = "java-analyzer-linux-x86_64.gz";
      hash = "sha256-5XoSD3JfUkCGwRJ8jf6H09uIUri+BcTyQL181s6KyuA=";
    };
    aarch64-linux = {
      artifact = "java-analyzer-linux-aarch64.gz";
      hash = "sha256-PvvS0jYkOm3PtDMzn1pffHnSWezWoIEnWkbA++NQkkg=";
    };
  };

  platform = binaries.${stdenvNoCC.hostPlatform.system}
    or (throw "java-analyzer: unsupported system ${stdenvNoCC.hostPlatform.system}");
in
stdenvNoCC.mkDerivation {
  pname = "java-analyzer";
  inherit version;

  src = fetchurl {
    url = "https://github.com/l0ng-ai/java-analyzer/releases/download/v${version}/${platform.artifact}";
    hash = platform.hash;
  };

  nativeBuildInputs = [
    autoPatchelfHook
    gzip
  ];

  # 产物动态链接 glibc + libgcc_s（rustc 默认 target），interpreter 是
  # /lib64/ld-linux-x86-64.so.2，NixOS 上必须重写。
  buildInputs = [ stdenv.cc.cc.lib ];

  dontUnpack = true;
  dontBuild = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall

    gzip -dc "$src" > java-analyzer
    install -Dm755 java-analyzer "$out/bin/java-analyzer"

    runHook postInstall
  '';

  meta = with lib; {
    description = "Java language server written in Rust, without a JVM";
    homepage = "https://github.com/l0ng-ai/java-analyzer";
    license = licenses.mit;
    mainProgram = "java-analyzer";
    sourceProvenance = [ sourceTypes.binaryNativeCode ];
  };
}
