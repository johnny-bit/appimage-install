{
  description = "rxtsel's AppImage Install shell script";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };
  outputs = {
    nixpkgs,
    flake-utils,
    ...
  }:
    flake-utils.lib.eachDefaultSystem (
      system: let
        pkgs = nixpkgs.legacyPackages.${system};
        scriptPath = toString ./appimage-install.sh;
        appimage-install = pkgs.writeShellApplication {
          name = "appimage-install";
          # bash is already the runtime for writeShellApplication; p7zip provides 7z.
          runtimeInputs = with pkgs; [
            appimage-run
            p7zip
          ];
          # appimage-run is on PATH for NixOS; the script auto-detects NixOS and
          # uses it. On other distros (e.g. when nix run is used on Gentoo), the
          # script runs AppImages directly without forcing a wrapper.
          text = builtins.readFile scriptPath;
        };
      in {
        packages.default = appimage-install;
        apps.default = {
          type = "app";
          program = "${appimage-install}/bin/appimage-install";
        };
        devShells.default = pkgs.mkShell {
          packages = [
            appimage-install
            pkgs.appimage-run
            pkgs.p7zip
          ];
        };
      }
    );
}
