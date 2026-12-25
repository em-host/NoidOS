{ mod, config, lib, pkgs, ... }:

let
  cfg = config.myOS;
  isPlasma = cfg.DE == "plasma";
  isGnome = cfg.DE == "gnome";
  isCosmic = cfg.DE == "cosmic";
  gtkThemeHelper = "${pkgs.kdePackages.kde-gtk-config}/lib/kconf_update_bin/gtk_theme";
in
{
  options.module.de-switch.enable = mod.enableByDefault "the desktop environment";

  options.myOS.DE = lib.mkOption {
    type = lib.types.enum [ "plasma" "gnome" "cosmic" ];
    default = "plasma";
    description = "Which desktop environment to install.";
  };

  options.myOS.gnomeExtensions = lib.mkOption {
    type = lib.types.listOf lib.types.package;
    default = [ ];
    description = "GNOME Shell extensions to install and enable (only used when myOS.DE = \"gnome\").";
  };

  config = lib.mkIf config.module.de-switch.enable (lib.mkMerge [
    {
      environment.systemPackages = with pkgs; [
        tree
        gparted
        baobab
      ];
    }

    (lib.mkIf isPlasma {
      services.desktopManager.plasma6.enable = true;
      services.displayManager.sddm.enable = true;
      services.displayManager.sddm.wayland.enable = true;

      # The module (not just the package) opens the firewall ports KDE Connect needs.
      programs.kdeconnect.enable = true;

      environment.systemPackages = with pkgs.kdePackages; [
        ark
        kcalc
        plasma-systemmonitor
      ];

      # nixpkgs workaround (seen on c555305): on first login Plasma gives GTK apps the Breeze
      # theme through this helper, but kconf_update only looks for it in kconfig's own lib
      # folder. The theme name stays empty, and GTK apps running as root (GParted) turn light:
      # they are told the theme's name (Breeze or Breeze-Dark), never the dark preference.
      # The helper only fills in an empty name, so a theme picked in System Settings stays.
      # Remove once ~/.config/kconf_updaterc lists gtk_theme as done under gtkconfig.upd.
      systemd.user.services.plasma-gtk-theme = {
        description = "Default GTK theme for Plasma";
        wantedBy = [ "plasma-kded6.service" ];
        before = [ "plasma-kded6.service" ];
        unitConfig.ConditionPathExists = gtkThemeHelper;
        serviceConfig.Type = "oneshot";
        script = ''
          export XDG_DATA_DIRS="${pkgs.glib.getSchemaDataDirPath pkgs.gsettings-desktop-schemas}:$XDG_DATA_DIRS"
          exec ${gtkThemeHelper}
        '';
      };
    })

    (lib.mkIf isGnome {
      services.desktopManager.gnome.enable = true;
      services.displayManager.gdm.enable = true;

      myOS.gnomeExtensions = with pkgs.gnomeExtensions; [
        dash-to-panel
        appindicator
        arcmenu
        blur-my-shell
      ];

      environment.systemPackages = [
        pkgs.gnome-tweaks
      ] ++ cfg.gnomeExtensions;

      # Installed extensions are not enabled until listed in dconf.
      programs.dconf.enable = true;
      programs.dconf.profiles.user.databases = [{
        settings."org/gnome/shell".enabled-extensions =
          map (extension: extension.extensionUuid) cfg.gnomeExtensions;
      }];
    })

    (lib.mkIf isCosmic {
      services.desktopManager.cosmic.enable = true;
      services.displayManager.cosmic-greeter.enable = true;
    })
  ]);
}
