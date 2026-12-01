{
  description = "Scripta Flutter development environment";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/5adc50831c259f87faeb09ddf930d43597197473";

  outputs = { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAllSystems = f:
        nixpkgs.lib.genAttrs systems
          (system: f nixpkgs.legacyPackages.${system});
    in
    {
      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = with pkgs; [
            # The pinned nixpkgs revision predates Flutter 3.50.1. Keep the
            # last known-good derivation until a refreshed, pinned nixpkgs
            # revision and its exact Flutter 3.50.1 attribute are verified.
            flutter344
            git
            curl
            unzip
            which
            pkg-config
            cmake
            ninja
            clang
            gtk3
            gtk3.dev
            libsecret
            libsecret.dev
            sqlite
            xz
            libGL
          ];

          shellHook = ''
            echo "Scripta dev shell (legacy Flutter 3.44; CI target is 3.50.1)"
            echo "Run: flutter pub get && flutter analyze && flutter test"
          '';
        };
      });
    };
}
