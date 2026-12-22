{ lib }:

# Generates a "ready-to-upload" release directory: every bundle artifact in
# the matrix + an `install.sh` (Linux/macOS) + `install.ps1` (Windows) +
# `SHA256SUMS`.
#
# The install scripts know about ALL configured (product, arch, os, format)
# entries. At runtime they detect the host (uname / OS-release / processor
# arch) and walk a per-OS preference list to pick the best format actually
# present for the chosen product:
#
#   linux (Debian/Ubuntu)     → deb       → tar.gz/xz/zst → appimage → zip → rpm/archlinux
#   linux (Fedora/RHEL/SUSE)  → rpm       → tar.gz/xz/zst → appimage → zip → deb/archlinux
#   linux (Arch/Manjaro)      → archlinux → tar.gz/xz/zst → appimage → zip → deb/rpm
#   linux (other / unknown)   → tar.gz    → tar.xz/zst    → appimage → zip → deb/rpm/archlinux
#   darwin                    → pkg       → dmg           → tar.gz/xz/zst → zip → app
#   windows                   → msi       → nsis          → zip
#
# `--format X` forces a specific format (must be configured for the host).
# Any format not configured is skipped from the fallback chain.
#
# Every download is checked against the release's `SHA256SUMS`: a missing
# list, a file it does not name or a mismatch stops the installer.
#
# The scripts only need each artifact's file name, which is known at
# evaluation time (`passthru.outFile`), so `installScripts` builds no
# bundle: artifacts built on other machines (macOS runners, cross builds)
# can be named by entries instead of derivations.

