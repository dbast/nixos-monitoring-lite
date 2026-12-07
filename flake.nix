{
  description = "Lean Healthchecks.io monitoring modules for NixOS";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      linuxSystems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forLinuxSystems = lib.genAttrs linuxSystems;
      pkgsFor = system: import nixpkgs { inherit system; };

      # Minimal dummy host config used only for NixOS eval checks.
      baseModule = system: {
        nixpkgs.hostPlatform = system;
        boot.loader.grub.enable = false;
        fileSystems."/" = {
          device = "none";
          fsType = "tmpfs";
        };
        system.stateVersion = "25.11";
      };

      mkConfig =
        system: modules:
        (lib.nixosSystem {
          modules = [ (baseModule system) ] ++ modules;
        }).config;

      mkEvalCheck =
        pkgs: name: config:
        pkgs.runCommand name
          {
            evaluatedToplevel = config.system.build.toplevel.name;
          }
          ''
            touch $out
          '';
    in
    {
      nixosModules = rec {
        canary = ./modules/canary.nix;
        systemd-fail = ./modules/systemd-fail.nix;
        smartd = ./modules/smartd.nix;
        default = ./modules/default.nix;
      };

      checks = forLinuxSystems (
        system:
        let
          pkgs = pkgsFor system;
          canaryConfig = mkConfig system [
            self.nixosModules.canary
            {
              services.monitoringLite.canary.enable = true;
              services.monitoringLite.canary.urlFile = "/run/secrets/hc-canary.url";
              services.monitoringLite.canary.extraContext.mock.script = ''
                printf 'mock=ok\n'
              '';
            }
          ];
          btrfsConfig = mkConfig system [
            self.nixosModules.canary
            {
              fileSystems."/data" = {
                device = "none";
                fsType = "btrfs";
              };
              services.monitoringLite.canary.enable = true;
              services.monitoringLite.canary.urlFile = "/run/secrets/hc-canary.url";
            }
          ];
          btrfsScrubConfig = mkConfig system [
            self.nixosModules.default
            {
              services.btrfs.autoScrub = {
                enable = true;
                fileSystems = [ "/data" ];
              };
              services.monitoringLite.smartd = {
                enable = true;
                shortSelfTest = {
                  enable = true;
                  triggerAfterUnits = [ "btrfs-scrub@" ];
                };
              };
              services.monitoringLite.systemdFail = {
                enable = true;
                services = [ "btrfs-scrub@data" ];
              };
              systemd.services = {
                "btrfs-scrub@".unitConfig.OnSuccess = "scrub-success-handler.service";
                "btrfs-scrub@data" = {
                  overrideStrategy = "asDropin";
                  unitConfig.OnFailure = "scrub-failure-handler.service";
                };
              };
            }
          ];
          aggregateConfig = mkConfig system [
            self.nixosModules.default
            {
              services.monitoringLite.canary.enable = true;
              services.monitoringLite.canary.urlFile = "/run/secrets/hc-canary.url";
              services.monitoringLite.systemdFail.enable = true;
              services.monitoringLite.systemdFail.urlFile = "/run/secrets/hc-systemd.url";
              services.monitoringLite.smartd.enable = true;
              services.monitoringLite.smartd.urlFile = "/run/secrets/hc-smartd.url";
            }
          ];
          failConfig = mkConfig system [
            self.nixosModules.systemd-fail
            {
              services.monitoringLite.systemdFail.enable = true;
              services.monitoringLite.systemdFail.urlFile = "/run/secrets/hc-systemd.url";
              services.monitoringLite.systemdFail.services = [ "demo" ];
            }
          ];
          failJournalConfig = mkConfig system [
            self.nixosModules.systemd-fail
            {
              services.monitoringLite.systemdFail.enable = true;
              services.monitoringLite.systemdFail.urlFile = "/run/secrets/hc-systemd.url";
              services.monitoringLite.systemdFail.includeJournal = true;
            }
          ];
          failScript = failConfig.systemd.services."monitoring-lite-fail@".script;
          failJournalScript = failJournalConfig.systemd.services."monitoring-lite-fail@".script;
        in
        {
          canary = mkEvalCheck pkgs "canary-eval" canaryConfig;
          systemd-fail = mkEvalCheck pkgs "systemd-fail-eval" failConfig;
          smartd = mkEvalCheck pkgs "smartd-eval" (
            mkConfig system [
              self.nixosModules.smartd
              {
                services.monitoringLite.smartd.enable = true;
                services.monitoringLite.smartd.urlFile = "/run/secrets/hc-smartd.url";
              }
            ]
          );
          aggregate = mkEvalCheck pkgs "aggregate-eval" aggregateConfig;
          btrfs-scrub-hooks =
            let
              inherit (btrfsScrubConfig.systemd) units;
              template = units."btrfs-scrub@.service";
              instance = units."btrfs-scrub@data.service";
            in
            assert lib.elem "btrfs-scrub@data.timer" btrfsScrubConfig.systemd.targets.timers.wants;
            assert lib.hasInfix "ExecStart=" template.text;
            assert lib.hasInfix "OnSuccess=monitoring-lite-smartd-short-self-test.service" template.text;
            assert lib.hasInfix "OnSuccess=scrub-success-handler.service" template.text;
            assert instance.overrideStrategy == "asDropin";
            assert lib.hasInfix "OnFailure=monitoring-lite-fail@%n.service" instance.text;
            assert lib.hasInfix "OnFailure=scrub-failure-handler.service" instance.text;
            mkEvalCheck pkgs "btrfs-scrub-hooks" btrfsScrubConfig;
          canary-no-btrfs-progs =
            pkgs.runCommand "canary-no-btrfs-progs"
              {
                servicePath = lib.concatStringsSep " " (
                  map toString canaryConfig.systemd.services.monitoring-lite-canary.path
                );
              }
              ''
                case "$servicePath" in
                  *"${pkgs.btrfs-progs}"*)
                    echo "btrfs-progs unexpectedly present for non-Btrfs host" >&2
                    exit 1
                    ;;
                esac
                touch $out
              '';
          canary-btrfs-progs =
            pkgs.runCommand "canary-btrfs-progs"
              {
                servicePath = lib.concatStringsSep " " (
                  map toString btrfsConfig.systemd.services.monitoring-lite-canary.path
                );
              }
              ''
                case "$servicePath" in
                  *"${pkgs.btrfs-progs}"*) touch $out ;;
                  *)
                    echo "btrfs-progs missing for Btrfs host" >&2
                    exit 1
                    ;;
                esac
              '';
          systemd-fail-no-journalctl = mkEvalCheck pkgs "systemd-fail-no-journalctl" (
            assert !(lib.hasInfix "journalctl" failScript);
            failConfig
          );
          systemd-fail-journalctl = mkEvalCheck pkgs "systemd-fail-journalctl" (
            assert lib.hasInfix "journalctl" failJournalScript;
            failJournalConfig
          );
          provider-mock-integration = pkgs.testers.runNixOSTest (
            import ./tests/provider-mock-integration-test.nix { inherit self; }
          );
        }
      );
    };
}
