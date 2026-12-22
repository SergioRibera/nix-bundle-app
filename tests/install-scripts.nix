# `installScripts` with several products named by entries (no bundle is
# built), run against a local release directory: the product argument
# picks the artifact, SHA256SUMS is required and checked. Plus the linux
# `pathBinaries` and `conflicts` options.
{ helpers }:

let
  inherit (helpers)
    drv
    info
    pkgs
    canRpm
    ;
  inherit (pkgs) lib;

  scripts = helpers.bundler.installScripts;

  msiOnPath = helpers.bundler.bundle {
    drv = helpers.drvWin;
    format = "msi";
    target = {
      arch = "x86_64";
      os = "windows";
    };
    info = info // {
      windows.addToPath = true;
    };
  };

  # Two products; `tool` has a tar.gz for the host so the script can
  # install it without root.
  hostArch = if pkgs.stdenv.hostPlatform.isAarch64 then "aarch64" else "x86_64";
  hostOs = if pkgs.stdenv.hostPlatform.isDarwin then "darwin" else "linux";
  installers = scripts {
    releaseUrl = "file://@RELEASE@/v\${VERSION}";
    version = "1.2.3";
    defaultProduct = "app";
    # Shared ones; `tool` replaces the host's with its own.
    notices = {
      windows = "Windows builds are a preview: it's 'not' final";
      ${hostOs} = "shared host notice";
    };
    products = {
      app = {
        name = "demo-app";
        displayName = "Demo App";
        entries = [
          {
            arch = hostArch;
            os = hostOs;
            format = "tar.gz";
            outFile = "demo-app-1.2.3-${hostArch}.tar.gz";
          }
          {
            arch = "x86_64";
            os = "windows";
            format = "msi";
            outFile = "demo-app-1.2.3-x64.msi";
          }
        ];
      };
      tool = {
        name = "demo-tool";
        notices.${hostOs} = "the tool's ${hostOs} build is a preview";
        entries = [
          {
            arch = hostArch;
            os = hostOs;
            format = "tar.gz";
            outFile = "demo-tool-1.2.3-${hostArch}.tar.gz";
          }
        ];
      };
    };
  };

  pathInfo = info // {
    name = "hello";
    pathBinaries = [ "hello" ];
    conflicts = [ "hello-headless" ];
  };
  deb = helpers.bundler.bundle {
    inherit drv;
    format = "deb";
    info = pathInfo;
  };
  rpm = helpers.bundler.bundle {
    inherit drv;
    format = "rpm";
    info = pathInfo;
  };
  serviceRpm = helpers.bundler.bundle {
    inherit drv;
    format = "rpm";
    info = info // {
      services = [
        {
          name = "hello-agent";
          exec = "/opt/hello/bin/hello";
        }
      ];
    };
  };
