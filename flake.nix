{
  description = "Scripta Flutter development environment";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/5adc50831c259f87faeb09ddf930d43597197473";

  outputs = { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        # aarch64-darwin e' dichiarato ma NON provato: i pacchetti sotto
        # sono orientati a Linux (gtk3, libsecret) e la shell potrebbe
        # non valutarsi su macOS. Da provare su un Mac prima di fidarsi.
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
            # WARNING (TEST-09): this shell does NOT satisfy pubspec.yaml
            # (Flutter >=3.50.0 / Dart >=3.14.0, the minimums the committed
            # pubspec.lock requires). The pinned nixpkgs revision
            # (2026-10-20) predates the flutter350 attribute. According
            # to the bonifica notes (NOT re-verified here: no nix was run
            # for this change), upstream nixpkgs gained flutter350 3.50.1
            # in Nov 2026 and updated it to 3.50.3 (Dart 3.14.3) on
            # 2026-12-15, matching .fvmrc; treat those dates/versions as
            # a lead to check, not as established fact.
            # Fix, to run and verify on a machine with nix: bump
            # inputs.nixpkgs to a revision containing flutter350 3.50.3
            # (confirm the attribute and version exist there first), run
            # `nix flake update nixpkgs` (regenerates flake.lock), replace
            # flutter344 with flutter350 below, then verify
            # `nix develop -c flutter --version` prints 3.50.3 and
            # `flutter pub get --enforce-lockfile` succeeds. Until that is
            # done and verified, flutter344 stays so the shell still
            # opens, but it cannot build or test Scripta.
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
            echo "WARNING: legacy Flutter 3.44 shell - does NOT meet pubspec minimums (Flutter >=3.50.0); pub get will fail."
            echo "CI target is Flutter 3.50.3 (.fvmrc). See the flutter344 comment in flake.nix for the update steps."
          '';
        };
      });
    };
}
