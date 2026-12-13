{
  lib,
  utils,
  desktop,
  signing,
  drv,
  format,
  meta,
  target,
  stdenv,
  squashfsTools,
  coreutils,
  file,
  gnugrep,
  gawk,
  rsync,
  patchelf,
  gnused,
  closureInfo,
  ...
}:

let
  deps = import ../deps.nix {
    inherit
      lib
      utils
      closureInfo
      coreutils
      file
      gawk
      gnugrep
      gnused
      patchelf
      rsync
      ;
  };
  outFile = "${meta.name}-${meta.version}-${target.arch}.AppImage";
  fileAssociations = import ../file-associations.nix { inherit lib; };
  appstream = import ../appstream.nix { inherit lib; };
  mimePackage = fileAssociations.mimePackage meta;

  # Runtime is a ~200KB ELF that mounts the appended squashfs and execs AppRun.
  # AppImage/type2-runtime only publishes to a rolling `continuous` release
  # tag whose assets rotate on every upstream rebuild, so pinning by URL +
  # hash is unsustainable. Instead the current builds are vendored into
  # this repo under `vendor/appimage-runtime/`; refresh with
  # `scripts/update-appimage-runtime.sh` (or by hand via `curl -fsSL
  # https://github.com/AppImage/type2-runtime/releases/download/continuous/runtime-<arch>
  # -o vendor/appimage-runtime/runtime-<arch>`). Downstreams can still
  # bypass the vendored binary with `info.appImageRuntime = …` (a path or
  # a derivation whose outPath is a runnable ELF).
  vendoredRuntime =
    let
      path = ../../vendor/appimage-runtime/runtime-${target.arch};
    in
    if builtins.pathExists path then
      path
    else
      throw "nix-bundle-app: no vendored AppImage runtime for arch '${target.arch}'. Supply info.appImageRuntime or add vendor/appimage-runtime/runtime-${target.arch}.";

  runtime = if meta.appImageRuntime != null then meta.appImageRuntime else vendoredRuntime;

  # AppImage spec requires exactly one top-level .desktop. Use the first
  # user-supplied entry; otherwise synthesize a minimal one from the
  # package's name + summary so the AppImage is still spec-compliant.
  givenEntry =
    if meta.desktopEntries != [ ] then
      builtins.head meta.desktopEntries
    else
      {
        name = meta.displayName;
        # `withMimeTypes` adds `%F` or `%U` when the app opens files or links.
        exec = meta.name;
        comment = if meta.summary != "" then meta.summary else meta.displayName;
        icon = if meta.iconSet != null then meta.iconName else meta.name;
        categories = [ "Utility" ];
        terminal = meta.appImageTerminal;
      };

  # With `info.icon`, entries without an explicit icon use it; without
  # `mimeTypes` they take the ones of `info.fileAssociations`.
  primaryEntry = fileAssociations.withMimeTypes meta (
    if meta.iconSet != null && (givenEntry.icon or null) == null then
      givenEntry // { icon = meta.iconName; }
    else
      givenEntry
  );

  renderedDesktop = desktop.renderEntry primaryEntry;

  appRun = ''
    #!/bin/sh
    HERE="$(dirname -- "$(readlink -f -- "$0")")"
    export LD_LIBRARY_PATH="$HERE/usr/lib:$LD_LIBRARY_PATH"
    export PATH="$HERE/usr/bin:$PATH"
    export XDG_DATA_DIRS="$HERE/usr/share:''${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
    exec "$HERE/usr/bin/${meta.name}" "$@"
  '';
