# End-to-end linux bundle tests: build a real Rust binary, bundle it, then
# extract the artifact and assert the binary + manifest land correctly.
{ helpers }:

let
  inherit (helpers)
    bundler
    e2e
    pkgs
    rustInfo
    rustLinux
    rustName
    rustVersion
    canRpm
    ;
  inherit (pkgs) lib;
in
{
  rust-deb = e2e {
    name = "rust-deb";
    format = "deb";
    drv = rustLinux;
    info = rustInfo;
    expect = "${rustName}_${rustVersion}_amd64.deb";
    probeInputs = [ pkgs.dpkg ];
    assertScript = ''
      tmp=$(mktemp -d)
      dpkg-deb -x "$artifact" "$tmp"
      test -x "$tmp/opt/${rustName}/bin/${rustName}"
      dpkg-deb -e "$artifact" "$tmp/CONTROL"
      grep -q "Package: ${rustName}" "$tmp/CONTROL/control"
      grep -q "Depends:" "$tmp/CONTROL/control"
      # Without a floor: the highest version the binary needs.
      grep -qE '^Depends:.*libc6 \(>= 2\.[0-9]+\)' "$tmp/CONTROL/control"
    '';
  };

  # A floor the binary meets is the version the package declares.
  rust-deb-glibc-floor = e2e {
    name = "rust-deb-glibc-floor";
    format = "deb";
    drv = rustLinux;
    info = rustInfo // {
      glibcFloor = "2.99";
    };
    expect = "${rustName}_${rustVersion}_amd64.deb";
    probeInputs = [ pkgs.dpkg ];
    assertScript = ''
      dpkg-deb -f "$artifact" Depends | grep -qF "libc6 (>= 2.99)"
    '';
  };

  # A binary needing a newer glibc than the floor fails the bundle, naming
  # the file and its symbols.
  rust-glibc-floor-exceeded =
    let
      failed = pkgs.testers.testBuildFailure (
        bundler.bundle {
          drv = rustLinux;
          format = "tar.gz";
          info = rustInfo // {
            glibcFloor = "2.2";
          };
          target = {
            arch = "x86_64";
            os = "linux";
          };
        }
      );
    in
    pkgs.runCommand "rust-glibc-floor-exceeded" { } ''
      grep -qF "${rustName} needs GLIBC_" ${failed}/testBuildFailure.log
      grep -qF "above glibcFloor 2.2" ${failed}/testBuildFailure.log
      grep -qE '@GLIBC_2\.[0-9]+' ${failed}/testBuildFailure.log
      touch $out
    '';

  rust-archlinux = e2e {
    name = "rust-archlinux";
    format = "archlinux";
    drv = rustLinux;
    info = rustInfo // {
      downloadUrl = "https://example.com/releases/${rustName}-bin-${rustVersion}-x86_64.tar.gz";
    };
    expect = "${rustName}-${rustVersion}-1-x86_64.pkg.tar.zst";
    probeInputs = [ pkgs.libarchive ];
    assertScript = ''
      tmp=$(mktemp -d)
      bsdtar --zstd -xf "$artifact" -C "$tmp"
      test -x "$tmp/opt/${rustName}/bin/${rustName}"
      grep -q "pkgname = ${rustName}" "$tmp/.PKGINFO"

      # AUR layout next to the binary pkg.
      aurDir="$(dirname "$artifact")/aur"
      test -d "$aurDir"
      test -f "$aurDir/PKGBUILD"
      test -f "$aurDir/.SRCINFO"
      test -f "$aurDir/${rustName}-bin-${rustVersion}-x86_64.tar.gz"
      grep -q "pkgname=${rustName}-bin" "$aurDir/PKGBUILD"
      grep -q "pkgbase = ${rustName}-bin" "$aurDir/.SRCINFO"
    '';
  };

  rust-appimage = e2e {
    name = "rust-appimage";
    format = "appimage";
    drv = rustLinux;
    info = rustInfo;
    expect = "${rustName}-${rustVersion}-x86_64.AppImage";
    assertScript = ''
      # type2-runtime ELF prefix + appended squashfs. Both should be present
      # (file size > the runtime alone, which is ~200KB).
      sz=$(stat -c '%s' "$artifact")
      test "$sz" -gt 250000
      head -c 4 "$artifact" | grep -q ELF || \
        head -c 4 "$artifact" | od -c | head -1 | grep -q '177 E L F'
    '';
  };

  rust-tar-gz = e2e {
    name = "rust-tar-gz";
    format = "tar.gz";
    drv = rustLinux;
    info = rustInfo;
    expect = "${rustName}-${rustVersion}-x86_64-linux.tar.gz";
    assertScript = ''
      tmp=$(mktemp -d)
      tar -xzf "$artifact" -C "$tmp"
      test -x "$tmp/${rustName}-${rustVersion}/opt/${rustName}/bin/${rustName}"
    '';
  };

  rust-zip = e2e {
    name = "rust-zip";
    format = "zip";
    drv = rustLinux;
    info = rustInfo;
    expect = "${rustName}-${rustVersion}-x86_64-linux.zip";
    probeInputs = [ pkgs.unzip ];
    assertScript = ''
      tmp=$(mktemp -d)
      unzip -q "$artifact" -d "$tmp"
      test -x "$tmp/${rustName}-${rustVersion}/bin/${rustName}"
    '';
  };

  rust-flatpak = e2e {
    name = "rust-flatpak";
    format = "flatpak";
    drv = rustLinux;
    info = rustInfo;
    expect = "${rustName}-${rustVersion}.tar.gz";
    assertScript = ''
      bundleDir=$(dirname "$artifact")
      test -f "$bundleDir/com.example.${rustName}.yaml"
      test -x "$bundleDir/build.sh"
      grep -q "app-id: com.example.${rustName}" "$bundleDir/com.example.${rustName}.yaml"
      grep -q "runtime: org.freedesktop.Platform" "$bundleDir/com.example.${rustName}.yaml"

      tmp=$(mktemp -d)
      tar -xzf "$artifact" -C "$tmp"
      test -x "$tmp/opt/${rustName}/bin/${rustName}"
    '';
  };

  rust-snap = e2e {
    name = "rust-snap";
    format = "snap";
    drv = rustLinux;
    info = rustInfo;
    expect = "snap/snapcraft.yaml";
    assertScript = ''
      bundleDir=$(dirname "$(dirname "$artifact")")
      test -f "$artifact"
      test -x "$bundleDir/build.sh"
      grep -q "name: ${rustName}" "$artifact"
      grep -q "confinement: strict" "$artifact"
      grep -q "command: bin/${rustName}" "$artifact"
      test -x "$bundleDir/payload/opt/${rustName}/bin/${rustName}"
    '';
  };
}
// lib.optionalAttrs canRpm {
  rust-rpm = e2e {
    name = "rust-rpm";
    format = "rpm";
    drv = rustLinux;
    info = rustInfo;
    expect = "${rustName}-${rustVersion}-1.x86_64.rpm";
    probeInputs = [
      pkgs.rpm
      pkgs.cpio
    ];
    assertScript = ''
      tmp=$(mktemp -d)
      ( cd "$tmp" && rpm2cpio "$artifact" | cpio -idm 2>/dev/null )
      test -x "$tmp/opt/${rustName}/bin/${rustName}"
    '';
  };

  # A floor the binary meets is the version rpm requires.
  rust-rpm-glibc-floor = e2e {
    name = "rust-rpm-glibc-floor";
    format = "rpm";
    drv = rustLinux;
    info = rustInfo // {
      glibcFloor = "2.99";
    };
    expect = "${rustName}-${rustVersion}-1.x86_64.rpm";
    probeInputs = [ pkgs.rpm ];
    assertScript = ''
      rpm -qp --dbpath "$TMPDIR/rpmdb" --requires "$artifact" | grep -qxF "glibc >= 2.99"
    '';
  };
}
