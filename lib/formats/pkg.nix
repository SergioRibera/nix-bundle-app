{
  stdenv,
  lib,
  utils,
  services,
  signing,
  format,
  meta,
  target,
  appBundle,
  coreutils,
  gnused,
  gzip,
  cpio,
  bomutils,
  xar,
  ...
}:

let
  outFile = "${meta.name}-${meta.version}-${utils.darwinArch target.arch}.pkg";

  renderedServices = services.renderAllLaunchd meta.services;
  hasServices = renderedServices != [ ];

  accounts = import ../accounts.nix { inherit lib; };
  accountsPreinstall = accounts.darwinPreinstall meta;
  accountsPostinstall = accounts.darwinPostinstall meta;
  hasPreinstall = accountsPreinstall != "";
  # `pathBinaries`: commands linked into /usr/local/bin, on every shell's PATH.
  pathBinaries = if meta.pathBinaries == null then [ ] else meta.pathBinaries;
  hasPostinstall = hasServices || accountsPostinstall != "" || pathBinaries != [ ];
  hasScripts = hasPreinstall || hasPostinstall;

  # When services are present we need files at two roots (/Applications and
  # /Library/LaunchDaemons), so we set install-location="/" and lay them out
  # under those subpaths in the Payload.
  installLocation = if hasServices then "/" else "/Applications";

  pkgInfoXML = ''
    <?xml version="1.0" encoding="utf-8"?>
    <pkg-info format-version="2"
              identifier="${meta.bundleId}"
              version="${meta.version}"
              install-location="${installLocation}"
              auth="root">
      <payload installKBytes="@INSTKB@" numberOfFiles="@NFILES@"/>
      <bundle-version>
        <bundle id="${meta.bundleId}"
                CFBundleIdentifier="${meta.bundleId}"
                path="${
                  if hasServices then "./Applications/${meta.appBundleName}" else "./${meta.appBundleName}"
                }"
                CFBundleVersion="${meta.version}"
                CFBundleShortVersionString="${meta.version}"/>
      </bundle-version>
      <upgrade-bundle>
        <bundle id="${meta.bundleId}"/>
      </upgrade-bundle>
      ${lib.optionalString hasScripts ''
        <scripts>
          ${lib.optionalString hasPreinstall ''<preinstall file="./preinstall"/>''}
          ${lib.optionalString hasPostinstall ''<postinstall file="./postinstall"/>''}
        </scripts>
      ''}
    </pkg-info>
  '';

  # Accounts first, so daemons that run as them load cleanly.
  postinstallText = lib.optionalString hasPostinstall ''
    #!/bin/sh
    # nix-bundle-app: create accounts, load launchd services
    ${accountsPostinstall}
    ${lib.optionalString (pathBinaries != [ ]) ''
      /bin/mkdir -p /usr/local/bin
      ${lib.concatMapStringsSep "\n" (
        bin:
        ''/bin/ln -sf "/Applications/${meta.appBundleName}/Contents/MacOS/${bin}" "/usr/local/bin/${bin}"''
      ) pathBinaries}
    ''}
    ${lib.concatMapStringsSep "\n" (p: ''
      /bin/launchctl load -w "/Library/LaunchDaemons/${p.filename}" 2>/dev/null || true
    '') renderedServices}
    exit 0
  '';

  preinstallText = lib.optionalString hasPreinstall ''
    #!/bin/sh
    ${accountsPreinstall}
    exit 0
  '';
in
stdenv.mkDerivation {
  name = outFile;
  dontUnpack = true;
  nativeBuildInputs = [
    coreutils
    gnused
    gzip
    cpio
    # xar + bomutils on every host so we never fall through to the tar-gzip
    # fallback that Apple's `installer` refuses ("invalid package path").
    # `pkgbuild` is never on the sandboxed build PATH, even on darwin, so
    # we always build the flat pkg by hand.
    bomutils
    xar
  ];

  buildCommand =
    let
      stageRoot = ''
        work=$PWD/build
        root=$work/root
        mkdir -p "$root"
        ${
          if hasServices then
            ''
              mkdir -p "$root/Applications" "$root/Library/LaunchDaemons"
              cp -r "${appBundle}/${meta.appBundleName}" "$root/Applications/"
              ${lib.concatStrings (
                lib.imap1 (i: p: ''
                  cat > "$root/Library/LaunchDaemons/${p.filename}" <<'LAUNCHD_${toString i}_EOF'
                  ${p.content}
                  LAUNCHD_${toString i}_EOF
                  chmod 644 "$root/Library/LaunchDaemons/${p.filename}"
                '') renderedServices
              )}
            ''
          else
            ''
              cp -r "${appBundle}/${meta.appBundleName}" "$root/"
            ''
        }
        chmod -R u+w "$root"
      '';

      # Hand-built flat pkg (PackageInfo/Bom/Payload/Scripts, xar'd together)
      # for when `pkgbuild` isn't available.
      manualFlatPkgBuild = ''
        ${stageRoot}
        flat=$work/flat
        mkdir -p "$flat"

        ( cd "$root" && find . -print | cpio -o --format=odc 2>/dev/null ) \
          | gzip -9 > "$flat/Payload"

        ( ulimit -c 0 && mkbom "$root" "$flat/Bom" 2>/dev/null ) || : > "$flat/Bom"

        nfiles=$( find "$root" | wc -l )
        instkb=$( du -sk "$root" | cut -f1 )

        cat > "$flat/PackageInfo.tpl" <<'PKGINFO_EOF'
        ${pkgInfoXML}
        PKGINFO_EOF
        ${gnused}/bin/sed -i 's/^    //' "$flat/PackageInfo.tpl"
        ${gnused}/bin/sed \
          -e "s/@INSTKB@/$instkb/" \
          -e "s/@NFILES@/$nfiles/" \
          "$flat/PackageInfo.tpl" > "$flat/PackageInfo"
        rm "$flat/PackageInfo.tpl"

        ${lib.optionalString hasScripts ''
          mkdir -p "$work/scripts"
          ${lib.optionalString hasPostinstall ''
            cat > "$work/scripts/postinstall" <<'POSTINSTALL_EOF'
            ${postinstallText}
            POSTINSTALL_EOF
            chmod 755 "$work/scripts/postinstall"
          ''}
          ${lib.optionalString hasPreinstall ''
            cat > "$work/scripts/preinstall" <<'PREINSTALL_EOF'
            ${preinstallText}
            PREINSTALL_EOF
            chmod 755 "$work/scripts/preinstall"
          ''}
          ( cd "$work/scripts" && find . -print | cpio -o --format=odc 2>/dev/null ) \
            | gzip -9 > "$flat/Scripts"
        ''}

        mkdir -p $out
        ( cd "$flat" && xar --compression none -cf "$out/${outFile}" \
            PackageInfo Bom Payload ${lib.optionalString hasScripts "Scripts"} )
      '';

    in
    manualFlatPkgBuild
    + signing.emitSignScript {
      inherit meta format;
      artifactGlob = "*.pkg";
    };

  passthru = {
    info = meta;
    inherit
      target
      format
      outFile
      appBundle
      preinstallText
      postinstallText
      ;
  };
}
