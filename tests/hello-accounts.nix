# `info.groups` / `info.users`: the sysusers.d file and maintainer scripts on
# linux (applied by the real systemd-sysusers against a scratch root, and the
# shadow-utils fallback run under dash with stub tools), the macOS pkg
# scripts, the Windows batch files and their MSI / NSIS wiring, and the
# schema checks.
{ helpers }:

let
  inherit (helpers)
    bundler
    canNsis
    canRpm
    drv
    drvWin
    e2e
    info
    pkgs
    ;
  inherit (pkgs) lib;

  accountsInfo = info // {
    groups = {
      hello = {
        description = "Hello clients";
        addInstallingUser = true;
      };
      hellodata = {
        gid = 950;
        system = false;
      };
    };
    users = {
      hellod = {
        description = "Hello daemon";
        home = "/var/lib/hellod";
        createHome = true;
        extraGroups = [
          "hello"
          "dialout"
        ];
      };
      helloweb = {
        uid = 960;
        group = "hello";
      };
    };
    services = [
      {
        name = "hello-agent";
        exec = "/opt/hello/bin/hello";
        user = "hellod";
        group = "hello";
      }
    ];
  };

  # Windows has no primary groups and shares one namespace for users and
  # groups, so the service user joins the group instead.
  winInfo = info // {
    groups.hello = {
      description = "Hello clients";
      addInstallingUser = true;
    };
    users.hellod = {
      description = "Hello daemon";
      extraGroups = [ "hello" ];
    };
  };

  winTarget = {
    arch = "x86_64";
    os = "windows";
  };

  conf = "usr/lib/sysusers.d/hello.conf";

  # Logs every call instead of touching the build user's account database;
  # `getent` and `id` report nothing, as on a host without these accounts.
  stubTools = pkgs.runCommand "account-stubs" { } ''
    mkdir -p $out/bin
    for t in groupadd useradd usermod install; do
      printf '#!${pkgs.dash}/bin/dash\necho "%s $*" >> "$NBA_LOG"\n' "$t" > "$out/bin/$t"
    done
    printf '#!${pkgs.dash}/bin/dash\nexit 2\n' > $out/bin/getent
    printf '#!${pkgs.dash}/bin/dash\nexit 1\n' > $out/bin/id
    chmod +x $out/bin/*
  '';
  stubPath = lib.makeBinPath [
    stubTools
    pkgs.coreutils
    pkgs.gnugrep
  ];

  darwinPkg = bundler.bundle {
    inherit drv;
    format = "pkg";
    info = accountsInfo;
    target = {
      arch = "aarch64";
      os = "darwin";
    };
  };

  winBundle =
    format:
    bundler.bundle {
      inherit format;
      drv = drvWin;
      info = winInfo;
      target = winTarget;
    };

  rejects =
    format: extra:
    !(builtins.tryEval
      (bundler.bundle {
        inherit format;
        drv = if format == "msi" then drvWin else drv;
        target = if format == "msi" then winTarget else null;
        info = info // extra;
      }).info.name
    ).success;
in
{
  linux-accounts-deb = e2e {
    name = "linux-accounts-deb";
    format = "deb";
    inherit drv;
    info = accountsInfo;
    expect = "hello_*_amd64.deb";
    probeInputs = [
      pkgs.dpkg
      pkgs.dash
      pkgs.systemd
    ];
    assertScript = ''
      tmp=$(mktemp -d)
      dpkg-deb -R "$artifact" "$tmp/pkg"
      conf="$tmp/pkg/${conf}"
      cat "$conf"
      grep -qx 'g hello -' "$conf"
      grep -qx 'u hellod - "Hello daemon" /var/lib/hellod -' "$conf"
      grep -qx 'u helloweb 960:hello - - -' "$conf"
      grep -qx 'm hellod dialout' "$conf"
      # Regular accounts are left to useradd/groupadd.
      if grep -q hellodata "$conf"; then exit 1; fi
      for s in postinst prerm postrm; do dash -n "$tmp/pkg/DEBIAN/$s"; done

      # The real systemd-sysusers accepts the file.
      mkdir -p "$tmp/root/etc"
      printf 'root:x:0:0::/root:/bin/sh\n' > "$tmp/root/etc/passwd"
      printf 'root:x:0:\ndialout:x:20:\n' > "$tmp/root/etc/group"
      systemd-sysusers --root="$tmp/root" "$conf"
      grep -q '^hellod:x:[0-9]*:[0-9]*:Hello daemon:/var/lib/hellod:' "$tmp/root/etc/passwd"
      grep -q '^helloweb:x:960:' "$tmp/root/etc/passwd"
      grep -q '^hello:x:[0-9]*:hellod$' "$tmp/root/etc/group"
      grep -qx 'dialout:x:20:hellod' "$tmp/root/etc/group"

      # Without systemd-sysusers: shadow-utils, before the service starts.
      NBA_LOG=$tmp/fresh SUDO_USER=alice PATH=${stubPath} \
        ${pkgs.dash}/bin/dash "$tmp/pkg/DEBIAN/postinst" configure
      cat "$tmp/fresh"
      grep -qx 'groupadd -r hello' "$tmp/fresh"
      grep -qx 'groupadd -g 950 hellodata' "$tmp/fresh"
      grep -qx 'groupadd -r hellod' "$tmp/fresh"
      grep -qx 'useradd -r -g hellod -d /var/lib/hellod -s .* -c Hello daemon -M hellod' "$tmp/fresh"
      grep -qx 'useradd -r -u 960 -g hello -d / -s .* -M helloweb' "$tmp/fresh"
      grep -qx 'usermod -a -G dialout hellod' "$tmp/fresh"
      grep -q '^install -d -m 0750 -o hellod .* /var/lib/hellod$' "$tmp/fresh"
      grep -qx 'usermod -a -G hello alice' "$tmp/fresh"
      # Accounts come before the unit is enabled.
      test "$(grep -n 'systemd-sysusers' "$tmp/pkg/DEBIAN/postinst" | head -1 | cut -d: -f1)" \
        -lt "$(grep -n 'systemctl enable' "$tmp/pkg/DEBIAN/postinst" | cut -d: -f1)"

      # An upgrade leaves the installing user's memberships alone.
      NBA_LOG=$tmp/upgrade SUDO_USER=alice PATH=${stubPath} \
        ${pkgs.dash}/bin/dash "$tmp/pkg/DEBIAN/postinst" configure 2.12.2
      if grep -q alice "$tmp/upgrade"; then exit 1; fi

      # Removal never deletes accounts.
      if grep -qE 'userdel|groupdel' "$tmp/pkg/DEBIAN/prerm" "$tmp/pkg/DEBIAN/postrm"; then exit 1; fi
    '';
  };

  linux-accounts-archlinux = e2e {
    name = "linux-accounts-archlinux";
    format = "archlinux";
    inherit drv;
    info = accountsInfo;
    expect = "hello-*-1-x86_64.pkg.tar.zst";
    probeInputs = [
      pkgs.zstd
      pkgs.gnutar
    ];
    assertScript = ''
      tmp=$(mktemp -d)
      tar --zstd -xf "$artifact" -C "$tmp"
      test -f "$tmp/${conf}"
      bash -n "$tmp/.INSTALL"
      sed -n '/^post_install()/,/^}/p' "$tmp/.INSTALL" | grep -q 'systemd-sysusers'
      sed -n '/^post_install()/,/^}/p' "$tmp/.INSTALL" | grep -q 'SUDO_USER'
      sed -n '/^post_upgrade()/,/^}/p' "$tmp/.INSTALL" | grep -q 'systemd-sysusers'
      if sed -n '/^post_upgrade()/,/^}/p' "$tmp/.INSTALL" | grep -q 'SUDO_USER'; then exit 1; fi
    '';
  };

  # Archives carry the file for whoever unpacks them into /.
  linux-accounts-tar = e2e {
    name = "linux-accounts-tar";
    format = "tar.gz";
    inherit drv;
    info = accountsInfo;
    expect = "hello-*-x86_64-linux.tar.gz";
    assertScript = ''
      tar -tzf "$artifact" | grep -qx 'hello-2.12.3/${conf}'
    '';
  };

  darwin-accounts-pkg-scripts =
    pkgs.runCommand "e2e-darwin-accounts-pkg-scripts"
      {
        nativeBuildInputs = [ pkgs.dash ];
        pre = pkgs.writeText "preinstall" darwinPkg.preinstallText;
        post = pkgs.writeText "postinstall" darwinPkg.postinstallText;
      }
      ''
        set -euo pipefail
        dash -n "$pre"
        dash -n "$post"
        grep -qF "pkgutil --pkg-info 'com.example.hello'" "$pre"
        grep -qF "nba_create_group 'hello' ''' 1 'Hello clients'" "$post"
        grep -qF "nba_create_group 'hellodata' '950' 0" "$post"
        grep -qF "nba_create_user 'helloweb' '960' 1 'hello'" "$post"
        grep -qF "nba_create_user 'hellod' ''' 1 ''' 'Hello daemon' '/var/lib/hellod' '/usr/bin/false'" "$post"
        grep -qF "dseditgroup -o edit -a 'hellod' -t user 'dialout'" "$post"
        grep -qF 'dseditgroup -o edit -a "$nba_user" -t user '"'hello'" "$post"
        # Accounts before launchd loads the daemon that runs as one.
        test "$(grep -n 'nba_create_user .hellod' "$post" | cut -d: -f1)" \
          -lt "$(grep -n 'launchctl load' "$post" | cut -d: -f1)"
        if grep -qE 'dscl . -delete|dseditgroup -o delete' "$post"; then exit 1; fi
        touch $out
      '';

  windows-accounts-msi = e2e {
    name = "windows-accounts-msi";
    format = "msi";
    drv = drvWin;
    info = winInfo;
    target = winTarget;
    expect = "hello-*-x64.msi";
    probeInputs = [ pkgs.msitools ];
    assertScript = ''
      actions=$(msiinfo export "$artifact" CustomAction | tr -d '\r')
      grep -F 'install-accounts.bat' <<<"$actions" | grep -qF '[LogonUser]'
      grep -qF 'uninstall-accounts.bat' <<<"$actions"
      seq=$(msiinfo export "$artifact" InstallExecuteSequence | tr -d '\r')
      grep -qP '^AccountsCreate\tNOT REMOVE="ALL"\t' <<<"$seq"
      grep -qP '^AccountsRemove\tREMOVE="ALL" AND NOT UPGRADINGPRODUCTCODE\t' <<<"$seq"
      tmp=$(mktemp -d)
      msiextract -C "$tmp" "$artifact" >/dev/null
      bat=$(find "$tmp" -name install-accounts.bat)
      grep -qF 'net localgroup "hello" /add /comment:"Hello clients"' "$bat"
      grep -qF 'net user "hellod" /add /active:no /passwordreq:no /comment:"Hello daemon"' "$bat"
      grep -qF 'net localgroup "hello" "hellod" /add' "$bat"
      grep -qF 'net localgroup "hello" "%~1" /add' "$bat"
      unbat=$(find "$tmp" -name uninstall-accounts.bat)
      grep -qF 'reg query "%NBA_KEY%" /v "user:hellod"' "$unbat"
      grep -qF 'net localgroup "hello" /delete' "$unbat"
    '';
  };

  windows-accounts-nsis-script =
    let
      b = winBundle "nsis";
    in
    pkgs.runCommand "e2e-windows-accounts-nsis-script"
      {
        nsi = pkgs.writeText "installer.nsi" b.nsi;
        bat = pkgs.writeText "install-accounts.bat" b.accountsBats.install;
      }
      ''
        set -euo pipefail
        grep -qF '"$INSTDIR\install-accounts.bat" "$1\$0"' "$nsi"
        grep -qF '"$INSTDIR\uninstall-accounts.bat"' "$nsi"
        grep -qF 'set "NBA_KEY=HKLM\Software\hello\Accounts"' "$bat"
        touch $out
      '';

  accounts-schema =
    assert rejects "deb" { groups.Hello = { }; };
    assert rejects "deb" { groups.hello.description = "it's"; };
    assert rejects "deb" { users.hellod.home = "var/lib"; };
    assert rejects "deb" { users.hellod.createHome = true; };
    assert rejects "deb" {
      groups.a.gid = 900;
      groups.b.gid = 900;
    };
    assert rejects "msi" {
      windows.scope = "perUser";
      groups.hello = { };
    };
    assert rejects "msi" { users.a-very-long-user-name-x = { }; };
    assert rejects "msi" {
      users.hello = { };
      groups.hello = { };
    };
    assert
      !rejects "deb" {
        users.hello = { };
        groups.hello = { };
      };
    pkgs.runCommand "check-accounts-schema" { } "touch $out";
}
// lib.optionalAttrs canRpm {
  linux-accounts-rpm = e2e {
    name = "linux-accounts-rpm";
    format = "rpm";
    inherit drv;
    info = accountsInfo;
    expect = "hello-*-1.x86_64.rpm";
    probeInputs = [ pkgs.rpm ];
    assertScript = ''
      rpm -qlp "$artifact" | grep -qx "/${conf}"
      scripts=$(rpm -qp --scripts "$artifact")
      grep -qF 'systemd-sysusers /${conf}' <<<"$scripts"
      grep -qF 'if [ "$1" = 1 ]; then' <<<"$scripts"
    '';
  };
}
// lib.optionalAttrs canNsis {
  windows-accounts-nsis = e2e {
    name = "windows-accounts-nsis";
    format = "nsis";
    drv = drvWin;
    info = winInfo;
    target = winTarget;
    expect = "hello-*-x64-setup.exe";
    assertScript = "true";
  };
}