let
  utils = import ./utils.nix { inherit lib; };

  archToUname =
    a:
    {
      "x86_64" = "x86_64";
      "aarch64" = "aarch64";
      "armv7l" = "armv7l";
    }
    .${a} or a;

  osToUname =
    o:
    {
      "linux" = "Linux";
      "darwin" = "Darwin";
      "windows" = "Windows";
    }
    .${o} or o;

  flattenMatrix =
    matrix:
    lib.concatMap (
      targetKey:
      let
        entry = matrix.${targetKey};
        parts = lib.splitString "-" targetKey;
        arch = builtins.head parts;
        os = lib.concatStringsSep "-" (builtins.tail parts);
      in
      map (format: {
        inherit
          targetKey
          arch
          os
          format
          ;
        drv = entry.drv;
      }) entry.formats
    ) (builtins.attrNames matrix);

  buildBundle =
    bundlerBundle: info:
    {
      drv,
      arch,
      os,
      format,
      ...
    }:
    bundlerBundle {
      inherit drv format info;
      target = { inherit arch os; };
    };

  # Sort entries deterministically so generated scripts hash stably.
  sortEntries = lib.sort (a: b: "${a.arch}:${a.os}:${a.format}" < "${b.arch}:${b.os}:${b.format}");

  # `{ info; matrix; }` → bundles (built only when their output is read).
  bundlesOf =
    bundlerBundle:
    { info, matrix }:
    sortEntries (
      map (
        e:
        let
          bundle = buildBundle bundlerBundle info e;
        in
        {
          inherit (e)
            targetKey
            arch
            os
            format
            ;
          drv = bundle;
          outFile =
            bundle.passthru.outFile
              or (throw "Bundle ${e.targetKey}/${e.format} lacks passthru.outFile; can't include in release");
        }
      ) (flattenMatrix matrix)
    );

  # One product of an install script: its package names and artifacts.
  #   { name; displayName ? null; entries = [ { arch; os; format; outFile; } ]; }
  # or { info; matrix; } (names read from the bundles, nothing built).
  mkProduct =
    bundlerBundle: key: p:
    let
      fromMatrix = p ? matrix;
      bundles = if fromMatrix then bundlesOf bundlerBundle { inherit (p) info matrix; } else [ ];
      headInfo = (lib.head bundles).drv.passthru.info;
      name = if fromMatrix then headInfo.name else p.name;
      displayName =
        if fromMatrix then
          headInfo.displayName
        else if (p.displayName or null) != null then
          p.displayName
        else
          p.name;
      entries =
        if fromMatrix then
          map (b: {
            inherit (b)
              arch
              os
              format
              outFile
              ;
          }) bundles
        else
          sortEntries (
            map (
              e:
              assert lib.assertMsg (
                e ? arch && e ? os && e ? format && e ? outFile
              ) "installScripts: product ${key}: every entry needs arch, os, format and outFile";
              e
            ) p.entries
          );
    in
    assert lib.assertMsg (
      builtins.match "[a-z0-9][a-z0-9_-]*" key != null
    ) "installScripts: product key `${key}` must match [a-z0-9][a-z0-9_-]*";
    assert checkNotices "product ${key}" (p.notices or { });
    {
      inherit
        key
        name
        displayName
        entries
        ;
      notices = p.notices or { };
      debName = utils.debName name;
      appBundleName = "${displayName}.app";
    };

  # Notices, keyed by OS: a line the installers print before downloading
  # anything (e.g. "the Windows build is a preview").
  noticeOses = [
    "linux"
    "darwin"
    "windows"
  ];
  checkNotices =
    what: notices:
    lib.assertMsg
      (
        lib.all (os: lib.elem os noticeOses) (builtins.attrNames notices)
        && lib.all builtins.isString (builtins.attrValues notices)
      )
      "installScripts: ${what}: notices must be strings keyed by ${lib.concatStringsSep ", " noticeOses}";

  # `uname -s` of an OS, as `case` patterns of the shell installer.
  unamePatterns =
    os:
    {
      "linux" = [ "Linux" ];
      "darwin" = [ "Darwin" ];
      "windows" = [
        "MINGW*"
        "MSYS*"
        "CYGWIN*"
        "Windows*"
      ];
    }
    .${os};

  # Single-quoted literals: `'` closes, is escaped and reopens in sh; is
  # doubled in PowerShell.
  shQuote = text: "'" + builtins.replaceStrings [ "'" ] [ "'\\''" ] text + "'";
  pwshQuote = text: "'" + builtins.replaceStrings [ "'" ] [ "''" ] text + "'";

  mkNoticeCases =
    products:
    lib.concatMapStringsSep "\n    " (
      p:
      lib.concatMapStringsSep "\n    " (
        os:
        "${
          lib.concatMapStringsSep "|" (u: "${p.key}:${u}") (unamePatterns os)
        }) printf '%s\\n' ${shQuote p.notices.${os}} ;;"
      ) (builtins.attrNames p.notices)
    ) products;

  mkPwshNoticeCases =
    products:
    lib.concatMapStringsSep "\n    " (p: "'${p.key}' { return ${pwshQuote p.notices.windows} }") (
      builtins.filter (p: p.notices ? windows) products
    );

  mkNoticeList =
    products:
    lib.concatMapStringsSep "\n" (
      p:
      lib.concatMapStringsSep "\n" (os: "- ${p.key} on ${osToUname os}: ${p.notices.${os}}") (
        builtins.attrNames p.notices
      )
    ) products;

  entryKey = p: e: "${p.key}:${archToUname e.arch}:${osToUname e.os}:${e.format}";

  mkBashCases =
    products:
    lib.concatMapStringsSep "\n    " (
      p:
      lib.concatMapStringsSep "\n    " (
        e: ''"${entryKey p e}") echo "${e.outFile}"; return ;;''
      ) p.entries
    ) products;

  mkPwshCases =
    products:
    lib.concatMapStringsSep "\n      " (
      p: lib.concatMapStringsSep "\n      " (e: ''"${entryKey p e}" { return "${e.outFile}" }'') p.entries
    ) products;

  mkListing =
    products:
    lib.concatMapStringsSep "\n" (
      p:
      lib.concatMapStringsSep "\n" (
        e: "  ${p.key} ${archToUname e.arch} ${osToUname e.os} ${e.format} -> ${e.outFile}"
      ) p.entries
    ) products;

  # `case` arms mapping a product key to one of its fields.
  mkFieldCases =
    field: products: lib.concatMapStringsSep "\n    " (p: "${p.key}) echo '${p.${field}}' ;;") products;

  mkPwshFieldCases =
    field: products:
    lib.concatMapStringsSep "\n      " (p: ''"${p.key}" { return '${p.${field}}' }'') products;

  expandUrl = url: version: builtins.replaceStrings [ "\${VERSION}" ] [ version ] url;

  usageProduct =
    products:
    if builtins.length products == 1 then
      ""
    else
      " [${lib.concatMapStringsSep "|" (p: p.key) products}]";

  mkInstallMd =
    {
      version,
      releaseUrl,
      products,
      defaultProduct,
    }:
    let
      url = expandUrl releaseUrl version;
      all = lib.concatMap (p: map (e: e // { product = p; }) p.entries) products;
      hasUnix = lib.any (e: e.os == "linux" || e.os == "darwin") all;
      hasWindows = lib.any (e: e.os == "windows") all;
      single = builtins.length products == 1;
      title = if single then "${(lib.head products).name} ${version}" else version;
      shArg = p: if single then "" else " -s -- ${p.key}";
      psArg = p: if single then "" else " ${p.key}";
      shBlock = lib.optionalString hasUnix ''
        ### Linux / macOS

        ```sh
        ${lib.concatMapStringsSep "\n" (p: "curl -fsSL ${url}/install.sh | sh${shArg p}") (
          builtins.filter (p: lib.any (e: e.os != "windows") p.entries) products
        )}
        ```

      '';
      psBlock = lib.optionalString hasWindows ''
        ### Windows (PowerShell)

        ```powershell
        iwr ${url}/install.ps1 -OutFile install.ps1
        ${lib.concatMapStringsSep "\n" (p: ".\\install.ps1${psArg p}") (
          builtins.filter (p: lib.any (e: e.os == "windows") p.entries) products
        )}
        ```

      '';
      tableRow =
        e:
        "| ${e.product.key} | ${archToUname e.arch} | ${osToUname e.os} | `${e.format}` | [`${e.outFile}`](${url}/${e.outFile}) |";
      table = lib.concatMapStringsSep "\n" tableRow all;
      notices = mkNoticeList products;
      noticeBlock = lib.optionalString (notices != "") ''
        ### Notes

        ${notices}

      '';
    in
    ''
      ## Install ${title}

      ${shBlock}${psBlock}Options: `--format <fmt>`, `--version vX.Y.Z`, `--uninstall`, `--list`, `--help`.${
        lib.optionalString (
          !single && defaultProduct != null
        ) " Without a product, `${defaultProduct}` is installed."
      }

      The installer auto-detects your distro and picks the best matching package — `.deb`, `.rpm`, `.pkg.tar.zst`, `.pkg`, `.msi`, or a tarball fallback — and checks it against [`SHA256SUMS`](${url}/SHA256SUMS) before installing.

      ${noticeBlock}### Bundles in this release

      | Product | Arch | OS | Format | File |
      |---------|------|----|--------|------|
      ${table}

      All artifacts: <${url}/>
    '';

  mkInstallSh =
    {
      version,
      releaseUrl,
      products,
      defaultProduct,
    }:
    ''
      #!/bin/sh
      # Universal installer generated by nix-bundle-app.
      # Picks the best configured format for the host. Use --format to override.
      set -eu

      PRODUCTS='${lib.concatMapStringsSep " " (p: p.key) products}'
      DEFAULT_PRODUCT='${
        if defaultProduct != null then
          defaultProduct
        else if builtins.length products == 1 then
          (lib.head products).key
        else
          ""
      }'
      DEFAULT_VERSION='${version}'
      DEFAULT_RELEASE_URL='${releaseUrl}'

      VERSION=''${VERSION:-$DEFAULT_VERSION}
      RELEASE_URL=''${RELEASE_URL:-$DEFAULT_RELEASE_URL}
      INSTALL_DIR=''${INSTALL_DIR:-"$HOME/.local/bin"}
      FORMAT=''${FORMAT:-}
      PRODUCT=''${PRODUCT:-}
      UNINSTALL=0

      usage() {
        cat <<EOF
      Installer for $PRODUCTS.

      Usage: install.sh${usageProduct products} [options]
        --version vX.Y.Z   pin a specific release
        --format FMT       force a configured format
        --dir DIR          install dir for tarball/zip/appimage (default: \$HOME/.local/bin)
        --uninstall        remove the package / binary
        --list             list configured (product, arch, os, format) entries
        -h, --help         this help

      Env vars: PRODUCT, VERSION, RELEASE_URL, INSTALL_DIR, FORMAT, SUDO.
      EOF
      }

      list_entries() {
        cat <<EOF
      Configured bundles:
      ${mkListing products}
      EOF
      }

      die() {
        echo "error: $*" >&2
        exit 1
      }

      while [ "$#" -gt 0 ]; do
        case "$1" in
          --version)   [ "$#" -ge 2 ] || die "--version needs a value"; VERSION="''${2#v}"; shift 2 ;;
          --format)    [ "$#" -ge 2 ] || die "--format needs a value"; FORMAT="$2"; shift 2 ;;
          --dir)       [ "$#" -ge 2 ] || die "--dir needs a value"; INSTALL_DIR="$2"; shift 2 ;;
          --uninstall) UNINSTALL=1; shift ;;
          --list)      list_entries; exit 0 ;;
          -h|--help)   usage; exit 0 ;;
          -*)          echo "unknown option: $1" >&2; usage >&2; exit 1 ;;
          *)
            [ -z "$PRODUCT" ] || die "one product at a time (got $PRODUCT and $1)"
            PRODUCT=$1; shift ;;
        esac
      done

      [ -n "$PRODUCT" ] || PRODUCT=$DEFAULT_PRODUCT
      [ -n "$PRODUCT" ] || { usage >&2; die "name a product: $PRODUCTS"; }
      case " $PRODUCTS " in
        *" $PRODUCT "*) ;;
        *) die "unknown product '$PRODUCT' (one of: $PRODUCTS)" ;;
      esac

      name_of() {
        case "$1" in
          ${mkFieldCases "name" products}
        esac
      }
      deb_name_of() {
        case "$1" in
          ${mkFieldCases "debName" products}
        esac
      }
      bundle_of() {
        case "$1" in
          ${mkFieldCases "appBundleName" products}
        esac
      }
      NAME=$(name_of "$PRODUCT")
      DEB_NAME=$(deb_name_of "$PRODUCT")
      APP_BUNDLE=$(bundle_of "$PRODUCT")

      RELEASE_URL=$(printf '%s' "$RELEASE_URL" | sed "s|\''${VERSION}|$VERSION|g")

      OS=$(uname -s)
      ARCH=$(uname -m)
      case "$ARCH" in amd64) ARCH=x86_64 ;; arm64) ARCH=aarch64 ;; esac

      SUDO=''${SUDO:-}
      if [ -z "$SUDO" ] && [ "$(id -u)" -ne 0 ]; then
        if command -v sudo >/dev/null 2>&1; then
          SUDO=sudo
        elif command -v doas >/dev/null 2>&1; then
          SUDO=doas
        fi
      fi

      file_for() {
        case "$1" in
          ${mkBashCases products}
          *) return 1 ;;
        esac
      }

      has_format() {
        file_for "$PRODUCT:$ARCH:$OS:$1" >/dev/null 2>&1
      }

      detect_distro_format() {
        [ "$OS" = "Linux" ] || return 1
        if [ -r /etc/os-release ]; then
          . /etc/os-release
          family=" ''${ID:-} ''${ID_LIKE:-} "
          case "$family" in
            *" debian "*|*" ubuntu "*) echo deb; return ;;
            *" fedora "*|*" rhel "*|*" centos "*|*" suse "*|*" opensuse "*|*" opensuse-tumbleweed "*|*" opensuse-leap "*)
              echo rpm; return ;;
            *" arch "*|*" manjaro "*|*" endeavouros "*) echo archlinux; return ;;
          esac
        fi
        if   command -v dpkg   >/dev/null 2>&1; then echo deb
        elif command -v rpm    >/dev/null 2>&1; then echo rpm
        elif command -v pacman >/dev/null 2>&1; then echo archlinux
        else return 1
        fi
      }

      pick_format() {
        if [ -n "$FORMAT" ]; then
          if has_format "$FORMAT"; then echo "$FORMAT"; return; fi
          echo "format '$FORMAT' is not configured for $PRODUCT on $ARCH $OS" >&2
          return 1
        fi
        case "$OS" in
          Linux)
            distro=$(detect_distro_format 2>/dev/null || true)
            for f in $distro tar.gz tar.xz tar.zst appimage zip deb rpm archlinux; do
              [ -z "$f" ] && continue
              if has_format "$f"; then echo "$f"; return; fi
            done
            ;;
          Darwin)
            for f in pkg dmg tar.gz tar.xz tar.zst zip app; do
              if has_format "$f"; then echo "$f"; return; fi
            done
            ;;
          MINGW*|MSYS*|CYGWIN*|Windows*)
            for f in msi nsis zip; do
              if has_format "$f"; then echo "$f"; return; fi
            done
            ;;
        esac
        return 1
      }

      fetch() {
        if command -v curl >/dev/null 2>&1; then
          curl -fsSL "$1" -o "$2"
        elif command -v wget >/dev/null 2>&1; then
          wget -qO "$2" "$1"
        else
          die "need curl or wget on PATH"
        fi
      }

      sha256_of() {
        if command -v sha256sum >/dev/null 2>&1; then
          sha256sum "$1" | awk '{print $1}'
        elif command -v shasum >/dev/null 2>&1; then
          shasum -a 256 "$1" | awk '{print $1}'
        elif command -v openssl >/dev/null 2>&1; then
          openssl dgst -sha256 "$1" | awk '{print $NF}'
        else
          return 1
        fi
      }

      # Refuses to go on unless SHA256SUMS lists the file with this hash.
      verify_sha256() {
        src=$1; file=$2
        fetch "$RELEASE_URL/SHA256SUMS" "$tmp/sums" || die "cannot download $RELEASE_URL/SHA256SUMS"
        expected=$(awk -v f="$file" '{ n = $2; sub(/^\*/, "", n); sub(/^\.\//, "", n) } n == f { print $1; exit }' "$tmp/sums")
        [ -n "$expected" ] || die "$file is not listed in SHA256SUMS"
        actual=$(sha256_of "$src") || die "need sha256sum, shasum or openssl to verify the download"
        [ "$expected" = "$actual" ] || die "SHA256 mismatch for $file (expected $expected, got $actual)"
        echo "SHA256 verified."
      }

      do_uninstall() {
        case "$1" in
          deb)
            if command -v apt-get >/dev/null 2>&1; then
              $SUDO apt-get remove -y "$DEB_NAME"
            else
              $SUDO dpkg -r "$DEB_NAME"
            fi
            ;;
          rpm)
            if   command -v dnf    >/dev/null 2>&1; then $SUDO dnf remove -y "$NAME"
            elif command -v zypper >/dev/null 2>&1; then $SUDO zypper --non-interactive remove "$NAME"
            else                                          $SUDO rpm -e "$NAME"
            fi
            ;;
          archlinux)  $SUDO pacman -R --noconfirm "$NAME" ;;
          pkg|dmg|app)
            $SUDO rm -rf "/Applications/$APP_BUNDLE" ;;
          appimage)
            rm -f "$INSTALL_DIR/$NAME.AppImage" "$INSTALL_DIR/$NAME" ;;
          *)          rm -f "$INSTALL_DIR/$NAME" ;;
        esac
      }

      do_install() {
        fmt=$1; src=$2
        case "$fmt" in
          deb)
            if command -v apt-get >/dev/null 2>&1; then
              # apt needs a path, not a bare name, to treat it as a file.
              cp "$src" "$tmp/$FILE"
              chmod 0644 "$tmp/$FILE"
              chmod 0755 "$tmp"
              $SUDO apt-get install -y "$tmp/$FILE"
            else
              $SUDO dpkg -i "$src"
            fi
            ;;
          rpm)
            cp "$src" "$tmp/$FILE"
            if   command -v dnf    >/dev/null 2>&1; then $SUDO dnf install -y "$tmp/$FILE"
            elif command -v yum    >/dev/null 2>&1; then $SUDO yum install -y "$tmp/$FILE"
            elif command -v zypper >/dev/null 2>&1; then
              $SUDO zypper --non-interactive install --allow-unsigned-rpm "$tmp/$FILE"
            else                                          $SUDO rpm -Uvh "$tmp/$FILE"
            fi
            ;;
          archlinux)
            cp "$src" "$tmp/$FILE"
            $SUDO pacman -U --noconfirm "$tmp/$FILE"
            ;;
          appimage)
            mkdir -p "$INSTALL_DIR"
            install -m 0755 "$src" "$INSTALL_DIR/$NAME.AppImage"
            ln -sf "$INSTALL_DIR/$NAME.AppImage" "$INSTALL_DIR/$NAME"
            ;;
          tar.gz|tar.xz|tar.zst)
            ex=$(mktemp -d)
            tar -xf "$src" -C "$ex"
            bin=$(find "$ex" -type f -name "$NAME" -perm -100 | head -n1)
            [ -n "$bin" ] || bin=$(find "$ex" -type f -name "$NAME" | head -n1)
            if [ -z "$bin" ]; then
              echo "binary '$NAME' missing inside tarball" >&2
              rm -rf "$ex"; return 1
            fi
            mkdir -p "$INSTALL_DIR"
            install -m 0755 "$bin" "$INSTALL_DIR/$NAME"
            rm -rf "$ex"
            ;;
          zip)
            ex=$(mktemp -d)
            if command -v unzip >/dev/null 2>&1; then
              unzip -q "$src" -d "$ex"
            elif command -v bsdtar >/dev/null 2>&1; then
              bsdtar -xf "$src" -C "$ex"
            else
              echo "need unzip or bsdtar to extract zip" >&2
              rm -rf "$ex"; return 1
            fi
            bin=$(find "$ex" -type f \( -name "$NAME" -o -name "$NAME.exe" \) | head -n1)
            if [ -z "$bin" ]; then
              echo "binary '$NAME' missing inside zip" >&2
              rm -rf "$ex"; return 1
            fi
            mkdir -p "$INSTALL_DIR"
            install -m 0755 "$bin" "$INSTALL_DIR/$(basename "$bin")"
            rm -rf "$ex"
            ;;
          pkg)
            [ "$OS" = "Darwin" ] || { echo "pkg format requires macOS" >&2; return 1; }
            $SUDO installer -pkg "$src" -target /
            ;;
          dmg)
            [ "$OS" = "Darwin" ] || { echo "dmg format requires macOS" >&2; return 1; }
            mount=$(hdiutil attach -nobrowse -readonly "$src" | tail -n1 | awk '{print $NF}')
            $SUDO cp -R "$mount"/*.app /Applications/
            hdiutil detach "$mount" -quiet
            ;;
          app)
            [ "$OS" = "Darwin" ] || { echo "app format requires macOS" >&2; return 1; }
            ex=$(mktemp -d)
            tar -xf "$src" -C "$ex" 2>/dev/null || unzip -q "$src" -d "$ex"
            app=$(find "$ex" -maxdepth 3 -type d -name "*.app" | head -n1)
            if [ -z "$app" ]; then
              echo "no .app bundle found inside" >&2
              rm -rf "$ex"; return 1
            fi
            $SUDO cp -R "$app" /Applications/
            rm -rf "$ex"
            ;;
          *)
            echo "unsupported format: $fmt" >&2; return 1
            ;;
        esac
      }

      if [ "$UNINSTALL" = "1" ]; then
        fmt=$FORMAT
        [ -n "$fmt" ] || fmt=$(pick_format 2>/dev/null || echo "")
        do_uninstall "$fmt"
        echo "$NAME removed (format=$fmt)."
        exit 0
      fi

      FORMAT_PICKED=$(pick_format) || die "no $PRODUCT bundle for $ARCH on $OS"
      FILE=$(file_for "$PRODUCT:$ARCH:$OS:$FORMAT_PICKED")

      notice_of() {
        case "$1" in
          ${mkNoticeCases products}
          *) ;;
        esac
      }
      NOTICE=$(notice_of "$PRODUCT:$OS")
      [ -z "$NOTICE" ] || printf 'note: %s\n' "$NOTICE" >&2

      tmp=$(mktemp -d)
      trap 'rm -rf "$tmp"' EXIT

      URL="$RELEASE_URL/$FILE"
      echo "Downloading $URL"
      fetch "$URL" "$tmp/bundle" || die "cannot download $URL"

      verify_sha256 "$tmp/bundle" "$FILE"

      do_install "$FORMAT_PICKED" "$tmp/bundle"

      case "$FORMAT_PICKED" in
        tar.gz|tar.xz|tar.zst|zip|appimage)
          case ":$PATH:" in
            *":$INSTALL_DIR:"*) ;;
            *) echo "note: $INSTALL_DIR is not on \$PATH" ;;
          esac
          ;;
      esac

      echo "Installed $NAME $VERSION ($FORMAT_PICKED)."
    '';

  mkInstallPs1 =
    {
      version,
      releaseUrl,
      products,
      defaultProduct,
    }:
    let
      windowsProducts = builtins.filter (p: lib.any (e: e.os == "windows") p.entries) products;
      default =
        if defaultProduct != null then
          defaultProduct
        else if builtins.length windowsProducts == 1 then
          (lib.head windowsProducts).key
        else
          "";
    in
    ''
      #!/usr/bin/env pwsh
      # Universal Windows installer generated by nix-bundle-app.
      # MSI by default (system-wide via msiexec), then the NSIS installer;
      # -Format zip drops a portable .exe in $env:LOCALAPPDATA\Programs.
      [CmdletBinding()]
      param(
        [Parameter(Position = 0)]
        [string]$Product = '${default}',
        [string]$Version = '${version}',
        [string]$ReleaseUrl = $null,
        [string]$Dir     = $null,
        [string]$Format  = $null,
        [switch]$Uninstall,
        [switch]$List
      )

      $ErrorActionPreference = 'Stop'
      $Products = @(${lib.concatMapStringsSep ", " (p: "'${p.key}'") windowsProducts})

      if ($List) {
        Write-Host "Configured bundles:"
        Write-Host @'
      ${mkListing products}
      '@
        exit 0
      }

      if (-not $Product) { throw "name a product: $($Products -join ', ')" }
      if ($Products -notcontains $Product) { throw "unknown product '$Product' (one of: $($Products -join ', '))" }

      function Product-Field {
        param([string]$Key)
        switch ($Key) {
          ${mkPwshFieldCases "name" products}
        }
      }
      function Product-Display {
        param([string]$Key)
        switch ($Key) {
          ${mkPwshFieldCases "displayName" products}
        }
      }
      $Name = Product-Field $Product
      $DisplayName = Product-Display $Product

      if (-not $ReleaseUrl) {
        $ReleaseUrl = '${releaseUrl}'.Replace('$' + '{VERSION}', $Version.TrimStart('v'))
      }
      if (-not $Dir) {
        $Dir = Join-Path $env:LOCALAPPDATA "Programs\$Name"
      }

      $Arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'aarch64' } else { 'x86_64' }

      function Resolve-File {
        param([string]$Key)
        switch ($Key) {
          ${mkPwshCases products}
          default { return $null }
        }
      }

      function Has-Format {
        param([string]$F)
        return $null -ne (Resolve-File "$Product`:$Arch`:Windows`:$F")
      }

      function Pick-Format {
        if ($Format) {
          if (Has-Format $Format) { return $Format }
          throw "format '$Format' is not configured for $Product on $Arch Windows"
        }
        foreach ($f in @('msi','nsis','zip')) {
          if (Has-Format $f) { return $f }
        }
        throw "no $Product bundle for $Arch on Windows"
      }

      if ($Uninstall) {
        $product = Get-CimInstance Win32_Product -ErrorAction SilentlyContinue |
          Where-Object { $_.Name -eq $DisplayName -or $_.Name -eq $Name } | Select-Object -First 1
        if ($product) {
          Start-Process msiexec.exe -ArgumentList "/x $($product.IdentifyingNumber) /quiet /qn /norestart" -Wait -Verb RunAs
          Write-Host "Uninstalled $Name via MSI."
        }
        $exe = Join-Path $Dir "$Name.exe"
        if (Test-Path $exe) {
          Remove-Item $exe -Force
          Write-Host "Removed $exe"
        }
        exit 0
      }

      $Picked = Pick-Format
      $File   = Resolve-File "$Product`:$Arch`:Windows`:$Picked"

      function Product-Notice {
        param([string]$Key)
        switch ($Key) {
          ${mkPwshNoticeCases products}
          default { return $null }
        }
      }
      $Notice = Product-Notice $Product
      if ($Notice) { Write-Warning $Notice }
      $Tmp    = New-Item -ItemType Directory -Path (Join-Path $env:TEMP "$Name-$(Get-Random)")
      $Bundle = Join-Path $Tmp.FullName $File
      $Url    = "$ReleaseUrl/$File"
      Write-Host "Downloading $Url"
      Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $Bundle

      # Refuses to go on unless SHA256SUMS lists the file with this hash.
      $sums = (Invoke-WebRequest -UseBasicParsing -Uri "$ReleaseUrl/SHA256SUMS").Content
      if ($sums -is [byte[]]) { $sums = [System.Text.Encoding]::UTF8.GetString($sums) }
      $esc  = [regex]::Escape($File)
      $line = ($sums -split "`n") | Where-Object { $_ -match "\s\*?(\./)?$esc\s*$" } | Select-Object -First 1
      if (-not $line) { throw "$File is not listed in SHA256SUMS" }
      $expected = ($line -split '\s+')[0].ToLower()
      $actual   = (Get-FileHash -Algorithm SHA256 $Bundle).Hash.ToLower()
      if ($expected -ne $actual) {
        throw "SHA256 mismatch for $File (expected $expected, got $actual)"
      }
      Write-Host "SHA256 verified."

      switch ($Picked) {
        'msi' {
          Write-Host "Running msiexec (UAC prompt may appear)..."
          $p = Start-Process msiexec.exe -ArgumentList "/i `"$Bundle`" /quiet /qn /norestart" -Wait -Verb RunAs -PassThru
          if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { throw "msiexec failed with exit code $($p.ExitCode)" }
          Write-Host "Installed $Name $Version via MSI."
        }
        'nsis' {
          Write-Host "Running the installer (UAC prompt may appear)..."
          $p = Start-Process $Bundle -ArgumentList '/S' -Wait -Verb RunAs -PassThru
          if ($p.ExitCode -ne 0) { throw "the installer failed with exit code $($p.ExitCode)" }
          Write-Host "Installed $Name $Version."
        }
        'zip' {
          New-Item -ItemType Directory -Path $Dir -Force | Out-Null
          $extract = Join-Path $Tmp.FullName 'extract'
          Expand-Archive -Path $Bundle -DestinationPath $extract -Force
          $exe = Get-ChildItem -Path $extract -Recurse -File -Filter "$Name.exe" | Select-Object -First 1
          if (-not $exe) { throw "$Name.exe not found inside zip" }
          Copy-Item $exe.FullName -Destination (Join-Path $Dir "$Name.exe") -Force
          Write-Host "Installed $Name $Version -> $Dir\$Name.exe"
          $userPath = [Environment]::GetEnvironmentVariable('Path','User')
          if ($userPath -notlike "*$Dir*") {
            Write-Host "Note: $Dir is not on PATH. Add it via: setx PATH `"$userPath;$Dir`""
          }
        }
        default { throw "unsupported format: $Picked" }
      }

      Remove-Item -Recurse -Force $Tmp.FullName
    '';

  # Writes install.sh, install.ps1 and INSTALL.md into `$out` of a
  # runCommand; `products` are `mkProduct` results.
  writeScripts =
    {
      version,
      releaseUrl,
      products,
      defaultProduct,
      notices ? { },
    }:
    let
      args = {
        inherit
          version
          releaseUrl
          defaultProduct
          ;
        # A product's own notices win over the shared ones; only OSes the
        # product ships for keep one.
        products = map (
          p:
          p
          // {
            notices = lib.filterAttrs (os: _: lib.any (e: e.os == os) p.entries) (notices // p.notices);
          }
        ) products;
      };
      hasWindows = lib.any (p: lib.any (e: e.os == "windows") p.entries) products;
    in
    assert lib.assertMsg (
      defaultProduct == null || lib.any (p: p.key == defaultProduct) products
    ) "installScripts: defaultProduct `${toString defaultProduct}` is not one of the products";
    assert checkNotices "notices" notices;
    ''
      cat > $out/install.sh <<'INSTALL_SH_EOF'
      ${mkInstallSh args}
      INSTALL_SH_EOF
      chmod +x $out/install.sh
      ${lib.optionalString hasWindows ''
        cat > $out/install.ps1 <<'INSTALL_PS1_EOF'
        ${mkInstallPs1 args}
        INSTALL_PS1_EOF
      ''}
      cat > $out/INSTALL.md <<'INSTALL_MD_EOF'
      ${mkInstallMd args}
      INSTALL_MD_EOF
    '';

  # Both curried on their own tool deps first — one `callPackage` call per
  # derivation, right where each is actually exposed, rather than this whole
  # file taking `pkgs` and baking in one fixed splice for every caller.
  release =
    {
      runCommand,
      coreutils,
      findutils,
    }:
    bundlerBundle:
    {
      info ? { },
      releaseUrl,
      matrix,
      installScripts ? true,
      notices ? { },
    }:
    let
      sorted = bundlesOf bundlerBundle { inherit info matrix; };

      headInfo = (lib.head sorted).drv.passthru.info;
      scriptName = headInfo.name;
      scriptVersion = headInfo.version;

      product = mkProduct bundlerBundle scriptName { inherit info matrix; };

      cpLines = lib.concatMapStringsSep "\n" (b: ''
        mkdir -p "$(dirname "$out/${b.outFile}")"
        cp -L "${b.drv}/${b.outFile}" "$out/${b.outFile}"
        chmod u+w "$out/${b.outFile}"
        ${lib.optionalString (b.format == "archlinux" && (b.drv.passthru.archlinuxMode or "pkg") == "both")
          ''
            # The `archlinux` format with `output = "both"` writes a
            # PKGBUILD + .SRCINFO + source tarball into `$out/aur/`
            # alongside the binary `*.pkg.tar.zst`. The release composer
            # historically only forwarded `outFile`, dropping that AUR
            # layout. Promote it explicitly so downstream jobs (CI
            # pipelines pushing to aur.archlinux.org) can find it.
            if [ -d "${b.drv}/aur" ]; then
              mkdir -p "$out/aur"
              ${coreutils}/bin/cp -RL "${b.drv}/aur/." "$out/aur/"
              ${coreutils}/bin/chmod -R u+w "$out/aur"
            fi
          ''
        }
      '') sorted;
    in
    runCommand "${scriptName}-${scriptVersion}-release"
      {
        passthru = {
          bundles = sorted;
          info = headInfo;
          inherit releaseUrl;
        };
      }
      ''
        mkdir -p $out
        ${cpLines}

        ${lib.optionalString installScripts (writeScripts {
          version = scriptVersion;
          inherit releaseUrl;
          products = [ product ];
          defaultProduct = null;
          inherit notices;
        })}

        ( cd $out && ${findutils}/bin/find . -type f ! -name SHA256SUMS -printf '%P\n' \
            | LC_ALL=C sort \
            | xargs ${coreutils}/bin/sha256sum -- > SHA256SUMS )
      '';

  # Only the scripts (and INSTALL.md); no bundle is built. Two forms:
  #
  #   { info; matrix; releaseUrl; }          one product, as `release`
  #   { releaseUrl; version; products = { <key> = { info; matrix; }
  #       or { name; displayName ? null; entries = [ { arch; os; format; outFile; } ]; }; };
  #     defaultProduct ? null; }             several; `install.sh <key>`
  #
  # Both take `notices ? { linux|darwin|windows = "…"; }`, printed by the
  # installers on that OS before anything is downloaded; a product's own
  # `notices` win over these.
  installScripts =
    { runCommand }:
    bundlerBundle: args:
    let
      multi = args ? products;
      products =
        if multi then
          lib.mapAttrsToList (mkProduct bundlerBundle) args.products
        else
          [
            (mkProduct bundlerBundle "single" {
              inherit (args) matrix;
              info = args.info or { };
            })
          ];
      # The single-product key is the package name.
      fixed =
        if multi then
          products
        else
          map (
            p:
            p
            // {
              key = utils.debName p.name;
            }
          ) products;
      version =
        if args ? version then
          args.version
        else
          (lib.head (
            bundlesOf bundlerBundle {
              inherit (args) matrix;
              info = args.info or { };
            }
          )).drv.passthru.info.version;
      first = lib.head fixed;
    in
    assert lib.assertMsg (fixed != [ ]) "installScripts: no products";
    runCommand "${if multi then "release" else first.name}-${version}-install-scripts" { } ''
      mkdir -p $out
      ${writeScripts {
        inherit version;
        releaseUrl = args.releaseUrl;
        products = fixed;
        defaultProduct = args.defaultProduct or null;
        notices = args.notices or { };
      }}
    '';
in
{
  inherit release installScripts;
}
