# `info.istmoServices`: the desktop services file istmo-build writes, imported
# as `info.services`. The renders are compared with committed files and,
# where the formats allow it, with istmo's own renders of the same contracts
# (tests/fixtures/istmo, copied from istmo-build's goldens); bad files must
# fail evaluation with a message naming the service and the field.
{ helpers }:

let
  inherit (helpers)
    drv
    drvWin
    e2e
    info
    pkgs
    ;
  inherit (pkgs) lib;

  utils = import ../lib/utils.nix { inherit lib; };
  services = import ../lib/services.nix { inherit lib utils; };
  infoLib = import ../lib/info.nix { inherit lib utils; };

  fixtures = ./fixtures/istmo;
  servicesJson = fixtures + "/desktop-services.json";
  parsed = builtins.fromJSON (builtins.readFile servicesJson);

  # Native entries keep working next to imported ones.
  native = {
    name = "hello-agent";
    exec = "/opt/hello/bin/hello --daemon";
    description = "demo";
  };

  metaFor =
    format: target:
    infoLib.normalize (
      info
      // {
        services = [ native ];
        istmoServices = servicesJson;
      }
    ) drv target format;

  linuxMeta = metaFor "deb" {
    arch = "x86_64";
    os = "linux";
  };
  windowsMeta = metaFor "msi" {
    arch = "x86_64";
    os = "windows";
  };
  darwinMeta = metaFor "pkg" {
    arch = "aarch64";
    os = "darwin";
  };

  rendered = pkgs.linkFarm "istmo-services-rendered" (
    lib.mapAttrsToList
      (name: text: {
        inherit name;
        path = pkgs.writeText name text;
      })
      (
        lib.listToAttrs (
          map (u: lib.nameValuePair u.filename u.content) (services.renderAllSystemd linuxMeta.services)
          ++ map (p: lib.nameValuePair p.filename p.content) (services.renderAllLaunchd darwinMeta.services)
        )
        // {
          # NSIS: batch files next to the binaries in $INSTDIR.
          "install-services.bat" = services.renderWindowsBundleBat windowsMeta.services {
            binDir = "%~dp0";
          };
          "uninstall-services.bat" = services.renderWindowsUninstallBat windowsMeta.services;
          # MSI: <ServiceInstall> rows and the batch file for what they cannot hold.
          "msi-services.wxs" =
            lib.concatMapStringsSep "\n" services.renderMsiServiceInstall windowsMeta.services + "\n";
          "configure-services.bat" = services.renderMsiConfigureBat windowsMeta.services;
        }
      )
  );

  # The coordinator again, with a binary the hello payload has, so the MSI
  # attaches the service to it. Passed parsed: a generated file would be
  # read during evaluation.
  helloServices = parsed // {
    services = [ ((builtins.head parsed.services) // { exec_path = "/usr/bin/hello"; }) ];
  };

  coordinator = builtins.head parsed.services;
  withCoordinator = f: parsed // { services = [ (f coordinator) ] ++ builtins.tail parsed.services; };

  # Each file must fail evaluation with a message holding `expect`.
  badFiles = [
    {
      name = "unknown-top-key";
      json = parsed // {
        generator = "x";
      };
      expect = "file: unknown key(s) `generator`";
    }
    {
      name = "format";
      json = parsed // {
        format = "something-else";
      };
      expect = ''format: expected "istmo-desktop-services", got "something-else"'';
    }
    {
      name = "version";
      json = parsed // {
        version = 2;
      };
      expect = "version: 2 is not supported";
    }
    {
      name = "user-scope";
      json = withCoordinator (s: s // { scope = "user"; });
      expect = ''service "dev.acequia.coordinator": scope: per-user services are not supported'';
    }
    {
      name = "unknown-nested-key";
      json = withCoordinator (
        s:
        s
        // {
          systemd = s.systemd // {
            hardening = s.systemd.hardening // {
              protect_proc = "invisible";
            };
          };
        }
      );
      expect = ''service "dev.acequia.coordinator": systemd.hardening: unknown key(s) `protect_proc`'';
    }
    {
      name = "missing-key";
      json = withCoordinator (s: removeAttrs s [ "stop_timeout_seconds" ]);
      expect = ''service "dev.acequia.coordinator": missing key(s) `stop_timeout_seconds`'';
    }
    {
      name = "arg-with-space";
      json = withCoordinator (
        s:
        s
        // {
          args = [
            "--config"
            "/etc/my app.toml"
          ];
        }
      );
      expect = ''service "dev.acequia.coordinator": args[1]: "/etc/my app.toml" cannot be written to an `exec` string'';
    }
    {
      name = "wrong-type";
      json = withCoordinator (s: s // { restart_delay_ms = "5s"; });
      expect = ''service "dev.acequia.coordinator": restart_delay_ms: expected a non-negative integer, got "5s"'';
    }
    {
      name = "extra-clash";
      json = withCoordinator (
        s:
        s
        // {
          systemd = s.systemd // {
            extra = [
              {
                name = "TimeoutStopSec";
                value = "90";
              }
            ];
          };
        }
      );
      expect = ''service "dev.acequia.coordinator": systemd.extra: directive(s) `TimeoutStopSec` are already written'';
    }
    {
      name = "duplicate-env";
      json = withCoordinator (
        s:
        s
        // {
          env = s.env ++ [
            {
              name = "XDG_STATE_HOME";
              value = "/tmp";
            }
          ];
        }
      );
      expect = ''service "dev.acequia.coordinator": env: variable(s) `XDG_STATE_HOME` set twice'';
    }
    {
      name = "duplicate-label";
      json = parsed // {
        services = [
          coordinator
          coordinator
        ];
      };
      expect = "services: label(s) `dev.acequia.coordinator` declared twice";
    }
  ];

  importer = ../lib/istmo-services.nix;
