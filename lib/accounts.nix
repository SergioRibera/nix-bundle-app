# System groups and users (`info.groups`, `info.users`) rendered for each
# installer: a sysusers.d file plus maintainer-script shell on linux, a
# dscl/dseditgroup postinstall on macOS and batch files on Windows.
#
# Every value interpolated here went through the schema: names match
# `[a-z_][a-z0-9_-]*`, descriptions and paths use a quote-free charset, so
# single-quoting them is enough for sh and double-quoting for cmd.
{ lib }:

let
  groupsOf = meta: lib.attrValues (meta.groups or { });
  usersOf = meta: lib.attrValues (meta.users or { });

  hasAccounts = meta: groupsOf meta != [ ] || usersOf meta != [ ];

  # Groups the person installing the package joins on a fresh install.
  installingUserGroups =
    meta: map (g: g.name) (builtins.filter (g: g.addInstallingUser) (groupsOf meta));

  declaredGroup = meta: name: lib.findFirst (g: g.name == name) null (groupsOf meta);

  # A group sysusers may create or use: a declared system group or one that
  # is not declared at all (an existing group such as `dialout`).
  sysusersGroup =
    meta: name:
    let
      g = declaredGroup meta name;
    in
    g == null || g.system;

  q = s: "'${s}'";
  optId = flag: id: lib.optionalString (id != null) " ${flag} ${toString id}";

  homeOf =
    os: u:
    if u.home != null then
      u.home
    else if u.system then
      {
        linux = "/";
        darwin = "/var/empty";
      }
      .${os}
    else
      {
        linux = "/home/${u.name}";
        darwin = "/Users/${u.name}";
      }
      .${os};

  # Memberships of a user: the primary group on Windows (which has none)
  # and the supplementary groups everywhere.
  extraGroupsOf = u: u.extraGroups;

  # ---------------------------------------------------------------- linux

  sysusersPath = meta: "/usr/lib/sysusers.d/${meta.name}.conf";

  # Plain `u` (not `u!`, systemd 257+) so older distros parse the file.
  sysusersConf =
    meta:
    let
      sysGroups = builtins.filter (g: g.system) (groupsOf meta);
      sysUsers = builtins.filter (u: u.system && (u.group == null || sysusersGroup meta u.group)) (
        usersOf meta
      );
      field = v: if v == null || v == "" then "-" else v;
      gecos = d: if d == "" then "-" else ''"${d}"'';
      idOf =
        u:
        (if u.uid == null then "-" else toString u.uid)
        + lib.optionalString (u.group != null) ":${u.group}";
      lines =
        map (g: "g ${g.name} ${if g.gid == null then "-" else toString g.gid}") sysGroups
        ++ map (u: "u ${u.name} ${idOf u} ${gecos u.description} ${field u.home} ${field u.shell}") sysUsers
        ++ lib.concatMap (
          u: map (g: "m ${u.name} ${g}") (builtins.filter (sysusersGroup meta) (extraGroupsOf u))
        ) sysUsers;
    in
    if lines == [ ] then
      null
    else
      lib.concatStringsSep "\n" ([ "# ${meta.name}: system accounts" ] ++ lines) + "\n";

  # Creates what is missing: systemd-sysusers for the system accounts, then
  # shadow-utils for everything, which also covers regular accounts and
  # hosts without systemd-sysusers. Failures warn instead of aborting the
  # package transaction.
  linuxEnsure =
    meta:
    let
      users = usersOf meta;
      warn = what: ''echo "${meta.name}: could not ${what}" >&2'';
      needsNologin = lib.any (u: u.shell == null) users;

      groupLine =
        g:
        "getent group ${q g.name} >/dev/null 2>&1 || groupadd${lib.optionalString g.system " -r"}${optId "-g" g.gid} ${q g.name} || ${warn "create group ${g.name}"}";

      userBlock =
        u:
        let
          sys = lib.optionalString u.system " -r";
          primary = if u.group != null then u.group else u.name;
          # A group named after the user, with the uid as gid when it is free.
          implicitGroup = lib.optionalString (u.group == null) (
            "  getent group ${q u.name} >/dev/null 2>&1 || "
            + lib.optionalString (
              u.uid != null
            ) "groupadd${sys} -g ${toString u.uid} ${q u.name} 2>/dev/null || "
            + "groupadd${sys} ${q u.name} || ${warn "create group ${u.name}"}\n"
          );
          shell = if u.shell != null then q u.shell else ''"$nba_nologin"'';
          comment = lib.optionalString (u.description != "") " -c ${q u.description}";
        in
        ''
          if ! getent passwd ${q u.name} >/dev/null 2>&1; then
          ${implicitGroup}  useradd${sys}${optId "-u" u.uid} -g ${q primary} -d ${q (homeOf "linux" u)} -s ${shell}${comment} -M ${q u.name} || ${warn "create user ${u.name}"}
          fi
        '';

      memberLine =
        u: g:
        "id -nG ${q u.name} 2>/dev/null | tr ' ' '\\n' | grep -qx ${q g} || usermod -a -G ${q g} ${q u.name} || ${warn "add ${u.name} to ${g}"}";

      homeLine =
        u:
        let
          h = homeOf "linux" u;
        in
        ''[ -d ${q h} ] || install -d -m 0750 -o ${q u.name} -g "$(id -gn ${q u.name})" ${q h} || ${warn "create ${h}"}'';
    in
    lib.optionalString (hasAccounts meta) (
      lib.concatStringsSep "\n" (
        lib.optional (sysusersConf meta != null) ''
          if command -v systemd-sysusers >/dev/null 2>&1; then
            systemd-sysusers ${sysusersPath meta} || ${warn "apply ${sysusersPath meta}"}
          fi''
        ++ lib.optional needsNologin ''
          nba_nologin=/usr/sbin/nologin
          for nba_s in /usr/sbin/nologin /sbin/nologin /usr/bin/nologin /bin/false; do
            if [ -x "$nba_s" ]; then nba_nologin=$nba_s; break; fi
          done''
        ++ map groupLine (groupsOf meta)
        ++ map userBlock users
        ++ lib.concatMap (u: map (memberLine u) (extraGroupsOf u)) users
        ++ map homeLine (builtins.filter (u: u.createHome) users)
      )
      + "\n"
    );

  # `SUDO_USER` (sudo, apt/dnf/pacman run through sudo) or `PKEXEC_UID`
  # (pkexec). Wrapped by each format in its own fresh-install test.
  linuxInstallingUser =
    meta: freshInstall:
    let
      groups = installingUserGroups meta;
    in
    lib.optionalString (groups != [ ]) ''
      if ${freshInstall}; then
        nba_user=
        if [ -n "''${SUDO_USER:-}" ]; then
          nba_user=$SUDO_USER
        elif [ -n "''${PKEXEC_UID:-}" ]; then
          nba_user=$(getent passwd "$PKEXEC_UID" | cut -d: -f1)
        fi
        if [ -n "$nba_user" ] && [ "$nba_user" != root ]; then
          ${lib.concatMapStringsSep "\n    " (
            g:
            ''usermod -a -G ${q g} "$nba_user" && echo "${meta.name}: added $nba_user to ${g}; log in again to use it" || echo "${meta.name}: could not add $nba_user to ${g}" >&2''
          ) groups}
        fi
      fi
    '';

  # ---------------------------------------------------------------- macOS

  # Receipts are written before postinstall runs, so preinstall records
  # whether this is an upgrade for postinstall to read.
  darwinUpgradeMarker = meta: ''"''${INSTALLER_TEMP:-/private/tmp}/${meta.bundleId}.upgrade"'';

  darwinPreinstall =
    meta:
    lib.optionalString (installingUserGroups meta != [ ]) ''
      if /usr/sbin/pkgutil --pkg-info ${q meta.bundleId} >/dev/null 2>&1; then
        /usr/bin/touch ${darwinUpgradeMarker meta}
      fi
    '';

  # System ids are picked from 499 down to 400: Apple's own accounts sit
  # lower and macOS hides ids under 500 from the login window.
  darwinPostinstall =
    meta:
    let
      users = usersOf meta;
      groups = installingUserGroups meta;
      warn = what: ''echo "${meta.name}: could not ${what}" >&2'';
      bool = b: if b then "1" else "0";
      opt = v: if v == null then "''" else q (toString v);

      groupLine =
        g:
        "nba_create_group ${q g.name} ${opt g.gid} ${bool g.system} ${q g.description} || ${warn "create group ${g.name}"}";
      userLine =
        u:
        "nba_create_user ${q u.name} ${opt u.uid} ${bool u.system} ${opt u.group} ${q u.description} ${q (homeOf "darwin" u)} ${
          q (if u.shell != null then u.shell else "/usr/bin/false")
        } || ${warn "create user ${u.name}"}";
      memberLine =
        u: g:
        "/usr/sbin/dseditgroup -o checkmember -m ${q u.name} ${q g} >/dev/null 2>&1 || /usr/sbin/dseditgroup -o edit -a ${q u.name} -t user ${q g} || ${warn "add ${u.name} to ${g}"}";
      homeLine =
        u:
        let
          h = homeOf "darwin" u;
        in
        ''[ -d ${q h} ] || { /bin/mkdir -p ${q h} && /usr/sbin/chown ${q u.name}:"$(/usr/bin/id -gn ${q u.name})" ${q h} && /bin/chmod 750 ${q h}; } || ${warn "create ${h}"}'';
    in
    lib.optionalString (hasAccounts meta) (
      ''
        nba_uids() { /usr/bin/dscl . -list /Users UniqueID 2>/dev/null | /usr/bin/awk '{print $2}'; }
        nba_gids() { /usr/bin/dscl . -list /Groups PrimaryGroupID 2>/dev/null | /usr/bin/awk '{print $2}'; }
        # First id from $1 towards $2 (step $3) that no user or group holds.
        nba_free_id() {
          nba_used=$(nba_uids; nba_gids)
          nba_i=$1
          while [ "$nba_i" -ne "$2" ]; do
            if ! printf '%s\n' "$nba_used" | /usr/bin/grep -qx "$nba_i"; then
              echo "$nba_i"
              return 0
            fi
            nba_i=$((nba_i + $3))
          done
          return 1
        }
        nba_pick_id() {
          if [ "$1" = 1 ]; then nba_free_id 499 399 -1; else nba_free_id 501 60000 1; fi
        }
        # name gid system realname
        nba_create_group() {
          /usr/bin/dscl . -read "/Groups/$1" >/dev/null 2>&1 && return 0
          nba_gid=$2
          if [ -z "$nba_gid" ]; then
            nba_gid=$(nba_pick_id "$3") || return 1
          elif nba_gids | /usr/bin/grep -qx "$nba_gid"; then
            echo "gid $nba_gid is taken" >&2
            return 1
          fi
          /usr/sbin/dseditgroup -o create -i "$nba_gid" -r "''${4:-$1}" "$1"
        }
        # name uid system primary-group realname home shell
        nba_create_user() {
          /usr/bin/dscl . -read "/Users/$1" >/dev/null 2>&1 && return 0
          nba_uid=$2
          if [ -z "$nba_uid" ]; then
            nba_uid=$(nba_pick_id "$3") || return 1
          elif nba_uids | /usr/bin/grep -qx "$nba_uid"; then
            echo "uid $nba_uid is taken" >&2
            return 1
          fi
          nba_group=$4
          if [ -z "$nba_group" ]; then
            nba_group=$1
            nba_g=$nba_uid
            if nba_gids | /usr/bin/grep -qx "$nba_g"; then nba_g=; fi
            nba_create_group "$1" "$nba_g" "$3" "$5" || return 1
          fi
          nba_pgid=$(/usr/bin/dscl . -read "/Groups/$nba_group" PrimaryGroupID 2>/dev/null | /usr/bin/awk '{print $2}')
          if [ -z "$nba_pgid" ]; then
            echo "group $nba_group does not exist" >&2
            return 1
          fi
          /usr/bin/dscl . -create "/Users/$1" &&
            /usr/bin/dscl . -create "/Users/$1" UniqueID "$nba_uid" &&
            /usr/bin/dscl . -create "/Users/$1" PrimaryGroupID "$nba_pgid" &&
            /usr/bin/dscl . -create "/Users/$1" UserShell "$7" &&
            /usr/bin/dscl . -create "/Users/$1" NFSHomeDirectory "$6" &&
            /usr/bin/dscl . -create "/Users/$1" RealName "''${5:-$1}" &&
            /usr/bin/dscl . -create "/Users/$1" Password '*' || return 1
          if [ "$3" = 1 ]; then /usr/bin/dscl . -create "/Users/$1" IsHidden 1; fi
        }
      ''
      + lib.concatStringsSep "\n" (
        map groupLine (groupsOf meta)
        ++ map userLine users
        ++ lib.concatMap (u: map (memberLine u) (extraGroupsOf u)) users
        ++ map homeLine (builtins.filter (u: u.createHome) users)
      )
      + "\n"
      + lib.optionalString (groups != [ ]) ''
        nba_marker=${darwinUpgradeMarker meta}
        if [ ! -e "$nba_marker" ]; then
          nba_user=$(/usr/bin/stat -f %Su /dev/console 2>/dev/null || true)
          case "$nba_user" in ""|root|loginwindow|_mbsetupuser) nba_user=''${SUDO_USER:-} ;; esac
          if [ -n "$nba_user" ] && [ "$nba_user" != root ]; then
            ${lib.concatMapStringsSep "\n    " (
              g:
              ''/usr/sbin/dseditgroup -o edit -a "$nba_user" -t user ${q g} || ${warn "add $nba_user to ${g}"}''
            ) groups}
          fi
        fi
        /bin/rm -f "$nba_marker"
      ''
      + ''
        /usr/bin/dscacheutil -flushcache 2>/dev/null || true
      ''
    );

  # -------------------------------------------------------------- Windows

  # Accounts the installer created are listed under `windowsRegKey`, so the
  # uninstaller deletes only those, and a value there tells a fresh install
  # from an upgrade. Windows has no primary group and no system range:
  # users are created disabled and without a password, and system users are
  # hidden from the sign-in screen.
  windowsRegKey = meta: "HKLM\\Software\\${meta.name}\\Accounts";
  userListKey = "HKLM\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Winlogon\\SpecialAccounts\\UserList";

  # `net user /comment` takes at most 48 characters.
  winComment = max: d: lib.optionalString (d != "") " /comment:\"${builtins.substring 0 max d}\"";

  windowsInstallBat =
    meta:
    { win64 }:
    let
      view = lib.optionalString win64 " /reg:64";
      users = usersOf meta;
      groupBlock = g: ''
        net localgroup "${g.name}" >nul 2>&1
        if errorlevel 1 (
          net localgroup "${g.name}" /add${winComment 256 g.description} >nul && reg add "%NBA_KEY%" /v "group:${g.name}" /d 1 /f >nul
        )
      '';
      userBlock = u: ''
        net user "${u.name}" >nul 2>&1
        if errorlevel 1 (
          net user "${u.name}" /add /active:no /passwordreq:no${winComment 48 u.description} >nul && reg add "%NBA_KEY%" /v "user:${u.name}" /d 1 /f >nul
          ${lib.optionalString u.system ''reg add "${userListKey}" /v "${u.name}" /t REG_DWORD /d 0 /f${view} >nul''}
        )
      '';
      memberLine = u: g: ''net localgroup "${g}" "${u.name}" /add >nul 2>&1'';
      groups = installingUserGroups meta;
    in
    lib.optionalString (hasAccounts meta) ''
      @echo off
      rem Creates the local groups and users ${meta.name} needs; %1 is the installing user.
      setlocal
      set "NBA_KEY=${windowsRegKey meta}"
      set "NBA_FRESH=1"
      reg query "%NBA_KEY%" /v installed >nul 2>&1 && set "NBA_FRESH="
      reg add "%NBA_KEY%" /v installed /d 1 /f >nul
      ${lib.concatMapStrings groupBlock (groupsOf meta)}
      ${lib.concatMapStrings userBlock users}
      ${lib.concatStringsSep "\n" (
        lib.concatMap (
          u: map (memberLine u) (lib.optional (u.group != null) u.group ++ u.extraGroups)
        ) users
      )}
      ${lib.optionalString (groups != [ ]) ''
        if defined NBA_FRESH if not "%~1"=="" (
          ${lib.concatMapStringsSep "\n  " (g: ''net localgroup "${g}" "%~1" /add >nul 2>&1'') groups}
        )
      ''}
      exit /b 0
    '';

  windowsUninstallBat =
    meta:
    { win64 }:
    let
      view = lib.optionalString win64 " /reg:64";
      userBlock = u: ''
        reg query "%NBA_KEY%" /v "user:${u.name}" >nul 2>&1
        if not errorlevel 1 (
          net user "${u.name}" /delete >nul 2>&1
          reg delete "${userListKey}" /v "${u.name}" /f${view} >nul 2>&1
        )
      '';
      groupBlock = g: ''
        reg query "%NBA_KEY%" /v "group:${g.name}" >nul 2>&1
        if not errorlevel 1 net localgroup "${g.name}" /delete >nul 2>&1
      '';
    in
    lib.optionalString (hasAccounts meta) ''
      @echo off
      rem Deletes the local groups and users the ${meta.name} installer created.
      setlocal
      set "NBA_KEY=${windowsRegKey meta}"
      ${lib.concatMapStrings userBlock (usersOf meta)}
      ${lib.concatMapStrings groupBlock (groupsOf meta)}
      reg delete "%NBA_KEY%" /f >nul 2>&1
      exit /b 0
    '';
in
{
  inherit
    hasAccounts
    installingUserGroups
    sysusersPath
    sysusersConf
    linuxEnsure
    linuxInstallingUser
    darwinPreinstall
    darwinPostinstall
    windowsInstallBat
    windowsUninstallBat
    ;
}
