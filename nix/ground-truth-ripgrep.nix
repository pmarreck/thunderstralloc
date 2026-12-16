# ripgrep rebuilt with this library's thread-cached global allocator and a
# chosen policy, from the same pinned source and vendored crates as the
# shipped build; the shipped build uses the System allocator (glibc malloc
# on Linux). apps/ground-truth compares the two on the recorded workloads.
{ pkgs, policy }:
let
  # The library alone, as a standalone crate: it has no dependencies, and
  # outside ripgrep's tree it cannot be mistaken for a workspace member.
  crate = pkgs.runCommand "thunderstralloc-crate" { } ''
    mkdir -p $out
    cp -r ${../rust/thunderstralloc/src} $out/src
    printf '[package]\nname = "thunderstralloc"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\n' >$out/Cargo.toml
  '';
in
pkgs.ripgrep.overrideAttrs (old: {
  pname = "ripgrep-thunderstralloc-${pkgs.lib.toLower policy}";
  # After the cargo setup hook has checked Cargo.lock against the vendored
  # crates: add the library as a path dependency, let cargo record it in
  # Cargo.lock offline (no other entry may change), and install it as the
  # global allocator.
  preBuild = (old.preBuild or "") + ''
    cp Cargo.lock Cargo.lock.shipped
    sed -i 's|^\[dependencies\]$|[dependencies]\nthunderstralloc = { path = "${crate}" }|' Cargo.toml
    grep -q '^thunderstralloc = ' Cargo.toml
    cat >>crates/core/main.rs <<'EOF'

#[global_allocator]
static THUNDERSTRALLOC: &thunderstralloc::ThreadCached =
    &thunderstralloc::ThreadCached::new(&std::alloc::System, thunderstralloc::Policy::${policy});
EOF
    cargo tree --offline -e normal >/dev/null
    # Only the library's own entry and ripgrep's dependency on it are new.
    added=$(diff Cargo.lock.shipped Cargo.lock | grep -c '^>' || true)
    removed=$(diff Cargo.lock.shipped Cargo.lock | grep -c '^<' || true)
    echo "Cargo.lock: $added lines added, $removed removed"
    [ "$removed" = 0 ] && [ "$added" -le 6 ]
  '';
})