in
{
  istmo-services-render =
    pkgs.runCommand "check-istmo-services-render"
      {
        expected = ./expected/istmo-services;
      }
      ''
        diff -ru "$expected" ${rendered}
        touch $out
      '';

  # Same meaning as istmo's renders: systemd lines per section and launchd
  # dicts compared as sets, Windows registrations field by field.
  istmo-services-match-istmo =
    pkgs.runCommand "check-istmo-services-match-istmo"
      {
        nativeBuildInputs = [ pkgs.python3 ];
        istmo = fixtures;
      }
      ''
        python3 -I ${./istmo-services-compare.py} "$istmo" ${rendered}
        touch $out
      '';

  # Evaluates each bad file with a scratch Nix store and checks the message.
  istmo-services-errors =
    pkgs.runCommand "check-istmo-services-errors"
      {
        nativeBuildInputs = [ pkgs.nix ];
      }
      ''
        export HOME=$TMPDIR NIX_REMOTE= NIX_CONF_DIR=$TMPDIR/etc
        export NIX_STATE_DIR=$TMPDIR/var/nix NIX_LOG_DIR=$TMPDIR/var/log NIX_STORE_DIR=$TMPDIR/store
        nix-store --init
        ${lib.concatMapStrings (c: ''
          echo "case ${c.name}"
          if nix-instantiate --eval --strict --expr \
              'builtins.length ((import ${importer} { lib = import ${pkgs.path}/lib; }).importServices ${pkgs.writeText "${c.name}.json" (builtins.toJSON c.json)})' \
              2> err; then
            echo "${c.name}: evaluation succeeded" >&2; exit 1
          fi
          if ! grep -qF ${lib.escapeShellArg c.expect} err; then
            echo "${c.name}: unexpected error:" >&2; cat err >&2; exit 1
          fi
        '') badFiles}
        # The fixture itself imports.
        test "$(nix-instantiate --eval --strict --expr \
          'builtins.length ((import ${importer} { lib = import ${pkgs.path}/lib; }).importServices ${servicesJson})')" = 2
        touch $out
      '';

  windows-istmo-services-msi = e2e {
    name = "windows-istmo-services-msi";
    format = "msi";
    drv = drvWin;
    info = info // {
      istmoServices = helloServices;
    };
    target = {
      arch = "x86_64";
      os = "windows";
    };
    expect = "hello-*-x64.msi";
    probeInputs = [ pkgs.msitools ];
    assertScript = ''
      svc=$(msiinfo export "$artifact" ServiceInstall | tr -d '\r')
      echo "$svc"
      grep -qP '^svc_dev.acequia.coordinator\tdev.acequia.coordinator\tacequia coordinator\t16\t2\t1\t' <<<"$svc"
      grep -qF 'LocalSystem' <<<"$svc"
      grep -qF -- '--config /etc/acequia-coordinator/coordinator.toml' <<<"$svc"
      actions=$(msiinfo export "$artifact" CustomAction | tr -d '\r')
      grep -F 'ServicesConfigure' <<<"$actions" | grep -qF 'configure-services.bat'
      seq=$(msiinfo export "$artifact" InstallExecuteSequence | tr -d '\r')
      echo "$seq"
      grep -qP '^ServicesConfigure\tNOT REMOVE="ALL"\t' <<<"$seq"
      order() { grep -P "^$1\t" <<<"$seq" | cut -f3; }
      test "$(order InstallServices)" -lt "$(order ServicesConfigure)"
      test "$(order ServicesConfigure)" -lt "$(order StartServices)"
      tmp=$(mktemp -d)
      msiextract -C "$tmp" "$artifact" >/dev/null
      bat=$(find "$tmp" -name configure-services.bat)
      grep -qF 'sc failure "dev.acequia.coordinator" reset= 60 actions= restart/5000/restart/5000/restart/5000' "$bat"
      grep -qF 'sc failureflag "dev.acequia.coordinator" 1' "$bat"
      grep -qF 'XDG_STATE_HOME=/var/lib/acequia-coordinator' "$bat"
    '';
  };
}
