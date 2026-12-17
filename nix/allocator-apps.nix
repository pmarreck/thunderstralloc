# Keep the original package, including its own checks, then rebuild its
# executable with each allocator. These targets are for experiments only.
{ pkgs }:
let
  target = pkgs.stdenv.hostPlatform.rust.rustcTarget;
  registry = package: "${package.cargoDeps}/source-registry-0";
  allocator = pkgs.runCommand "thunderstralloc-benchmark-library" { } ''
    mkdir -p "$out"
    cp -r ${../rust/thunderstralloc/src} "$out/src"
    cat > "$out/Cargo.toml" <<'TOML'
    [package]
    name = "thunderstralloc"
    version = "0.1.0"
    edition = "2024"
    [dependencies]
    TOML
  '';
  # The database is used only by the opt-in account lookup experiment.
  redb = pkgs.fetchurl {
    url = "https://static.crates.io/crates/redb/redb-4.4.0.crate";
    hash = "sha256-OReOCoZ/nj6qYpKkqx3TYT8lGcW1ZDQeHnspsnBzbMQ=";
  };
  driver = name: pkgs.stdenv.mkDerivation {
    pname = name;
    version = "1";
    src = ../apps/compare + "/${name}";
    nativeBuildInputs = [ pkgs.cargo pkgs.rustc pkgs.rustfmt ];
    prePatch = ''
      export CARGO_HOME="$TMPDIR/cargo"
      cargoDepsCopy="$TMPDIR/vendors"
      mkdir -p "$CARGO_HOME" "$cargoDepsCopy/source-registry-0"
      for dir in ${registry pkgs.dust}/{cc,find-msvc-tools,libc,shlex}-[0-9]*; do
        ln -s "$dir" "$cargoDepsCopy/source-registry-0/"
      done
      printf '[source.crates-io]\nreplace-with="local"\n[source.local]\ndirectory="%s/source-registry-0"\n' "$cargoDepsCopy" > "$CARGO_HOME/config.toml"
    '' + pkgs.lib.optionalString (name == "accounts") ''
      tar xzf ${redb}
      substituteInPlace Cargo.toml --replace-fail 'redb = "=4.4.0"' 'redb = { path = "redb-4.4.0" }'
    '';
    buildPhase = ''
      rustfmt --edition 2024 --check src/main.rs
      cargo build --offline --release --target ${target}
    '';
    doCheck = true;
    checkPhase = "cargo test --offline --release --target ${target}";
    installPhase = ''
      install -Dm755 target/${target}/release/${name} "$out/bin/${name}"
      runHook postInstall
    '';
  };
  compare =
    { package, bin, root ? ".", main ? "src/main.rs", prepare ? "" }:
    package.overrideAttrs (old: {
      buildInputs = (old.buildInputs or [ ]) ++ [ pkgs.rust-jemalloc-sys ];
      postPatch = (old.postPatch or "") + ''
        # The Rust bindings build prefixed native allocators without
        # replacing libc malloc. Take the exact crates already pinned in
        # the application's peers, without extending the flake inputs.
        for dir in ${registry pkgs.xan}/{jemallocator-0.5.4,jemalloc-sys-0.5.4+5.3.0-patched} \
                   ${registry pkgs.static-web-server}/{mimalloc-0.1.52,libmimalloc-sys-0.1.49}; do
          test -d "$dir"
          dst="$cargoDepsCopy/source-registry-0/''${dir##*/}"
          if [ ! -d "$dst" ]; then ln -s "$dir" "$dst"; fi
        done
      '';
      postInstall = (old.postInstall or "") + ''
        manifest=${root}/Cargo.toml
        source_file=${root}/${main}
        ${prepare}
        grep -Fxq '[dependencies]' "$manifest"
        sed -i '/^\[dependencies\]$/a mimalloc = "=0.1.52"\njemallocator = "=0.5.4"\nthunderstralloc = { path = "${allocator}" }' "$manifest"
        # Resolve only from the vendored crates. All five rebuilds have
        # the same dependency graph and release profile.
        cargo metadata --offline --format-version 1 > /dev/null
        base="$TMPDIR/allocator-original.rs"
        cp "$source_file" "$base"
        mkdir -p "$out/libexec/allocators"
        for variant in system mimalloc jemalloc quarter64 powcap; do
          cp "$base" "$source_file"
          case "$variant" in
            system) slot='std::alloc::System = std::alloc::System' ;;
            mimalloc) slot='mimalloc::MiMalloc = mimalloc::MiMalloc' ;;
            jemalloc) slot='jemallocator::Jemalloc = jemallocator::Jemalloc' ;;
            quarter64|powcap)
              slot="&thunderstralloc::ThreadCached = &thunderstralloc::ThreadCached::new(&std::alloc::System, thunderstralloc::Policy::''${variant^^})"
              ;;
          esac
          printf '\n#[global_allocator]\nstatic BENCH_ALLOCATOR: %s;\n' "$slot" >> "$source_file"
          echo "Building ${bin} with $variant"
          cargo build --release --offline --locked --target ${target} --bin ${bin} -j "$NIX_BUILD_CORES"
          install -m755 target/${target}/release/${bin} "$out/libexec/allocators/$variant"
        done
      '';
    });
in {
  compare-arena = compare { package = driver "arena"; bin = "arena"; };
  compare-accounts = compare { package = driver "accounts"; bin = "accounts"; };
  compare-jql = compare {
    package = pkgs.jql;
    bin = "jql";
    root = "crates/jql";
    prepare = ''
      # JQL ships with its own older version of mimalloc.
      grep -Fxq 'static GLOBAL: MiMalloc = MiMalloc;' "$source_file"
      sed -i '6,11d' "$source_file"
      sed -i '/^mimalloc = /d' "$manifest"
    '';
  };
  compare-xan = compare { package = pkgs.xan; bin = "xan"; };
  compare-dust = compare { package = pkgs.dust; bin = "dust"; };
  compare-http = compare {
    package = pkgs.static-web-server;
    bin = "static-web-server";
    main = "src/bin/server.rs";
  };
}