in
stdenv.mkDerivation {
  name = outFile;
  dontUnpack = true;
  nativeBuildInputs = [
    squashfsTools
    coreutils
    file
    gnugrep
    rsync
    patchelf
    gnused
  ];

  buildCommand = ''
    AppDir=$PWD/${meta.name}.AppDir
    mkdir -p "$AppDir/usr/bin" "$AppDir/usr/lib" "$AppDir/usr/share"

    ${deps.copyBinaries drv "$AppDir/usr/bin"}
    ${deps.copyLinuxLibs {
      inherit drv;
      binDir = "$AppDir/usr/bin";
      destLibDir = "$AppDir/usr/lib";
      inherit (meta) hostLibs dlopenLibs;
    }}
    ${deps.copyResources drv "$AppDir/usr/share"}

    chmod -R u+w "$AppDir"
    ${deps.verifyStagedBinaries {
      binDir = "$AppDir/usr/bin";
      inherit target;
    }}
    ${deps.patchLinuxBinaries {
      binDir = "$AppDir/usr/bin";
      inherit target;
      keepInterpreter = meta.keepInterpreter;
      # AppImage always bundles libs in the squashed image, so RPATH
      # must point at the bundled tree regardless of `meta.bundleLibs`.
      setBundledRpath = true;
    }}

    cat > "$AppDir/${meta.name}.desktop" <<'DESKTOP_EOF'
    ${renderedDesktop.content}
    DESKTOP_EOF
    ${lib.optionalString (mimePackage != null) ''
      # Read by desktop integrators (appimaged, Gear Lever) on install.
      mkdir -p "$AppDir/usr/share/mime/packages"
      cat > "$AppDir${fileAssociations.mimePackagePath meta}" <<'MIME_PACKAGE_EOF'
      ${mimePackage}
      MIME_PACKAGE_EOF
    ''}
    ${appstream.write meta "$AppDir"}

    ${lib.optionalString (meta.iconSet != null) ''
      cp "${meta.iconSet}/hicolor/256x256/apps/icon.png" "$AppDir/${primaryEntry.icon}.png"
      ( cd "$AppDir" && ln -sf "${primaryEntry.icon}.png" .DirIcon )
      for dir in "${meta.iconSet}/hicolor"/*; do
        size=$(basename "$dir")
        mkdir -p "$AppDir/usr/share/icons/hicolor/$size/apps"
        cp "$dir/apps/icon.png" "$AppDir/usr/share/icons/hicolor/$size/apps/${meta.iconName}.png"
      done
    ''}
    ${lib.optionalString (meta.iconSet == null && renderedDesktop.iconPath != null) ''
      cp "${renderedDesktop.iconPath}" "$AppDir/${meta.name}.png" || true
      ( cd "$AppDir" && ln -sf "${meta.name}.png" .DirIcon )
    ''}
    ${lib.optionalString (meta.iconSet == null) ''
      if [ ! -e "$AppDir/${meta.name}.png" ]; then
        # 1x1 transparent PNG so appimagetool spec is satisfied
        ${coreutils}/bin/printf '\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\rIDATx\x9cc\xfc\xff\xff?\x00\x05\xfe\x02\xfe\xa3\x3e\x8a\xcc\x00\x00\x00\x00IEND\xaeB`\x82' > "$AppDir/${meta.name}.png"
        ( cd "$AppDir" && ln -sf "${meta.name}.png" .DirIcon )
      fi
    ''}

    # Must NOT use writeShellScript here: it injects a `/nix/store/...-bash`
    # shebang that dies on any non-Nix host. AppRun needs the portable
    # `#!/bin/sh` line already baked into `appRun`.
    cat > "$AppDir/AppRun" <<'APPRUN_EOF'
    ${appRun}
    APPRUN_EOF
    chmod +x "$AppDir/AppRun"

    mksquashfs "$AppDir" payload.squashfs \
      -root-owned -noappend -comp zstd -all-root \
      -no-progress -no-xattrs

    mkdir -p $out
    cat ${runtime} payload.squashfs > "$out/${outFile}"
    chmod +x "$out/${outFile}"

    ${signing.emitSignScript {
      inherit meta format;
      artifactGlob = "*.AppImage";
    }}
  '';

  passthru = {
    info = meta;
    inherit target format runtime;
    inherit outFile;
  };
}
