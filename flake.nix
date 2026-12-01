{
  description = "NixOS modules for a self-hosted NetBird control plane: the combined netbird-server (with an optional Traefik part), the reverse proxy and the debug bundle upload server";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  inputs.textfile-metrics.url = "github:tioan/nixos-textfile-metrics/v0.1.0";
  inputs.textfile-metrics.inputs.nixpkgs.follows = "nixpkgs";

  outputs =
    { nixpkgs, textfile-metrics, ... }:
    let
      inherit (nixpkgs) lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forSystems = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      # The units use textfile-metrics' shared sandbox (systemd.services.<name>.hardening);
      # the GeoLite and upload metrics are its writers.
      withMetrics = module: {
        imports = [
          textfile-metrics.nixosModules.default
          module
        ];
      };
      nixosModules = {
        default = withMetrics ./modules/default.nix;
        combined = withMetrics ./modules/combined.nix;
        proxy = withMetrics ./modules/proxy.nix;
        upload = withMetrics ./modules/upload.nix;
      };
    in
    {
      inherit nixosModules;

      packages = forSystems (pkgs: {
        netbird-debug-bundle = pkgs.callPackage ./pkgs/netbird-debug-bundle.nix { };
      });

      checks =
        let
          common = pkgs: {
            # Every module evaluated in an x86_64-linux system, unbuilt.
            eval = import ./tests/eval.nix {
              inherit pkgs nixpkgs;
              modules = [ nixosModules.default ];
            };
            # Builds, and so lints (shellcheck), the bundle tool.
            netbird-debug-bundle = pkgs.callPackage ./pkgs/netbird-debug-bundle.nix { };
          };
        in
        forSystems common
        // {
          x86_64-linux =
            let
              pkgs = nixpkgs.legacyPackages.x86_64-linux;
              modules = [ nixosModules.default ];
            in
            common pkgs
            // {
              # NixOS VM tests: the combined server on SQLite and on a local
              # PostgreSQL with its admin wrapper and GeoLite metrics; the
              # reverse proxy end to end (owner setup, a peer, a service,
              # requests through the proxy, all behind the Traefik part);
              # the upload server with its retention and bundle tool.
              combined = import ./tests/combined.nix { inherit pkgs modules; };
              proxy = import ./tests/proxy.nix { inherit pkgs modules; };
              upload = import ./tests/upload.nix { inherit pkgs modules; };
            };
        };

      formatter = forSystems (pkgs: pkgs.nixfmt-tree);
    };
}
