{
  lib,
  utils,
  closureInfo,
  coreutils,
  file,
  gawk,
  gnugrep,
  gnused,
  patchelf,
  rsync,
  # readelf, for the glibc symbol versions of Linux bundles; formats
  # without Linux binaries leave it out.
  binutils-unwrapped ? null,
}:

let
  linuxBaseLibs = [
    "libc"
    "libm"
    "libdl"
    "libpthread"
    "librt"
    "libutil"
    "libresolv"
    "libnsl"
    "libcrypt"
    "libanl"
    "ld-linux"
    "libgcc_s"
    "libthread_db"
  ];

  darwinBaseLibs = [
    "libSystem"
    "libobjc"
    "libc++"
    "libc++abi"
  ];

  closureOf = drv: closureInfo { rootPaths = if builtins.isList drv then drv else [ drv ]; };

  # Shell `case` patterns matching the files a library name prefix stands
  # for: `<prefix>.so*`, `<prefix>-*.so*` and `<prefix>_*.so*`.
  soPrefixPatterns =
    prefixes:
    lib.concatMapStringsSep "|" (
      p:
      let
        q = lib.escapeShellArg p;
      in
      "${q}.so*|${q}-*.so*|${q}_*.so*"
    ) prefixes;

  # Copies what the ELF files in `binDir` load: their `NEEDED` entries,
  # resolved recursively, so each SONAME resolves in `destLibDir`. A
  # SONAME is looked up in the requiring object's RUNPATH first and in the
  # closure's `lib/` dirs after; the libraries nothing links against
  # (sanitizer runtimes, the rest of gcc's lib output, ...) stay out.
  #
  # `hostLibs`: name prefixes left to the target system (`info.hostLibs`);
  # neither copied nor followed.
  # `dlopenLibs`: name prefixes copied from the closure although no
  # `NEEDED` entry names them (`info.dlopenLibs`), plus their own
  # `NEEDED` closure. `hostLibs` wins over them.
  copyLinuxLibs =
    {
      drv,
      binDir,
      destLibDir,
      hostLibs ? [ ],
      dlopenLibs ? [ ],
    }:
    let
      closure = closureOf drv;
    in
    ''
      mkdir -p "${destLibDir}"
      __cl_index=$(mktemp)
      __cl_seen=$(mktemp)
      __cl_origin1='$ORIGIN'
      __cl_origin2='$'"{ORIGIN}"

      # Every shared object of the closure by file name; the first store
      # path listing a name wins.
      while IFS= read -r __cl_path; do
        [ -d "$__cl_path/lib" ] || continue
        for __cl_so in "$__cl_path"/lib/*.so*; do
          [ -f "$__cl_so" ] || continue
          printf '%s\t%s\n' "$(basename "$__cl_so")" "$__cl_so" >> "$__cl_index"
        done
      done < ${closure}/store-paths

      __cl_skip() {
        case "$1" in
          ${soPrefixPatterns (linuxBaseLibs ++ hostLibs)}) return 0 ;;
        esac
        return 1
      }

      # glibc's own directory: its libraries come from the target system.
      __cl_in_glibc() {
        [ -e "$(dirname "$1")/libc.so.6" ]
      }

      __cl_is_elf() {
        case "$(${file}/bin/file -b -L "$1")" in
          *ELF*) return 0 ;;
        esac
        return 1
      }

      __cl_resolve() {
        local soname=$1 obj=$2 origin rpath dir
        origin=$(dirname "$(readlink -f "$obj")")
        rpath=$(${patchelf}/bin/patchelf --print-rpath "$obj" 2>/dev/null || true)
        local IFS=:
        for dir in $rpath; do
          dir=''${dir//"$__cl_origin2"/$origin}
          dir=''${dir//"$__cl_origin1"/$origin}
          if [ -n "$dir" ] && [ -f "$dir/$soname" ]; then
            printf '%s\n' "$dir/$soname"
            return 0
          fi
        done
        ${gawk}/bin/awk -F'\t' -v n="$soname" '$1 == n { print $2; exit }' "$__cl_index"
        return 0
      }

      # One copy per real file, under its own name; SONAMEs and other
      # names pointing at it become relative links.
      __cl_copy() {
        local name=$1 real real_name
        real=$(readlink -f "$2")
        real_name=$(basename "$real")
        if [ ! -e "${destLibDir}/$real_name" ]; then
          cp "$real" "${destLibDir}/$real_name"
          chmod u+w "${destLibDir}/$real_name"
        fi
        if [ "$name" != "$real_name" ] && [ ! -e "${destLibDir}/$name" ]; then
          ln -s "$real_name" "${destLibDir}/$name"
        fi
        return 0
      }

      __cl_visit() {
        local obj=$1 soname path
        for soname in $(${patchelf}/bin/patchelf --print-needed "$obj" 2>/dev/null || true); do
          __cl_skip "$soname" && continue
          ${gnugrep}/bin/grep -qxF -- "$soname" "$__cl_seen" && continue
          printf '%s\n' "$soname" >> "$__cl_seen"
          path=$(__cl_resolve "$soname" "$obj")
          if [ -z "$path" ]; then
            echo "nix-bundle-app: $soname (needed by $(basename "$obj")) is not in the closure; left to the target system" >&2
            continue
          fi
          __cl_in_glibc "$path" && continue
          __cl_copy "$soname" "$path"
          __cl_visit "$path"
        done
        return 0
      }

      ${lib.optionalString (dlopenLibs != [ ]) ''
        while IFS=$'\t' read -r __cl_name __cl_path; do
          case "$__cl_name" in
            ${soPrefixPatterns dlopenLibs}) ;;
            *) continue ;;
          esac
          __cl_skip "$__cl_name" && continue
          __cl_in_glibc "$__cl_path" && continue
          [ -e "${destLibDir}/$__cl_name" ] && continue
          __cl_copy "$__cl_name" "$__cl_path"
          printf '%s\n' "$__cl_name" >> "$__cl_seen"
          if __cl_is_elf "$__cl_path"; then
            __cl_visit "$__cl_path" </dev/null
          fi
        done < "$__cl_index"
      ''}

      for __cl_bin in "${binDir}"/*; do
        [ -f "$__cl_bin" ] || continue
        __cl_is_elf "$__cl_bin" || continue
        __cl_visit "$__cl_bin"
      done
      rm -f "$__cl_index" "$__cl_seen"
    '';

  copyDarwinLibs =
    drv: destLibDir:
    let
      closure = closureOf drv;
    in
    ''
      mkdir -p "${destLibDir}"
      while IFS= read -r path; do
        [ "$path" = "${drv}" ] && continue
        [ -d "$path/lib" ] || continue
        for dylib in "$path"/lib/*.dylib; do
          [ -e "$dylib" ] || continue
          [ -d "$dylib" ] && continue
          bn=$(basename "$dylib")
          skip=0
          ${lib.concatMapStrings (std: ''
            case "$bn" in
              ${std}.dylib*|${std}.*.dylib*) skip=1 ;;
            esac
          '') darwinBaseLibs}
          [ $skip -eq 1 ] && continue
          if [ ! -e "${destLibDir}/$bn" ]; then
            cp -P "$dylib" "${destLibDir}/$bn"
            chmod u+w "${destLibDir}/$bn" 2>/dev/null || true
          fi
        done
      done < ${closure}/store-paths
    '';

  copyWindowsDlls =
    drv: destDir:
    let
      closure = closureOf drv;
    in
    ''
      mkdir -p "${destDir}"
      while IFS= read -r path; do
        for dll in "$path"/bin/*.dll "$path"/lib/*.dll; do
          [ -e "$dll" ] || continue
          bn=$(basename "$dll")
          if [ ! -e "${destDir}/$bn" ]; then
            cp "$dll" "${destDir}/$bn"
            chmod u+w "${destDir}/$bn" 2>/dev/null || true
          fi
        done
      done < ${closure}/store-paths
    '';

  patchLinuxBinaries =
    {
      binDir,
      target,
      keepInterpreter,
      setBundledRpath ? true,
    }:
    let
      interp = utils.linuxInterp target.arch;
    in
    ''
      for bin in ${binDir}/*; do
        [ -f "$bin" ] || continue
        if ${file}/bin/file -b "$bin" | ${gnugrep}/bin/grep -q "ELF"; then
          if ${patchelf}/bin/patchelf --print-interpreter "$bin" >/dev/null 2>&1; then
            ${lib.optionalString (!keepInterpreter && interp != null) ''
              ${patchelf}/bin/patchelf --set-interpreter "${interp}" "$bin" || true
            ''}
            ${
              if setBundledRpath then
                ''${patchelf}/bin/patchelf --set-rpath '$ORIGIN/../lib' "$bin" || true''
              else
                # bundleLibs=false: clear the embedded RPATH so the dynamic
                # loader falls through to the system path. Without this
                # patchelf may have stamped a /nix/store path from the
                # source derivation, which doesn't exist on the target.
                ''${patchelf}/bin/patchelf --remove-rpath "$bin" || true''
            }
          fi
        fi
      done
    '';

  # The highest `GLIBC_` symbol version any ELF file under `dirs` (shell
  # words) requires, in `$__glibc_needed` (empty when none requires one),
  # and the version the package declares, in `$__glibc_declared`: `floor`
  # when set, else the one found. With `floor`, a file requiring a newer
  # version fails the build, naming the file and its symbols: the target
  # system's glibc is what runs the binaries, and a newer symbol version
  # makes them fail to start there.
  glibcRequirement =
    {
      dirs,
      floor ? null,
    }:
    let
      readelf = "${binutils-unwrapped}/bin/readelf";
    in
    ''
      __gr_report=$(mktemp)
      for __gr_dir in ${dirs}; do
        [ -d "$__gr_dir" ] || continue
        while IFS= read -r -d "" __gr_f; do
          ${file}/bin/file -b "$__gr_f" | ${gnugrep}/bin/grep -q "ELF" || continue
          __gr_v=$( (${readelf} -V -W "$__gr_f" 2>/dev/null || true) \
            | (${gnugrep}/bin/grep -o 'Name: GLIBC_[0-9][0-9.]*' || true) \
            | ${gnused}/bin/sed 's/^Name: GLIBC_//' | sort -V | tail -n 1)
          [ -n "$__gr_v" ] || continue
          printf '%s\t%s\n' "$__gr_v" "$__gr_f" >> "$__gr_report"
        done < <(find "$__gr_dir" -type f -print0)
      done
      __glibc_needed=$(cut -f1 "$__gr_report" | sort -V | tail -n 1)
      __glibc_declared="$__glibc_needed"
      ${lib.optionalString (floor != null) ''
        __glibc_declared=${lib.escapeShellArg floor}
        __gr_newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$1" ]; }
        __gr_failed=0
        while IFS=$'\t' read -r __gr_v __gr_f; do
          __gr_newer "$__gr_v" "$__glibc_declared" || continue
          __gr_failed=1
          echo "nix-bundle-app: $(basename "$__gr_f") needs GLIBC_$__gr_v, above glibcFloor $__glibc_declared:" >&2
          { ${readelf} --dyn-syms -W "$__gr_f" || true; } \
            | { ${gnugrep}/bin/grep -o '[^ ]*@GLIBC_[0-9][0-9.]*' || true; } | sort -u \
            | while IFS= read -r __gr_sym; do
                if __gr_newer "''${__gr_sym##*@GLIBC_}" "$__glibc_declared"; then
                  echo "  $__gr_sym" >&2
                fi
              done
        done < "$__gr_report"
        [ "$__gr_failed" = 0 ] || exit 1
      ''}
      rm -f "$__gr_report"
    '';

  patchDarwinBinaries = binDir: ''
    have_tool() { command -v "$1" >/dev/null 2>&1; }
    if ! have_tool install_name_tool; then
      echo "install_name_tool not available on host (need darwin)." >&2
    fi
    for bin in ${binDir}/*; do
      [ -f "$bin" ] || continue
      if ${file}/bin/file -b "$bin" | ${gnugrep}/bin/grep -q "Mach-O"; then
        if have_tool install_name_tool; then
          for dep in $(otool -L "$bin" | tail -n +2 | awk '{print $1}'); do
            case "$dep" in
              /nix/store/*)
                bn=$(basename "$dep")
                install_name_tool -change "$dep" "@executable_path/../Frameworks/$bn" "$bin" || true ;;
            esac
          done
        fi
      fi
    done
  '';

  # What `file -b` prints for a binary built for each target: container
  # format plus its arch string, which isn't uniform (Mach-O uses Apple's
  # own "x86_64"/"arm64" naming; ELF/PE use "x86-64"/"aarch64").
  binarySignature = {
    linux = {
      magic = "ELF";
      arch = {
        x86_64 = "x86-64";
        aarch64 = "aarch64";
      };
    };
    darwin = {
      magic = "Mach-O";
      arch = {
        x86_64 = "x86_64";
        aarch64 = "arm64";
      };
    };
    windows = {
      magic = "PE32";
      arch = {
        x86_64 = "x86-64";
        aarch64 = "aarch64";
      };
    };
  };

  # Fails the build if a staged binary doesn't match `target`. Non-binaries
  # (scripts, data files) are left alone.
  verifyStagedBinaries =
    { binDir, target }:
    let
      sig =
        binarySignature.${target.os}
          or (throw "nix-bundle-app: no binary-format signature for os '${target.os}'");
      archNeedle =
        sig.arch.${target.arch}
          or (throw "nix-bundle-app: no binary-format signature for ${target.os}/${target.arch}");
    in
    ''
      for __vb_bin in "${binDir}"/*; do
        [ -f "$__vb_bin" ] || continue
        __vb_desc=$(${file}/bin/file -b "$__vb_bin" 2>/dev/null) || continue
        case "$__vb_desc" in
          *ELF*|*Mach-O*|*PE32*) : ;;
          *) continue ;; # not a native binary (script, data, …) — nothing to verify
        esac
        if
          ! printf '%s' "$__vb_desc" | ${gnugrep}/bin/grep -qF -- "${sig.magic}" \
          || ! printf '%s' "$__vb_desc" | ${gnugrep}/bin/grep -qF -- "${archNeedle}"
        then
          echo "nix-bundle-app: '$__vb_bin' does not match target ${target.os}/${target.arch} (file: $__vb_desc)" >&2
          exit 1
        fi
      done
    '';

  # Rewrite install-names of dylibs so their sibling references resolve inside
  # the bundle. Without this a copied libfoo.dylib keeps a
  # `/nix/store/...-libbar/lib/libbar.dylib` LC_LOAD_DYLIB entry that dyld
  # can't find on any machine without Nix.
  patchDarwinLibs = libDir: ''
    have_tool() { command -v "$1" >/dev/null 2>&1; }
    if ! have_tool install_name_tool; then
      echo "install_name_tool not available on host (need darwin)." >&2
    else
      for lib in ${libDir}/*.dylib; do
        [ -f "$lib" ] || continue
        if ${file}/bin/file -b "$lib" | ${gnugrep}/bin/grep -q "Mach-O"; then
          bn=$(basename "$lib")
          chmod u+w "$lib" 2>/dev/null || true
          install_name_tool -id "@rpath/$bn" "$lib" 2>/dev/null || true
          for dep in $(otool -L "$lib" | tail -n +2 | awk '{print $1}'); do
            case "$dep" in
              /nix/store/*)
                depbn=$(basename "$dep")
                install_name_tool -change "$dep" "@loader_path/$depbn" "$lib" || true ;;
            esac
          done
        fi
      done
    fi
  '';

  copyBinaries = drv: destBinDir: ''
    mkdir -p "${destBinDir}"
    if [ -d "${drv}/bin" ]; then
      for bin in ${drv}/bin/*; do
        [ -e "$bin" ] || continue
        install -Dm755 "$bin" "${destBinDir}/$(basename "$bin")"
      done
    fi
  '';

  copyResources = drv: destShareDir: ''
    if [ -d "${drv}/share" ]; then
      mkdir -p "${destShareDir}"
      ${rsync}/bin/rsync -a --copy-links "${drv}/share/" "${destShareDir}/" || true
    fi
  '';

  libMap = (import ./lib-map.nix).sonameMap;

  # Plain string, not a derivation — `discoverLinuxDepsSnippet` heredocs
  # this straight into the caller's own build sandbox instead of spending a
  # separate store path just to `cat`/`awk` it back out again.
  distroLibMapFile =
    kind:
    let
      sonames = builtins.attrNames libMap;
    in
    lib.concatMapStringsSep "\n" (
      n:
      let
        pkg = libMap.${n}.${kind} or null;
      in
      if pkg == null then "" else "${n}\t${pkg}"
    ) sonames;

  discoverLinuxDepsSnippet =
    {
      kind,
      scanDirs,
      userDeps,
      outFile,
    }:
    let
      userList = lib.concatMapStrings (s: s + "\n") userDeps;
      # glibc's package with the version `glibcRequirement` declared
      # (`$__glibc_declared`, set while staging).
      glibcPkg = libMap."libc.so.6".${kind};
      glibcVersioned =
        {
          deb = "${glibcPkg} (>= $__gr_declared)";
          rpm = "${glibcPkg} >= $__gr_declared";
          archlinux = "${glibcPkg}>=$__gr_declared";
        }
        .${kind};
    in
    ''
      cat > libmap-${kind}.tsv <<'LIBMAP_EOF'
      ${distroLibMapFile kind}
      LIBMAP_EOF
      cat > user-deps-${kind}.txt <<'USERDEPS_EOF'
      ${userList}
      USERDEPS_EOF
      {
        for d in ${lib.concatStringsSep " " scanDirs}; do
          [ -d "$d" ] || continue
          find "$d" -type f \( -name '*.so*' -o -perm -u+x \) -print0 \
            | while IFS= read -r -d "" f; do
                if ${file}/bin/file -b "$f" | ${gnugrep}/bin/grep -q "ELF"; then
                  ${patchelf}/bin/patchelf --print-needed "$f" 2>/dev/null || true
                fi
              done
        done
      } | tr ' ' '\n' | sort -u > sonames.tmp
      ${gawk}/bin/awk -F'\t' \
        'NR==FNR { if (NF==2) m[$1]=$2; next } m[$0] { print m[$0] }' \
        libmap-${kind}.tsv sonames.tmp \
        | sort -u > auto-deps.tmp
      __gr_declared=''${__glibc_declared:-}
      cat user-deps-${kind}.txt auto-deps.tmp \
        | ${gnused}/bin/sed 's/^ *//;s/ *$//' \
        | { ${gnugrep}/bin/grep -v '^$' || true; } \
        | while IFS= read -r __dep; do
            if [ -n "$__gr_declared" ] && [ "$__dep" = ${lib.escapeShellArg glibcPkg} ]; then
              printf '%s\n' "${glibcVersioned}"
            else
              printf '%s\n' "$__dep"
            fi
          done \
        | sort -u \
        | ${coreutils}/bin/paste -sd, - > "${outFile}"
    '';
in
{
  inherit
    closureOf
    linuxBaseLibs
    darwinBaseLibs
    copyLinuxLibs
    copyDarwinLibs
    copyWindowsDlls
    patchLinuxBinaries
    glibcRequirement
    patchDarwinBinaries
    verifyStagedBinaries
    patchDarwinLibs
    copyBinaries
    copyResources
    libMap
    distroLibMapFile
    discoverLinuxDepsSnippet
    ;
}