in
{
  msi-add-to-path = pkgs.runCommand "msi-add-to-path" { nativeBuildInputs = [ pkgs.msitools ]; } ''
    set -eu
    f=$(echo ${msiOnPath}/*.msi)
    msiinfo export "$f" Environment > env
    cat env
    grep -q 'PATH.*\[INSTALLFOLDER\]' env
    mkdir -p $out
    echo ok > $out/result
  '';

  install-scripts-products =
    pkgs.runCommand "install-scripts-products"
      {
        nativeBuildInputs = [
          pkgs.curl
          pkgs.gnutar
          pkgs.gzip
        ];
      }
      ''
        set -eu
        sh -n ${installers}/install.sh
        grep -q 'demo-tool' ${installers}/INSTALL.md
        grep -q '\[string\]\$Product' ${installers}/install.ps1

        rel=$PWD/release/v1.2.3
        mkdir -p "$rel" pkg/app pkg/tool
        printf '#!/bin/sh\necho app\n' > pkg/app/demo-app
        printf '#!/bin/sh\necho tool\n' > pkg/tool/demo-tool
        chmod +x pkg/app/demo-app pkg/tool/demo-tool
        tar -czf "$rel/demo-app-1.2.3-${hostArch}.tar.gz" -C pkg/app .
        tar -czf "$rel/demo-tool-1.2.3-${hostArch}.tar.gz" -C pkg/tool .
        sed "s|@RELEASE@|$PWD/release|" ${installers}/install.sh > install.sh

        export HOME=$PWD/home
        # No SHA256SUMS: refused.
        if sh install.sh tool --dir "$PWD/bin" 2>err; then
          echo "installed without SHA256SUMS" >&2; exit 1
        fi
        grep -q SHA256SUMS err

        (cd "$rel" && sha256sum -- *.tar.gz > SHA256SUMS)
        sh install.sh tool --dir "$PWD/bin" 2>err
        [ "$("$PWD/bin/demo-tool")" = tool ]
        # The product's own notice replaces the shared one for its OS.
        grep -qx "note: the tool's ${hostOs} build is a preview" err
        if grep -q "shared host notice" err; then exit 1; fi
        # The default product, with the shared notice.
        sh install.sh --dir "$PWD/bin" 2>err
        [ "$("$PWD/bin/demo-app")" = app ]
        grep -qx 'note: shared host notice' err
        # Windows notices reach install.ps1 (quotes doubled) and INSTALL.md.
        grep -qF "'app' { return 'Windows builds are a preview: it'''s '''not''' final' }" ${installers}/install.ps1
        grep -qF 'Write-Warning $Notice' ${installers}/install.ps1
        grep -qF "app on Windows: Windows builds are a preview: it's 'not' final" ${installers}/INSTALL.md
        grep -qF "tool on ${
          if hostOs == "darwin" then "Darwin" else "Linux"
        }: the tool's" ${installers}/INSTALL.md
        # `tool` ships nothing for Windows, so it gets no Windows notice.
        if grep -q "tool on Windows" ${installers}/INSTALL.md; then exit 1; fi
        if grep -q "'tool' { return" ${installers}/install.ps1; then exit 1; fi
        sh install.sh --list | grep -q 'tool .* tar.gz -> demo-tool-1.2.3'
        if sh install.sh nope 2>err; then exit 1; fi
        grep -q "unknown product" err

        # A tampered artifact: refused.
        echo tampered >> "$rel/demo-tool-1.2.3-${hostArch}.tar.gz"
        if sh install.sh tool --dir "$PWD/bin2" 2>err; then
          echo "installed a tampered artifact" >&2; exit 1
        fi
        grep -q "SHA256 mismatch" err
        [ ! -e "$PWD/bin2/demo-tool" ]

        # Not listed: refused.
        (cd "$rel" && sha256sum -- demo-app-*.tar.gz > SHA256SUMS)
        if sh install.sh tool --dir "$PWD/bin3" 2>err; then exit 1; fi
        grep -q "not listed" err

        mkdir -p $out
        echo ok > $out/result
      '';

  path-binaries-conflicts-deb =
    pkgs.runCommand "path-binaries-conflicts-deb" { nativeBuildInputs = [ pkgs.dpkg ]; }
      ''
        set -eu
        f=$(echo ${deb}/*.deb)
        dpkg-deb -f "$f" Conflicts | grep -qx 'hello-headless'
        dpkg-deb -c "$f" | grep -q './usr/bin/hello -> ../../opt/hello/bin/hello'
        mkdir -p $out
        echo ok > $out/result
      '';
}
// lib.optionalAttrs canRpm {
  path-binaries-conflicts-rpm =
    pkgs.runCommand "path-binaries-conflicts-rpm" { nativeBuildInputs = [ pkgs.rpm ]; }
      ''
        set -eu
        f=$(echo ${rpm}/*.rpm)
        rpm -qp --conflicts "$f" | grep -qx 'hello-headless'
        mkdir -p $out
        echo ok > $out/result
      '';

  # rpm runs the new %post before the old %preun on an upgrade: the old
  # one must not stop the service then, and the new one restarts it.
  service-upgrade-rpm = pkgs.runCommand "service-upgrade-rpm" { nativeBuildInputs = [ pkgs.rpm ]; } ''
    set -eu
    f=$(echo ${serviceRpm}/*.rpm)
    rpm -qp --scripts "$f" > scripts
    cat scripts
    grep -q 'if \[ "$1" = 0 \] && command -v systemctl' scripts
    grep -q 'if \[ "$1" -ge 2 \]; then' scripts
    grep -q 'systemctl try-restart "hello-agent.service"' scripts
    mkdir -p $out
    echo ok > $out/result
  '';
}
