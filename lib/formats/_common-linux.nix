{
  lib,
  deps,
  desktop,
  services,
  ...
}:

let
  fileAssociations = import ../file-associations.nix { inherit lib; };
  appstream = import ../appstream.nix { inherit lib; };
  accounts = import ../accounts.nix { inherit lib; };

  # Formats that install into the system (archives carry the file for
  # whoever unpacks them into /); flatpak and snap reuse the staged tree
  # but cannot create accounts.
  shipsSysusers =
    meta:
    builtins.elem meta.format [
      "deb"
      "rpm"
      "archlinux"
      "tar.gz"
      "tar.xz"
      "tar.zst"
    ];

  writeSysusers =
    meta: stage:
    let
      conf = accounts.sysusersConf meta;
      dest = "${stage}${accounts.sysusersPath meta}";
    in
    lib.optionalString (shipsSysusers meta && conf != null) ''
      mkdir -p "$(dirname "${dest}")"
      cat > "${dest}" <<'SYSUSERS_EOF'
      ${conf}
      SYSUSERS_EOF
      chmod 644 "${dest}"
    '';

  hasSysusers = meta: shipsSysusers meta && accounts.sysusersConf meta != null;

  systemdRenderedUnits = meta: map services.renderSystemd meta.services;

  writeSystemdUnits =
    meta: destDir:
    let
      rendered = systemdRenderedUnits meta;
      writeOne = i: u: ''
        cat > "${destDir}/${u.filename}" <<'UNIT_${toString i}_EOF'
        ${u.content}
        UNIT_${toString i}_EOF
        chmod 644 "${destDir}/${u.filename}"
      '';
    in
    lib.optionalString (rendered != [ ]) ''
      mkdir -p "${destDir}"
      ${lib.concatStrings (lib.imap1 writeOne rendered)}
    '';

  writeDesktopEntries =
    meta: stage:
    let
      writeOne = i: e: ''
        cat > "${stage}/usr/share/applications/${e.filename}" <<'DESKTOP_${toString i}_EOF'
        ${e.content}
        DESKTOP_${toString i}_EOF
        chmod 644 "${stage}/usr/share/applications/${e.filename}"
        ${lib.optionalString (e.iconPath != null) ''
          mkdir -p "${stage}/usr/share/icons/hicolor/512x512/apps"
          cp "${e.iconPath}" \
             "${stage}/usr/share/icons/hicolor/512x512/apps/${
               if e.iconName != null then e.iconName else e.name
             }.png" || true
        ''}
      '';
    in
    lib.optionalString (meta.desktopEntries != [ ]) ''
      mkdir -p "${stage}/usr/share/applications"
      ${lib.concatStrings (lib.imap1 writeOne (map desktop.renderEntry (desktopEntriesOf meta)))}
    '';

  # Desktop entries without an explicit `icon` point at `info.icon`; those
  # without `mimeTypes` take the ones of `info.fileAssociations`.
  desktopEntriesOf =
    meta:
    map (
      e:
      fileAssociations.withMimeTypes meta (
        if meta.iconSet != null && (e.icon or null) == null then e // { icon = meta.iconName; } else e
      )
    ) meta.desktopEntries;

  # shared-mime-info package for the types the app defines.
  writeMimePackage =
    meta: stage:
    let
      xml = fileAssociations.mimePackage meta;
      dest = "${stage}${fileAssociations.mimePackagePath meta}";
    in
    lib.optionalString (xml != null) ''
      mkdir -p "$(dirname "${dest}")"
      cat > "${dest}" <<'MIME_PACKAGE_EOF'
      ${xml}
      MIME_PACKAGE_EOF
      chmod 644 "${dest}"
    '';

  hasMimePackage = meta: fileAssociations.mimePackage meta != null;

  hasMetainfo = appstream.enabled;

  # `info.icon` as hicolor PNGs named `meta.iconName`.
  writeIconTheme =
    meta: stage:
    lib.optionalString (meta.iconSet != null) ''
      for dir in "${meta.iconSet}/hicolor"/*; do
        size=$(basename "$dir")
        mkdir -p "${stage}/usr/share/icons/hicolor/$size/apps"
        cp "$dir/apps/icon.png" "${stage}/usr/share/icons/hicolor/$size/apps/${meta.iconName}.png"
        chmod 644 "${stage}/usr/share/icons/hicolor/$size/apps/${meta.iconName}.png"
      done
    '';

  # Materialise meta.extraFiles into the staged tree. Each entry is
  # `<absolute dest path> = <Nix path | inline string>`. Inline strings are
  # heredoc'd directly to the destination; anything else (Nix path, store
  # path, derivation) coerces via interpolation in the `cp -L` branch below
  # — distinguishing on `isString` (rather than `isPath`) keeps
  # derivation-typed values out of the heredoc path, since interpolating a
  # derivation there would just paste its store path as text, not its
  # contents.
  writeExtraFiles =
    meta: stage:
    let
      entries = meta.extraFiles or { };
      materialise =
        i:
        { name, value }:
        # `${value}` (no `toString`) is what forces Nix to copy a raw
        # filesystem path into the store AND register it as a derivation
        # input, for the non-string branch. Using `toString` returned the
        # filesystem path verbatim, which the sandboxed builder couldn't
        # see — `cp` would fail with `No such file or directory`.
        if builtins.isString value then
          ''
            mkdir -p "$(dirname "${stage}${name}")"
            cat > "${stage}${name}" <<'EXTRAFILE_${toString i}_EOF'
            ${value}
            EXTRAFILE_${toString i}_EOF
            chmod 644 "${stage}${name}"
          ''
        else
          ''
            mkdir -p "$(dirname "${stage}${name}")"
            cp -L "${value}" "${stage}${name}"
            chmod 644 "${stage}${name}"
          '';
    in
    lib.optionalString (entries != { }) (
      lib.concatStrings (lib.imap1 materialise (lib.attrsToList entries))
    );

  # True iff any meta.extraFiles destination lands under a known
  # udev rules directory — triggers a post-install `udevadm reload`.
  hasUdevRules =
    meta:
    lib.any (
      k:
      lib.hasPrefix "/lib/udev/rules.d/" k
      || lib.hasPrefix "/usr/lib/udev/rules.d/" k
      || lib.hasPrefix "/etc/udev/rules.d/" k
    ) (builtins.attrNames (meta.extraFiles or { }));

  udevReloadSnippet =
    meta:
    lib.optionalString (hasUdevRules meta) ''
      if command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload-rules 2>/dev/null || true
        udevadm trigger 2>/dev/null || true
      fi
    '';

  stageLinux =
    {
      drv,
      meta,
      target,
      stage,
    }:
    ''
      base="${stage}/opt/${meta.name}"
      mkdir -p "$base/bin" "$base/share"
      ${lib.optionalString meta.bundleLibs ''mkdir -p "$base/lib"''}

      ${deps.copyBinaries drv "$base/bin"}
      ${lib.optionalString meta.bundleLibs (
        deps.copyLinuxLibs {
          inherit drv;
          binDir = "$base/bin";
          destLibDir = "$base/lib";
          inherit (meta) hostLibs dlopenLibs;
        }
      )}
      ${deps.copyResources drv "$base/share"}

      chmod -R u+w "$base"

      ${deps.verifyStagedBinaries {
        binDir = "$base/bin";
        inherit target;
      }}

      ${deps.patchLinuxBinaries {
        binDir = "$base/bin";
        inherit target;
        keepInterpreter = meta.keepInterpreter;
        setBundledRpath = meta.bundleLibs;
      }}

      ${deps.glibcRequirement {
        dirs = ''"$base/bin" "$base/lib"'';
        floor = meta.glibcFloor;
      }}

      mkdir -p "${stage}/usr/bin"
      # Relative symlinks (`../../opt/<name>/bin/<file>`) resolve both at the
      # staged-tree level (so consumers like snap/flatpak can `cp -L` or
      # dereference safely) and at install-time on the target system, since
      # `/usr/bin/X` and `/opt/<name>/bin/X` keep the same relative distance.
      ${
        if (meta.pathBinaries or null) != null then
          lib.concatMapStringsSep "\n" (bin: ''
            if [ ! -e "$base/bin/${bin}" ]; then
              echo "nix-bundle-app: pathBinaries names ${bin}, which is not in the bundle" >&2
              exit 1
            fi
            ln -srf "$base/bin/${bin}" "${stage}/usr/bin/${bin}"
          '') meta.pathBinaries
        else
          ''
            if [ -x "$base/bin/${meta.name}" ]; then
              ln -srf "$base/bin/${meta.name}" "${stage}/usr/bin/${meta.name}"
            else
              for f in "$base/bin"/*; do
                [ -e "$f" ] || continue
                ln -srf "$f" "${stage}/usr/bin/$(basename "$f")"
              done
            fi
          ''
      }

      ${writeSystemdUnits meta "${stage}/lib/systemd/system"}
      ${writeDesktopEntries meta stage}
      ${writeIconTheme meta stage}
      ${writeMimePackage meta stage}
      ${appstream.write meta stage}
      ${writeExtraFiles meta stage}
      ${writeSysusers meta stage}
    '';

  enabledServiceNames =
    meta: map (u: u.name) (builtins.filter (u: u.enable) (systemdRenderedUnits meta));

  hasServices = meta: meta.services != [ ];

  # Only emit systemctl blocks when there is at least one enabled service
  # to act on — otherwise the `if … then <empty> fi` shell body is a
  # syntax error under dash (Debian's /bin/sh).
  hasEnabledServices = meta: enabledServiceNames meta != [ ];

  # Accounts come first so services that run as them start cleanly; the
  # installing user joins its groups only when `freshInstall` (a shell
  # condition) holds.
  postinstSnippet =
    meta:
    {
      freshInstall ? null,
      # Shell condition true on an upgrade whose old version's services
      # kept running: they restart onto the new binaries.
      upgrade ? null,
    }:
    lib.concatStrings [
      (accounts.linuxEnsure meta)
      (lib.optionalString (freshInstall != null) (accounts.linuxInstallingUser meta freshInstall))
      (lib.optionalString (hasEnabledServices meta) ''
        if command -v systemctl >/dev/null 2>&1; then
          systemctl daemon-reload || true
          ${lib.concatMapStringsSep "\n  " (
            n: ''systemctl enable --now "${n}.service" 2>/dev/null || true''
          ) (enabledServiceNames meta)}
          ${lib.optionalString (upgrade != null) ''
            if ${upgrade}; then
              ${lib.concatMapStringsSep "\n    " (
                n: ''systemctl try-restart "${n}.service" 2>/dev/null || true''
              ) (enabledServiceNames meta)}
            fi
          ''}
        fi
      '')
      (udevReloadSnippet meta)
    ];

  # `removing`: shell condition true only when the package goes away (not
  # on an upgrade, where the new version's post-install runs first on rpm).
  prermSnippet =
    meta:
    {
      removing ? "true",
    }:
    lib.optionalString (hasEnabledServices meta) ''
      if ${removing} && command -v systemctl >/dev/null 2>&1; then
        ${lib.concatMapStringsSep "\n  " (n: ''
          systemctl stop "${n}.service" 2>/dev/null || true
          systemctl disable "${n}.service" 2>/dev/null || true
        '') (enabledServiceNames meta)}
      fi
    '';

  postrmSnippet =
    meta:
    lib.concatStrings [
      (lib.optionalString (hasServices meta) ''
        if command -v systemctl >/dev/null 2>&1; then
          systemctl daemon-reload || true
        fi
      '')
      (udevReloadSnippet meta)
    ];

  # True iff the bundle has any reason to emit maintainer scripts —
  # services (systemctl daemon-reload + enable), udev rules
  # (`udevadm control --reload-rules`) and accounts need post-install hooks.
  needsPostScripts = meta: hasServices meta || hasUdevRules meta || accounts.hasAccounts meta;

  # Destination paths from meta.extraFiles, used by rpm/archlinux to
  # enumerate files in the package manifest.
  extraFilesPaths = meta: builtins.attrNames (meta.extraFiles or { });

  # Top-level directories the staged tree touches, derived from
  # extraFiles + the canonical `opt|usr|lib` set the bundler always
  # writes to. Used by archlinux PKGBUILD `package()` to know which
  # `$srcdir/<top>` trees to copy into `$pkgdir/`.
  stageTopLevelDirs =
    meta:
    let
      base = [
        "opt"
        "usr"
        "lib"
      ];
      fromExtras = map (p: lib.head (lib.splitString "/" (lib.removePrefix "/" p))) (
        extraFilesPaths meta
      );
    in
    lib.unique (base ++ fromExtras);
in
{
  inherit
    stageLinux
    desktopEntriesOf
    writeIconTheme
    writeMimePackage
    hasMimePackage
    hasMetainfo
    hasSysusers
    systemdRenderedUnits
    enabledServiceNames
    hasServices
    hasUdevRules
    needsPostScripts
    postinstSnippet
    prermSnippet
    postrmSnippet
    extraFilesPaths
    stageTopLevelDirs
    ;
}
