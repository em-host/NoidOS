{
  description = "Noid-OS: a NixOS configuration for everyone";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixos-hardware.url = "github:NixOS/nixos-hardware/master";
    nix-flatpak.url = "github:gmodena/nix-flatpak";
    minegrub-world-sel-theme = {
      url = "github:Lxtharia/minegrub-world-sel-theme";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    comfyui.url = "github:utensils/comfyui-nix";
    flakes.url = "path:./hosts/flakes/registry";
  };

  outputs = { self, nixpkgs, ... }@inputs:
    let
      # iso/ only exists in the author's copy.
      hasInstaller = builtins.pathExists ./iso;
    in
    {
      nixosConfigurations = {
        Noid-OS = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs = {
            inherit inputs;
            mod = import ./lib { inherit (nixpkgs) lib; };
          };

          modules = [
            ./hosts/configuration.nix
            ./modules/default.nix
            ./lib/options.nix
          ];
        };
      } // nixpkgs.lib.optionalAttrs hasInstaller {
        Noid-OS-installer = import ./iso { inherit nixpkgs; };
      };

      packages = nixpkgs.lib.optionalAttrs hasInstaller {
        x86_64-linux.iso = self.nixosConfigurations.Noid-OS-installer.config.system.build.isoImage;
      };
    };
}
