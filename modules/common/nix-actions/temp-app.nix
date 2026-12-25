# Evaluated by temp-app.py, with the nixpkgs the running system was built from.
{ nixpkgs, name }:
let
  pkgs = import nixpkgs { config.allowUnfree = true; };
  inherit (pkgs) lib;

  find = path: lib.attrByPath (lib.splitString "." path) null pkgs;
  plain = lib.toLower (builtins.replaceStrings [ " " "_" ] [ "-" "-" ] name);
  attr = lib.findFirst (path: lib.isDerivation (find path)) null
    (lib.unique [ name plain "kdePackages.${plain}" ]);
  package = find attr;
in
{
  inherit package;
  info =
    if attr == null then { attr = null; names = lib.attrNames pkgs; }
    else {
      inherit attr;
      name = lib.getName package;
      version = lib.getVersion package;
      mainProgram = package.meta.mainProgram or null;
      # Refuses packages that are insecure, broken or not for this computer, with the reason.
      drv = package.drvPath;
    };
}
