{
  description = "Generic SteamCMD dedicated server host";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  outputs =
    { self, nixpkgs }:
    let
      # Built-in presets. Each preset is a partial set of submodule options
      # which are applied via mkDefault, so per-server config still overrides
      # individual fields. Add new games here.
      presets = {
        palworld = {
          appId = 2394010;
          executable = "PalServer.sh";
          args = [
            "-useperfthreads"
            "-NoAsyncLoadingThread"
            "-UseMultithreadForDS"
          ];
          udpPorts = [
            8211
            27015
          ];
          tailscaleTcpPorts = [ 25575 ]; # RCON
        };
        projectzomboid = {
          appId = 380870;
          executable = "start-server.sh";
          # Non-interactive first boot; admin password comes from env or
          # -adminpassword in per-server args.
          args = [ "-servername" "servertest" ];
          udpPorts = [
            16261 # main game port
            16262 # direct connections
          ];
          tailscaleTcpPorts = [ 27015 ]; # RCON
        };
        satisfactory = {
          appId = 1690800;
          executable = "FactoryServer.sh";
          args = [ "-log" "-unattended" ];
          # 7777 carries game traffic on UDP and the server API on TCP;
          # 8888 is the reliable-messaging port added in 1.1.
          tcpPorts = [
            7777
            8888
          ];
          udpPorts = [ 7777 ];
        };
      };
    in
    {
      inherit presets;

      # `nix run .#ficsit-mod-pin -- FicsItNetworks` prints a ficsitMods entry
      # for the mod's newest version. One API request per run.
      packages.x86_64-linux.ficsit-mod-pin =
        let
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        in
        pkgs.writeShellApplication {
          name = "ficsit-mod-pin";
          runtimeInputs = [
            pkgs.curl
            pkgs.jq
          ];
          text = ''
            if [ "$#" -lt 1 ]; then
              echo "usage: ficsit-mod-pin <mod-reference> [target]" >&2
              exit 2
            fi
            ref=$1
            target=''${2:-LinuxServer}
            query=$(jq -n --arg ref "$ref" '{query: "query($ref: ModReference!) { getModByReference(modReference: $ref) { versions(filter: {limit: 1, order_by: created_at, order: desc}) { id version game_version targets { targetName hash } } } }", variables: {ref: $ref}}')
            resp=$(curl -fsS --max-time 30 -A ficsit-mod-pin -H 'Content-Type: application/json' -d "$query" https://api.ficsit.app/v2/query)
            echo "$resp" | jq -r --arg ref "$ref" --arg target "$target" '
              .data.getModByReference.versions[0] as $v
              | if $v == null then error("no such mod: \($ref)") else . end
              | ($v.targets[] | select(.targetName == $target) | .hash) as $h
              | "# \($ref) \($v.version) (game \($v.game_version))\nficsitMods.\($ref) = { versionId = \"\($v.id)\"; sha256 = \"\($h)\";" + (if $target == "LinuxServer" then "" else " target = \"\($target)\";" end) + " };"'
          '';
        };

      nixosModules.default =
        {
          config,
          lib,
          pkgs,
          ...
        }:
        with lib;
        let
          cfg = config.services.steamcmd-servers;
          enabledServers = filterAttrs (_: s: s.enable) cfg;

          # Wrap any executable with steam-run so it sees the FHS layout / 32-bit
          # libs that prebuilt Steam game-server binaries expect.
          runner = serverCfg: if serverCfg.useSteamRun then "${pkgs.steam-run}/bin/steam-run" else "";

          # A Satisfactory mod from ficsit.app, unpacked. The repository
          # publishes each target zip's sha256, so pins match it directly.
          fetchFicsitMod =
            reference: m:
            pkgs.runCommand "ficsit-mod-${reference}-${m.versionId}"
              {
                nativeBuildInputs = [ pkgs.unzip ];
                src = pkgs.fetchurl {
                  name = "${reference}-${m.versionId}-${m.target}.zip";
                  url = "https://api.ficsit.app/v1/version/${m.versionId}/${m.target}/download";
                  sha256 = m.sha256;
                };
              }
              ''
                mkdir -p $out
                unzip -q $src -d $out
              '';
        in
        {
          options.services.steamcmd-servers = mkOption {
            default = { };
            description = "SteamCMD-installed dedicated server instances";
            type = types.attrsOf (
              types.submodule (
                { name, config, ... }:
                {
                  options = {
                    enable = mkEnableOption "this SteamCMD server instance";

                    preset = mkOption {
                      type = types.nullOr (types.enum (attrNames presets));
                      default = null;
                      description = ''
                        Use a built-in preset as defaults for this server. Any
                        option you set explicitly still overrides the preset's
                        value for that field.
                      '';
                    };

                    appId = mkOption {
                      type = types.int;
                      description = "Steam App ID of the dedicated server to install (e.g. 2394010 for Palworld).";
                    };

                    executable = mkOption {
                      type = types.str;
                      description = "Server executable, relative to the install directory (e.g. \"PalServer.sh\").";
                    };

                    args = mkOption {
                      type = types.listOf types.str;
                      default = [ ];
                      description = "Arguments passed to the server executable.";
                    };

                    workingSubdir = mkOption {
                      type = types.str;
                      default = "";
                      description = "Working directory for the server, relative to the install dir. Empty = install dir itself.";
                    };

                    betaBranch = mkOption {
                      type = types.nullOr types.str;
                      default = null;
                      description = "Optional Steam beta branch (-beta <branch>).";
                    };

                    betaPassword = mkOption {
                      type = types.nullOr types.str;
                      default = null;
                      description = "Optional beta branch password (-betapassword <pw>).";
                    };

                    autoUpdate = mkOption {
                      type = types.bool;
                      default = true;
                      description = "Run steamcmd app_update on every service start.";
                    };

                    openFirewall = mkOption {
                      type = types.bool;
                      default = false;
                      description = "Open tcpPorts/udpPorts on the global firewall.";
                    };

                    tcpPorts = mkOption {
                      type = types.listOf types.port;
                      default = [ ];
                      description = "TCP ports this server listens on (opened globally if openFirewall is true).";
                    };

                    udpPorts = mkOption {
                      type = types.listOf types.port;
                      default = [ ];
                      description = "UDP ports this server listens on (opened globally if openFirewall is true).";
                    };

                    tailscaleTcpPorts = mkOption {
                      type = types.listOf types.port;
                      default = [ ];
                      description = "TCP ports to open only on the tailscale0 interface (e.g. RCON).";
                    };

                    tailscaleUdpPorts = mkOption {
                      type = types.listOf types.port;
                      default = [ ];
                      description = "UDP ports to open only on the tailscale0 interface.";
                    };

                    environment = mkOption {
                      type = types.attrsOf types.str;
                      default = { };
                      description = "Extra environment variables passed to the server process.";
                    };

                    extraPackages = mkOption {
                      type = types.listOf types.package;
                      default = [ ];
                      description = "Extra packages to put on PATH for this server.";
                    };

                    useSteamRun = mkOption {
                      type = types.bool;
                      default = true;
                      description = "Wrap the executable with steam-run for FHS compatibility.";
                    };

                    preStartScript = mkOption {
                      type = types.lines;
                      default = "";
                      description = "Extra shell run as the server user before launch (cwd = install dir).";
                    };

                    mods = mkOption {
                      type = types.attrsOf types.path;
                      default = { };
                      example = literalExpression ''{ "Mods/MyMod" = pkgs.fetchzip { ... }; }'';
                      description = ''
                        Files or directories copied into the install dir before
                        each start. The key is the destination relative to the
                        install dir. Paths placed here are managed: dropping one
                        from the config removes it from the install dir again.
                        Works for any game whose mods are files in its install.
                      '';
                    };

                    ficsitMods = mkOption {
                      type = types.attrsOf (
                        types.submodule {
                          options = {
                            versionId = mkOption {
                              type = types.str;
                              description = "ficsit.app version id (not the semver).";
                            };
                            sha256 = mkOption {
                              type = types.str;
                              description = "sha256 of the target's zip, as ficsit.app lists it.";
                            };
                            target = mkOption {
                              type = types.str;
                              default = "LinuxServer";
                              description = "ficsit.app build target.";
                            };
                          };
                        }
                      );
                      default = { };
                      description = ''
                        Satisfactory mods from ficsit.app, keyed by mod reference
                        (e.g. "SML", "FicsItNetworks"), installed into
                        FactoryGame/Mods/<reference>. Mods need SML itself listed
                        too, and players need the same mods (Satisfactory Mod
                        Manager). `ficsit-mod-pin <reference>` prints an entry.
                      '';
                    };
                  };

                  # Apply preset values via mkDefault so per-server config still
                  # wins. Keys must be enumerated statically — making the set of
                  # defined attributes depend on `config.preset` causes infinite
                  # recursion in the module system.
                  config =
                    let
                      preset = if config.preset != null then presets.${config.preset} else { };
                      presetableOptions = [
                        "appId"
                        "executable"
                        "args"
                        "workingSubdir"
                        "betaBranch"
                        "betaPassword"
                        "autoUpdate"
                        "openFirewall"
                        "tcpPorts"
                        "udpPorts"
                        "tailscaleTcpPorts"
                        "tailscaleUdpPorts"
                        "environment"
                        "extraPackages"
                        "useSteamRun"
                        "preStartScript"
                      ];
                    in
                    genAttrs presetableOptions (n: mkIf (preset ? ${n}) (mkDefault preset.${n}))
                    // {
                      mods = mapAttrs' (
                        ref: m: nameValuePair "FactoryGame/Mods/${ref}" (fetchFicsitMod ref m)
                      ) config.ficsitMods;
                    };
                }
              )
            );
          };

          config = mkIf (enabledServers != { }) {
            assertions = flatten (
              mapAttrsToList (
                name: s:
                map (dest: {
                  assertion =
                    dest != "" && !(hasPrefix "/" dest) && !(elem ".." (splitString "/" dest));
                  message = "services.steamcmd-servers.${name}.mods: \"${dest}\" must be a relative path inside the install dir.";
                }) (attrNames s.mods)
              ) enabledServers
            );

            users.users.steam = {
              isSystemUser = true;
              group = "steam";
              home = "/srv/steamcmd";
              createHome = true;
            };
            users.groups.steam = { };

            # Members can attach to running screen consoles without a password.
            users.groups.steam-admin = { };

            security.sudo.extraRules = [
              {
                groups = [ "steam-admin" ];
                runAs = "steam";
                commands = [
                  {
                    command = "${pkgs.screen}/bin/screen -r steam-*";
                    options = [ "NOPASSWD" ];
                  }
                ];
              }
            ];

            nixpkgs.config.allowUnfree = true;

            networking.firewall.allowedTCPPorts = lib.flatten (
              mapAttrsToList (_: s: s.tcpPorts) (filterAttrs (_: s: s.openFirewall) enabledServers)
            );
            networking.firewall.allowedUDPPorts = lib.flatten (
              mapAttrsToList (_: s: s.udpPorts) (filterAttrs (_: s: s.openFirewall) enabledServers)
            );

            networking.firewall.interfaces.tailscale0 = {
              allowedTCPPorts = lib.flatten (mapAttrsToList (_: s: s.tailscaleTcpPorts) enabledServers);
              allowedUDPPorts = lib.flatten (mapAttrsToList (_: s: s.tailscaleUdpPorts) enabledServers);
            };

            systemd.tmpfiles.rules = [
              "d /srv/steamcmd 2770 steam steam-admin -"
            ]
            ++ (mapAttrsToList (name: _: "d /srv/steamcmd/${name} 2770 steam steam-admin -") enabledServers);

            systemd.services = mapAttrs' (
              name: serverCfg:
              let
                serverDir = "/srv/steamcmd/${name}";
                workDir =
                  if serverCfg.workingSubdir == "" then serverDir else "${serverDir}/${serverCfg.workingSubdir}";

                betaArgs =
                  lib.optionalString (serverCfg.betaBranch != null) " -beta ${serverCfg.betaBranch}"
                  + lib.optionalString (serverCfg.betaPassword != null) " -betapassword ${serverCfg.betaPassword}";

                updateScript = pkgs.writeShellScript "steamcmd-update-${name}" ''
                  set -e
                  exec ${pkgs.steamcmd}/bin/steamcmd \
                    +force_install_dir ${serverDir} \
                    +login anonymous \
                    +app_update ${toString serverCfg.appId}${betaArgs} validate \
                    +quit
                '';

                argString = lib.concatStringsSep " " (map lib.escapeShellArg serverCfg.args);

                # Paths installed last time are listed in the manifest, so a mod
                # dropped from the config is removed rather than left behind.
                modsScript = pkgs.writeShellScript "steamcmd-mods-${name}" ''
                  set -eu
                  cd ${serverDir}
                  manifest=.steamcmd-flake-mods
                  if [ -f "$manifest" ]; then
                    while IFS= read -r p; do
                      if [ -n "$p" ]; then rm -rf -- "./$p"; fi
                    done < "$manifest"
                  fi
                  : > "$manifest"
                  ${lib.concatStrings (
                    mapAttrsToList (dest: src: ''
                      mkdir -p -- "$(dirname -- ${escapeShellArg dest})"
                      cp -rL --no-preserve=ownership -- ${src} ${escapeShellArg dest}
                      chmod -R ug+w -- ${escapeShellArg dest}
                      printf '%s\n' ${escapeShellArg dest} >> "$manifest"
                    '') serverCfg.mods
                  )}
                '';
              in
              nameValuePair "steamcmd-${name}" {
                description = "SteamCMD dedicated server (${name}, appid ${toString serverCfg.appId})";
                wantedBy = [ "multi-user.target" ];
                after = [ "network-online.target" ];
                wants = [ "network-online.target" ];

                path = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.screen
                  pkgs.steamcmd
                ]
                ++ lib.optional serverCfg.useSteamRun pkgs.steam-run
                ++ serverCfg.extraPackages;

                environment = serverCfg.environment;

                preStart = ''
                  mkdir -p ${serverDir}
                  ${lib.optionalString (serverCfg.workingSubdir != "") "mkdir -p ${workDir}"}

                  ${lib.optionalString serverCfg.autoUpdate ''
                    ${updateScript}
                  ''}

                  ${modsScript}

                  cd ${workDir}
                  ${serverCfg.preStartScript}
                '';

                script = ''
                  cd ${workDir}
                  exec ${pkgs.screen}/bin/screen -DmS steam-${name} \
                    ${runner serverCfg} ${serverDir}/${serverCfg.executable} ${argString}
                '';

                serviceConfig = {
                  User = "steam";
                  Group = "steam";
                  WorkingDirectory = serverDir;
                  Restart = "always";
                  RestartSec = "10s";
                  TimeoutStartSec = "30min"; # steamcmd downloads can take a while
                  TimeoutStopSec = "60s";
                  KillSignal = "SIGTERM";
                };
              }
            ) enabledServers;

            environment.systemPackages =
              (mapAttrsToList (
                name: _:
                pkgs.writeShellScriptBin "console-${name}" ''
                  while true; do
                    TERM=xterm sudo -u steam ${pkgs.screen}/bin/screen -r steam-${name}
                    echo "Screen session detached or unavailable, retrying in 3 seconds..."
                    sleep 3
                  done
                ''
              ) enabledServers)
              ++ (mapAttrsToList (
                name: _:
                pkgs.writeShellScriptBin "edit-${name}" ''
                  cd /srv/steamcmd/${name}
                  exec ''${EDITOR:-nano} .
                ''
              ) enabledServers);
          };
        };
    };
}
