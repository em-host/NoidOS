{ mod, config, lib, pkgs, ... }:

let
  cfg = config.module.backup;
  file = ../../hosts/backup.nix;
  fromFile = if builtins.pathExists file then import file else { };
  isSetUp = cfg.target != null && cfg.folders != [ ];

  user = config.myOS.username;
  appliedFile = "noid-os/backup.json";

  tool = pkgs.writeScript "noid-backup" (
    builtins.replaceStrings
      [ "#!/usr/bin/env python3" "@settings@" ]
      [
        "#!${pkgs.python3}/bin/python3"
        (builtins.toJSON {
          applied = "/etc/${appliedFile}";
          rsync = "${pkgs.rsync}/bin/rsync";
          findmnt = "${pkgs.util-linux}/bin/findmnt";
          lsblk = "${pkgs.util-linux}/bin/lsblk";
          systemctl = "${config.systemd.package}/bin/systemctl";
          notifySend = "${pkgs.libnotify}/bin/notify-send";
          nix = "${config.nix.package}/bin/nix";
          git = "${pkgs.git}/bin/git";
          flakeDir = config.myOS.flakeDir;
        })
      ]
      (builtins.readFile ./backup/backup.py)
  );

  # systemd splits these settings at spaces and reads % as a placeholder.
  quoted = path: ''"${builtins.replaceStrings [ "\\" "\"" "%" ] [ "\\\\" "\\\"" "%%" ] path}"'';
in
{
  options.module.backup = {
    enable = mod.enableByDefault "backups (nothing is copied until they are set up in Nix Actions -> Additional setup)";

    target = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "/.+");
      default = null;
      example = "/mnt/backup/Noid-OS Backup";
      description = ''
        The folder that holds the backup, best on another drive. Nix Actions makes
        it. To make one by hand, put an empty file called .noid-backup in it: a
        folder without that file counts as "the drive is not connected".
      '';
    };

    folders = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "/.+");
      default = [ ];
      example = [ "/home/anna/Documents" "/home/anna/Pictures" ];
      description = "The folders to back up.";
    };

    exclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        ".cache/"
        ".var/app/*/cache/"
        ".local/share/Trash/"
        ".Trash-*/"
        ".local/share/flatpak/"
        "steamapps/common/"
        "steamapps/downloading/"
        "steamapps/shadercache/"
        "steamapps/temp/"
        "lost+found/"
      ];
      description = "What is left out of every folder (rsync patterns).";
    };

    keepDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 90;
      description = ''
        How long the earlier versions of changed and deleted files are kept. When
        the drive is full, the oldest ones go sooner.
      '';
    };

    delay = lib.mkOption {
      type = lib.types.str;
      default = "3min";
      description = "How long after the computer started the backup begins (systemd time span).";
    };

    tool = lib.mkOption {
      type = lib.types.package;
      internal = true;
      readOnly = true;
      default = tool;
      description = "The backup tool, for Nix Actions.";
    };
  };

  config = lib.mkMerge [
    { module.backup = lib.mapAttrs (_: lib.mkDefault) fromFile; }

    (lib.mkIf cfg.enable {
      # Read by the tool, so that Nix Actions sees the settings of the running system.
      environment.etc.${appliedFile}.text = builtins.toJSON
        (if isSetUp then { inherit (cfg) target folders exclude keepDays; } else null);
    })

    (lib.mkIf (cfg.enable && isSetUp) {
      systemd.services.noid-backup = {
        description = "Back up the user's folders to another drive";
        # Wants, not Requires: the tool says in plain words when the drive is not there.
        unitConfig.WantsMountsFor = map quoted ([ cfg.target ] ++ cfg.folders);
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          User = user;
          Group = config.users.users.${user}.group;
          ExecStart = "${tool} run";
          StateDirectory = "noid-backup";

          # It can read everything the user can, but only change the backup itself.
          ProtectSystem = "strict";
          ProtectHome = "read-only";
          ReadWritePaths = [ (quoted "-${cfg.target}") ];
          PrivateTmp = true;
          NoNewPrivileges = true;

          # It only gets what nothing else wants. MemoryHigh covers its share of the disk cache
          # too, so writing to a slow drive cannot fill the memory and stall other programs.
          Nice = 19;
          CPUSchedulingPolicy = "idle";
          CPUWeight = "idle";
          IOSchedulingClass = "idle";
          IOWeight = 1;
          MemoryHigh = "2G";
          OOMScoreAdjust = 500;
        };
      };

      systemd.timers.noid-backup = {
        wantedBy = [ "timers.target" ];
        timerConfig.OnBootSec = cfg.delay;
        # A Rebuild with new settings starts it again, and as that time has passed, the backup runs at once.
        restartTriggers = [ config.environment.etc.${appliedFile}.source ];
      };

      # "Back up now" in Nix Actions, without a password.
      security.polkit.extraConfig = ''
        polkit.addRule(function(action, subject) {
          if (action.id == "org.freedesktop.systemd1.manage-units"
              && action.lookup("unit") == "noid-backup.service"
              && ["start", "stop"].indexOf(action.lookup("verb")) >= 0
              && subject.user == ${builtins.toJSON user}) {
            return polkit.Result.YES;
          }
        });
      '';
    })
  ];
}
