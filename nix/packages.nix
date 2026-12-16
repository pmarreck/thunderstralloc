{ pkgs }:
let
  inherit (pkgs) lib;
  version = "0.1.0";
  source = paths: lib.fileset.toSource { root = ../.; fileset = lib.fileset.unions paths; };

  zig = pkgs.stdenvNoCC.mkDerivation {
    pname = "thunderstralloc-zig";
    inherit version;
    src = source [ ../zig ../include ];
    nativeBuildInputs = [ pkgs.zig_0_17 ];
    dontConfigure = true;
    dontInstall = true;
    buildPhase = ''
      runHook preBuild
      export HOME="$TMPDIR"
      export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global" ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
      zig_jobs=()
      if [ "''${NIX_BUILD_CORES:-0}" -gt 0 ]; then zig_jobs=(-j"$NIX_BUILD_CORES"); fi
      cd zig
      # The C header and the Zig structs behind it must agree field by field.
      bash analysis/check-layout ../include/thunderstralloc_analysis.h analysis/recorder.zig
      zig build "''${zig_jobs[@]}" install --prefix "$out"
      runHook postBuild
    '';
  };

  rust = pkgs.stdenv.mkDerivation {
    pname = "thunderstralloc-rust";
    inherit version;
    src = source [ ../rust ];
    nativeBuildInputs = [ pkgs.rustc pkgs.cargo pkgs.clippy pkgs.rustfmt ];
    dontConfigure = true;
    buildPhase = ''
      runHook preBuild
      export HOME="$TMPDIR" CARGO_HOME="$TMPDIR/cargo" CARGO_TARGET_DIR="$TMPDIR/target"
      cd rust
      cargo fmt --all --check
      cargo clippy --offline --frozen --release --all-targets -- \
        -D warnings -D clippy::undocumented_unsafe_blocks
      cargo build --offline --frozen --release
      cargo test --offline --frozen --release --no-run 2> test-build.log || { cat test-build.log; exit 1; }
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/bin" "$out/libexec/thunderstralloc"
      sed -n 's/^ *Executable .* (\(.*\))$/\1/p' test-build.log > executables
      test -s executables
      while read -r exe; do
        name=$(basename "$exe")
        install -m755 "$exe" "$out/libexec/thunderstralloc/rust-unit-''${name%-*}"
      done < executables
      install -m755 "$CARGO_TARGET_DIR/release/thunderstralloc-contract" "$out/bin/"
      install -m755 "$CARGO_TARGET_DIR/release/thunderstralloc-bench" "$out/bin/"
      runHook postInstall
    '';
  };

  # External consumers of the C ABI. Their sources are only abi/; the header
  # and library come from the Zig package, as an application would get them.
  abi = pkgs.stdenv.mkDerivation {
    pname = "thunderstralloc-abi";
    inherit version;
    src = source [ ../abi ];
    dontConfigure = true;
    buildPhase = ''
      runHook preBuild
      cd abi
      lib=${zig}/lib/libthunderstralloc_analysis.a
      # Every declared function must be exported and called here.
      bash check-inventory ${zig}/include/thunderstralloc_analysis.h "$lib" analysis_consumer.c
      $CC -std=c11 -O2 -Wall -Wextra -Werror -pedantic -I${zig}/include \
        analysis_consumer.c "$lib" -lpthread -o c-abi-analysis
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 c-abi-analysis "$out/libexec/thunderstralloc/c-abi-analysis"
      runHook postInstall
    '';
  };

  all = pkgs.symlinkJoin { name = "thunderstralloc-${version}"; paths = [ zig rust abi ]; };

  runTests = name: drv: pkgs.runCommand "thunderstralloc-check-${name}" { } ''
    for t in ${drv}/libexec/thunderstralloc/*; do
      echo "== $t"
      "$t"
    done
    touch "$out"
  '';

  scenarios = source [ ../contract ];
  runContract = name: exe: pkgs.runCommand "thunderstralloc-check-${name}" { } ''
    cd ${scenarios}
    ${exe} contract/scenarios/*.scn contract/*.vectors
    touch "$out"
  '';
in {
  inherit zig rust abi all;
  checks = {
    c-abi = runTests "c-abi" abi;
    zig-unit = runTests "zig-unit" zig;
    rust-unit = runTests "rust-unit" rust;
    zig-contract = runContract "zig-contract" "${zig}/bin/thunderstralloc-contract-zig";
    rust-contract = runContract "rust-contract" "${rust}/bin/thunderstralloc-contract";
  };
}
