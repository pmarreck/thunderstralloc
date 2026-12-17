# Applications rebuilt with the allocator the advisor recommends, from the
# same pinned sources, so a recommendation can be checked against the
# program itself (apps/ground-truth). Built on demand; not part of `all`.
{ pkgs }:
{
  # ripgrep uses the System allocator; the advisor recommends a capped
  # thread-cached policy (powcap on Linux, quartercap within noise of it).
  ripgrep-powcap = import ./ground-truth-ripgrep.nix { inherit pkgs; policy = "POWCAP"; };

  # The Zig compiler links libc and therefore allocates with libc's malloc.
  # The advisor recommends SmpAllocator for it; this build uses SmpAllocator
  # and changes nothing else.
  zig-compiler-smp = pkgs.zig_0_17.overrideAttrs (old: {
    pname = "zig-compiler-smp";
    postPatch = (old.postPatch or "") + ''
      substituteInPlace src/main.zig --replace-fail \
        '    else if (builtin.link_libc)
              std.heap.c_allocator
          else
              std.heap.smp_allocator;' \
        '    else
              std.heap.smp_allocator;'
    '';
  });
} // import ./allocator-apps.nix { inherit pkgs; } // pkgs.lib.optionalAttrs (builtins.elem pkgs.stdenv.hostPlatform.system [
  "x86_64-linux" "aarch64-darwin"
]) {
  # Only these two hosts have rustfmt recommendations to check.
  rustfmt-advised = import ./ground-truth-rustfmt.nix { inherit pkgs; };
}
