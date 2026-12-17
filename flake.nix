{
  description = "Thunderstralloc: bounded worker-local allocation reuse for Zig and Rust";

  # The same nixpkgs revision as the feasibility study: Zig 0.17.1 and Rust 1.99.1.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/78cc855faf4382e44b781c23bf9f456b924ef0e2";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      build = pkgs: import ./nix/packages.nix { inherit pkgs; };
    in {
      packages = forAll (pkgs:
        let p = build pkgs;
        in {
          inherit (p) analysis zig rust abi;
          compare-measure = p.measure;
          # The advisor and analysis scripts run on this pinned LuaJIT.
          inherit (pkgs) luajit;
          default = p.all;
        } // import ./nix/ground-truth.nix { inherit pkgs; });

      # Each check runs the prepared test executables. ./test runs the same
      # executables directly so every invocation produces fresh evidence.
      checks = forAll (pkgs: (build pkgs).checks);

      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages = [ pkgs.zig_0_17 pkgs.rustc pkgs.cargo pkgs.clippy pkgs.rustfmt ];
        };
      });
    };
}
