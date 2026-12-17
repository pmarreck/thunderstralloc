{ pkgs }:
let
  inherit (pkgs) lib;
  version = "0.1.0";
  source = paths: lib.fileset.toSource { root = ../.; fileset = lib.fileset.unions paths; };

  zigJobs = ''
    export HOME="$TMPDIR"
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global" ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local"
    zig_jobs=()
    if [ "''${NIX_BUILD_CORES:-0}" -gt 0 ]; then zig_jobs=(-j"$NIX_BUILD_CORES"); fi
  '';

  # The recorder library and its header, alone: what applications link.
  # Built for a baseline CPU so the archive runs wherever it is linked.
  analysis = pkgs.stdenvNoCC.mkDerivation {
    pname = "thunderstralloc-analysis";
    inherit version;
    src = source [ ../zig/build.zig ../zig/build.zig.zon ../zig/analysis ../include ../abi/check-layout ];
    nativeBuildInputs = [ pkgs.zig_0_17 ];
    dontConfigure = true;
    dontInstall = true;
    buildPhase = ''
      runHook preBuild
      ${zigJobs}
      # The C header and the Zig structs behind it must agree field by field.
      bash abi/check-layout include/thunderstralloc_analysis.h zig zig/analysis/recorder.zig
      cd zig
      zig build "''${zig_jobs[@]}" analysis -Dcpu=baseline --prefix "$out"
      runHook postBuild
    '';
  };

  zig = pkgs.stdenvNoCC.mkDerivation {
    pname = "thunderstralloc-zig";
    inherit version;
    src = source [ ../zig ../include ];
    nativeBuildInputs = [ pkgs.zig_0_17 ];
    dontConfigure = true;
    dontInstall = true;
    buildPhase = ''
      runHook preBuild
      ${zigJobs}
      cd zig
      zig build "''${zig_jobs[@]}" install --prefix "$out"
      runHook postBuild
    '';
  };

  rust = pkgs.stdenv.mkDerivation {
    pname = "thunderstralloc-rust";
    inherit version;
    # The recording crate links the packaged recorder; it never sees its source.
    src = source [ ../rust ../include ../abi/check-layout ];
    nativeBuildInputs = [ pkgs.rustc pkgs.cargo pkgs.clippy pkgs.rustfmt ];
    dontConfigure = true;
    THUNDERSTRALLOC_ANALYSIS_LIB = "${analysis}/lib";
    buildPhase = ''
      runHook preBuild
      export HOME="$TMPDIR" CARGO_HOME="$TMPDIR/cargo" CARGO_TARGET_DIR="$TMPDIR/target"
      bash abi/check-layout include/thunderstralloc_analysis.h rust rust/record/src/ffi.rs
      cd rust
      cargo fmt --all --check
      cargo clippy --offline --frozen --release --all-targets -- \
        -D warnings -D clippy::undocumented_unsafe_blocks
      cargo build --offline --frozen --release
      # Includes compile-fail checks for the thread cache's static lifetime.
      cargo test --offline --frozen --release -p thunderstralloc --doc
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
        dest="$out/libexec/thunderstralloc/rust-unit-''${name%-*}"
        # Two test targets with one name would silently replace each other.
        if [ -e "$dest" ]; then echo "duplicate test executable name: $dest" >&2; exit 1; fi
        install -m755 "$exe" "$dest"
      done < executables
      install -m755 "$CARGO_TARGET_DIR/release/thunderstralloc-contract" "$out/bin/"
      install -m755 "$CARGO_TARGET_DIR/release/thunderstralloc-bench" "$out/bin/"
      install -m755 "$CARGO_TARGET_DIR/release/"handoff-{system,powcap} "$out/bin/"
      runHook postInstall
    '';
  };

  # External consumers of the C ABI. Their sources are only abi/; the header
  # and library come from the analysis package, as an application gets them.
  abi = pkgs.stdenv.mkDerivation {
    pname = "thunderstralloc-abi";
    inherit version;
    src = source [ ../abi ];
    dontConfigure = true;
    buildPhase = ''
      runHook preBuild
      cd abi
      lib=${analysis}/lib/libthunderstralloc_analysis.a
      # Every declared function must be exported and called here.
      bash check-inventory ${analysis}/include/thunderstralloc_analysis.h "$lib" analysis_consumer.c preload.c
      $CC -std=c11 -O2 -Wall -Wextra -Werror -pedantic -I${analysis}/include \
        analysis_consumer.c "$lib" -lpthread -o c-abi-analysis
    '' + lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
      # The malloc interposer (glibc only) and its test program.
      $CC -std=c11 -O2 -Wall -Wextra -Werror -shared -fPIC -I${analysis}/include \
        preload.c "$lib" -Wl,--exclude-libs,ALL -lpthread -o libthunderstralloc_preload.so
      $CC -std=c11 -O2 -Wall -Wextra -Werror -I${analysis}/include preload_test.c -lpthread -o preload_test
    '' + ''
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 c-abi-analysis "$out/libexec/thunderstralloc/c-abi-analysis"
    '' + lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
      install -Dm755 libthunderstralloc_preload.so "$out/lib/libthunderstralloc_preload.so"
      install -Dm755 preload_test "$out/libexec/thunderstralloc-support/preload_test"
      # Record the test program under the interposer, then check the export.
      cat > "$out/libexec/thunderstralloc/c-abi-preload" <<EOF
      #!/usr/bin/env bash
      dir=\$(mktemp -d) || exit 1
      trap 'rm -rf -- "\''${dir:?}"' EXIT
      LD_PRELOAD=$out/lib/libthunderstralloc_preload.so TSA_RECORD="\$dir/run.tsa" \
        $out/libexec/thunderstralloc-support/preload_test run || { echo "preload: the recorded run failed" >&2; exit 1; }
      $out/libexec/thunderstralloc-support/preload_test check "\$dir/run.tsa"
      EOF
      chmod 755 "$out/libexec/thunderstralloc/c-abi-preload"
    '' + ''
      runHook postInstall
    '';
  };

  all = pkgs.symlinkJoin { name = "thunderstralloc-${version}"; paths = [ analysis zig rust abi ]; };

  runTests = name: drv: pkgs.runCommand "thunderstralloc-check-${name}" { } ''
    for t in ${drv}/libexec/thunderstralloc/*; do
      echo "== $t"
      "$t"
    done
    touch "$out"
  '';

  measure = pkgs.runCommandCC "measure-workload" { } ''
    mkdir -p "$out/bin"
    $CC -O2 -Wall -Wextra -Werror -pthread ${../apps/compare/measure.c} -o "$out/bin/measure"
  '';
  scenarios = source [ ../contract ];
  suiteSource = source [
    ../nix/run-suites.bash
    ../advisor
    ../contract
    ../fixtures/traces
    ../apps/ground-truth-rustfmt
    ../apps/measurement-checks.bash
    ../apps/compare/test
    ../apps/compare/run
    ../apps/compare/inputs.lua
    ../apps/compare/report.lua
    ../bench/rustfmt-paths
    ../bench/rustfmt-paths.lua
  ];
  runContract = name: exe: pkgs.runCommand "thunderstralloc-check-${name}" { } ''
    cd ${scenarios}
    ${exe} contract/scenarios/*.scn contract/*.vectors
    touch "$out"
  '';
in {
  inherit analysis zig rust abi all measure;
  checks = {
    # Exercise the same cross-language checks and advisor CLI as ./test.
    integration = pkgs.runCommand "thunderstralloc-check-integration" { } ''
      cd ${suiteSource}
      bash nix/run-suites.bash ${zig} ${rust} ${abi} ${pkgs.luajit}/bin/luajit ${measure}/bin/measure
      touch "$out"
    '';
    c-abi = runTests "c-abi" abi;
    zig-unit = runTests "zig-unit" zig;
    rust-unit = runTests "rust-unit" rust;
    zig-contract = runContract "zig-contract" "${zig}/bin/thunderstralloc-contract-zig";
    rust-contract = runContract "rust-contract" "${rust}/bin/thunderstralloc-contract";
  };
}
