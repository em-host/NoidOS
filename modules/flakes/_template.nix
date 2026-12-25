# Copy into hosts/flakes/<name>.nix (files starting with "_" are ignored), then Rebuild.
{
  url = "github:owner/repository";

  packages = [ "default" ];

  # For a project without a flake.nix; packages then names the Nix files in it to install.
  # flake = false;
  # packages = [ "default.nix" ];

  # overlays = [ "default" ];

  # modules = [ "default" ];

  # Binary cache of the flake's author; only add one you trust.
  # cache = {
  #   substituters = [ "https://example.cachix.org" ];
  #   keys = [ "example.cachix.org-1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" ];
  # };

  # A set, or a function taking { pkgs, ... }.
  # config = { };
}
