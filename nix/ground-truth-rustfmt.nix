# rustfmt uses rustc_private. The driver dylib supplies the Rust allocator
# shims to rustfmt and also calls them itself. An allocator defined in the
# executable alone leaves the driver's allocations on a separate path.
{ pkgs }:
let
  policy = if pkgs.stdenv.hostPlatform.isDarwin then "quartercap" else "quarter64";
  driver = pkgs.rustc.unwrapped.overrideAttrs (old: {
    postPatch = old.postPatch + ''
      # Add a dependency with no transitive dependencies to the pinned
      # compiler workspace. Bootstrap builds with the vendor tree locked.
      mkdir compiler/thunderstralloc
      cp -r ${../rust/thunderstralloc/src} compiler/thunderstralloc/src
      cat > compiler/thunderstralloc/Cargo.toml <<'EOF'
[package]
name = "thunderstralloc"
version = "0.1.0"
edition = "2024"
EOF
      substituteInPlace compiler/rustc_driver/Cargo.toml --replace-fail \
        '[dependencies]' '[dependencies]
thunderstralloc = { path = "../thunderstralloc" }'
      substituteInPlace Cargo.lock --replace-fail \
        'name = "rustc_driver"
version = "0.0.0"
dependencies = [' \
        'name = "rustc_driver"
version = "0.0.0"
dependencies = [
 "thunderstralloc",'
      cat >> Cargo.lock <<'EOF'

[[package]]
name = "thunderstralloc"
version = "0.1.0"
EOF
      cat >> compiler/rustc_driver/src/lib.rs <<'EOF'

use thunderstralloc::{Policy, ThreadCached};

#[global_allocator]
static CACHE: &ThreadCached = &ThreadCached::new(&std::alloc::System, Policy::${pkgs.lib.toUpper policy});

pub fn thunderstralloc_stats() -> (&'static str, u64, u64, u64, u64) {
    let s = CACHE.thread_stats().expect("formatter thread cache");
    ("${policy}", s.hits, s.misses, s.passthrough, s.peak_idle_bytes)
}
EOF
    '';
  });
  rustc = pkgs.rustc.override { rustc-unwrapped = driver; };
  rustPlatform = pkgs.makeRustPlatform { inherit rustc; inherit (pkgs) cargo; };
  formatter = pkgs.rustfmt.override { inherit rustc rustPlatform; };
in
formatter.overrideAttrs (old: {
  pname = "rustfmt-${policy}";
  postPatch = (old.postPatch or "") + ''
    substituteInPlace src/tools/rustfmt/src/bin/main.rs --replace-fail \
      'std::process::exit(exit_code);' \
      'if std::env::var_os("TSA_RUSTFMT_STATS").is_some() {
        let (policy, hits, misses, direct, peak) = rustc_driver::thunderstralloc_stats();
        eprintln!("TSA_RUSTFMT_STATS {policy} {hits} {misses} {direct} {peak}");
    }
    std::process::exit(exit_code);'
  '';
  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    printf 'fn  main(){let x=vec![1,2];}\n' |
      TSA_RUSTFMT_STATS=1 "$out/bin/rustfmt" --edition 2024 > formatted 2> stats
    grep -Fx '    let x = vec![1, 2];' formatted
    grep -Ex 'TSA_RUSTFMT_STATS ${policy} [1-9][0-9]* [1-9][0-9]* [0-9]+ [1-9][0-9]*' stats
    runHook postInstallCheck
  '';
})
