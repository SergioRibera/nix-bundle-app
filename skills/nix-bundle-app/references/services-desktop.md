# Desktop entries + cross-OS services

Both are declared as Nix structs once; the bundler materialises them into per-OS files at the right paths.

## Desktop entries

```nix
info.desktopEntries = [{
  name = "My App";
  exec = "/opt/my-app/bin/my-app %F";
  categories = [ "Utility" "Development" ];
  icon = "my-app";
  iconPath = ./assets/icon.png;
  mimeTypes = [ "text/x-myproject" ];
  keywords = [ "editor" "notes" ];
}];
```

Materialises into:

| OS | Output |
|----|--------|
| linux (deb/rpm/archlinux/appimage/flatpak/snap) | `/usr/share/applications/<file>.desktop` |
| linux (icon) | `/usr/share/icons/hicolor/512x512/apps/<icon>.png` |
| darwin (`.app`) | `Info.plist` `CFBundleDocumentTypes` for `mimeTypes` |
| windows | shortcut + file-type associations (NSIS) |

### All desktop entry fields

| Field | Type | Maps to `.desktop` field |
|-------|------|-------------------------|
| `name` | str | `Name=` |
| `exec` | str | `Exec=` (supports `%F %U %f %u`) |
| `type` | enum `Application` / `Link` / `Directory` (default `Application`) | `Type=` |
| `genericName` | str/null | `GenericName=` |
| `comment` | str/null | `Comment=` (tooltip) |
| `tryExec` | str/null | `TryExec=` — entry hidden if this path doesn't exist |
| `icon` | str/null | `Icon=` (theme name) |
| `iconPath` | path/null | actual file, copied to hicolor 512×512 |
| `categories` | [str] | `Categories=` — see XDG menu spec (`Utility`, `Development`, `Game`, …) |
| `mimeTypes` | [str] | `MimeType=` |
| `keywords` | [str] | `Keywords=` |
| `terminal` | bool (default `false`) | `Terminal=` |
| `startupNotify` | bool/null | `StartupNotify=` |
| `startupWMClass` | str/null | `StartupWMClass=` |
| `noDisplay` | bool (default `false`) | `NoDisplay=` |
| `hidden` | bool (default `false`) | `Hidden=` |
| `dbusActivatable` | bool (default `false`) | `DBusActivatable=` |
| `prefersNonDefaultGPU` | bool (default `false`) | `PrefersNonDefaultGPU=` |
| `singleMainWindow` | bool (default `false`) | `SingleMainWindow=` |
| `fileName` | str (default `<name>.desktop`) | output filename |
| `actions` | `{ <id> = { name; exec; icon ? null; }; }` | XDG `Actions=` + `[Desktop Action <id>]` sections |
| `extra` | attrs | freeform key/values appended to the `.desktop` |

## Services

```nix
info.services = [{
  name = "my-agent";
  exec = "/opt/my-app/bin/my-app --daemon";
  description = "Background worker for My App";
  user = "myapp";
  group = "myapp";
  environment = { LOG_LEVEL = "info"; PORT = 8080; };
  restart = "on-failure";
  type = "simple";
}];
```

Materialises into:

| OS | Output |
|----|--------|
| linux | `/lib/systemd/system/<name>.service`, enabled via `postinst` |
| darwin (`pkg`) | `/Library/LaunchDaemons/<label>.plist`, loaded via `postinstall` |
| windows (NSIS) | `install-services.bat` / `uninstall-services.bat`, run from installer sections |
| windows (MSI) | native `<ServiceInstall>` + `<ServiceControl>` rows |
| darwin (`brew`) | `service do … end` block in `Formula.rb` |

### Generic fields

| Field | Type | Default |
|-------|------|---------|
| `name` | str | — |
| `exec` | str | — |
| `description` | str | `""` |
| `user` / `group` | str/null | `null` |
| `workingDirectory` | str/null | `null` |
| `environment` | attrs of str/int | `{}` |
| `restart` | enum `always` / `on-failure` / `no` | `"on-failure"` |
| `restartSec` | uint | `5` |
| `startAtBoot` | bool | `true` |
| `after` | [str] | `[ "network.target" ]` |
| `requires` | [str] | `[]` |
| `wants` | [str] | `[]` |
| `type` | enum `simple` / `exec` / `forking` / `oneshot` / `notify` / `dbus` | `"simple"` |
| `stdout` / `stderr` | str/null | `null` |

### Per-OS overrides

`services.*.systemd`:
- `wantedBy` — defaults to `[ "multi-user.target" ]`.
- `unitOverrides` — extra `[Unit]` key=value pairs.
- `serviceOverrides` — extra `[Service]` pairs; a list is written space separated, `null` drops a generated field (`RestartSec = null;`).
- `serviceLines` — `[Service]` directives written once per list entry (`DeviceAllow = [ "/dev/net/tun rw" ];`); `""` writes an empty value (`CapabilityBoundingSet = [ "" ];` drops every capability).
- `installOverrides` — extra `[Install]` pairs.

`services.*.launchd`:
- `label` — defaults to the service `name`.
- `processType` — `Interactive` / `Background` / `Standard` / `Adaptive`.
- `keepAlive` — bool, or a dict of bool conditions (`{ SuccessfulExit = false; }`: restart only after a failed exit).
- `runAtLoad` — bool.
- `throttleInterval` — uint seconds.
- `exitTimeOut` — seconds between SIGTERM and SIGKILL.
- `standardOutPath` / `standardErrorPath` — launchd-only log files; the service's `stdout` / `stderr` when null.
- `abandonProcessGroup` — bool.

`services.*.windows`:
- `serviceName` — defaults to `name`.
- `displayName` — defaults to `description`.
- `account` — `LocalSystem` / `NetworkService` / `LocalService` (`NT AUTHORITY\...`, empty password) / `Virtual` (`NT SERVICE\<serviceName>`) / any other name as given (`.\user`, `DOMAIN\user`; needs a password set by an administrator).
- `start` — `auto` / `delayed-auto` / `demand` / `disabled`.
- `errorControl` — `ignore` / `normal` / `severe` / `critical`.
- `depends` — list of windows service names this depends on.
- `failureActions` — `[ { action = "restart" | "reboot"; delayMs; } ]` for the first, second and later failures (`sc failure`); `failureResetPeriod` (seconds, default 86400); `failureActionsOnNonCrash` (`sc failureflag <name> 1`).

On Windows each service runs its own binary (`<exec basename>.exe` in the install folder, quoted in `binPath=`), and `environment` goes to the service's registry `Environment` value. NSIS sets environment, failure actions and delayed start right after `sc create`; the MSI does it from `configure-services.bat`, a deferred custom action between `InstallServices` and `StartServices`.

## Services declared by an istmo app

istmo-build writes the services an app declares in Rust (`DesktopServiceContract`) to `desktop-services.json` (format `istmo-desktop-services`, version 1). Import it instead of restating them:

```nix
info.istmoServices = ./desktop-services.json;   # path, or the parsed attrs
info.services = [ /* native entries are kept and added */ ];
# as a function: nix-bundle-app.lib.importIstmoServices ./desktop-services.json
```

Each contract becomes one entry named after its `label`, rendered as istmo renders it:

| istmo | becomes |
|----|----|
| `label` | `name`, launchd `label`, `windows.serviceName` |
| `exec_path` + `args` | `exec` |
| `description`, `working_directory`, `user`, `group`, `env` | `description`, `workingDirectory`, `user`, `group`, `environment` |
| `restart` `never`/`on-failure`/`always` | `restart` `no`/`on-failure`/`always`; launchd `keepAlive` `{ SuccessfulExit = false; }` for `on-failure`, else `launchd_keep_alive` (null: `always`); Windows three restarts unless `never` |
| `restart_delay_ms` | `RestartSec=` (none when null), launchd `throttleInterval` (whole seconds, ≥ 1), Windows restart delay (else 5 s / 10 s / 30 s) |
| `start_type` `auto`/`manual`/`disabled` | `startAtBoot` (auto only), launchd `runAtLoad`, `windows.start` `auto` (`delayed-auto`) / `demand` / `disabled` |
| `after`, `systemd.wants`, `systemd.wanted_by` | `after` (exactly; no `network.target`), `wants`, `systemd.wantedBy` (empty: `multi-user.target`) |
| `stop_timeout_seconds` | `TimeoutStopSec=`, launchd `exitTimeOut`, default Windows failure reset (×2) |
| `systemd.*` | `type` (`notify` adds `NotifyAccess=main`), `DynamicUser=`, `WatchdogSec=`, capabilities, hardening switches, `RestrictAddressFamilies=`, `SystemCallFilter=`, `<Kind>Directory=` + mode, `ReadWritePaths=` via `serviceOverrides`; `DeviceAllow=` lines, empty bounding set and `extra` via `serviceLines` |
| `launchd.*` | `standardOutPath`, `standardErrorPath`, `processType` (systemd output is not redirected) |
| `windows_display_name`, `windows_dependencies`, `windows.*` | `windows.displayName`, `depends`, `account` (null: `user`, else `LocalSystem`), `failureActions`, `failureResetPeriod`, `failureActionsOnNonCrash` |

Evaluation fails, naming the service and field, on: another `format` or `version`; unknown or missing keys at any level; wrong types or enum values; `scope = "user"` (system services only); a relative `exec_path`, or `exec_path`/`args` with whitespace, quotes, `\`, `%`, `$` or `;`; `"`/`%` in description or display name, `%` in `working_directory`, `"`/`\`/`%` in env values, invalid or repeated env names; repeated labels; a `systemd.extra` directive the import already writes.

## System groups and users

```nix
info.users.my-app = {
  description = "My App daemon";
  home = "/var/lib/my-app";
  createHome = true;
  extraGroups = [ "my-app-clients" ];
};
info.groups.my-app-clients = {
  description = "My App clients";
  addInstallingUser = true;
};
```

| Format | Creation | On uninstall |
|----|----|----|
| deb / rpm / archlinux | `/usr/lib/sysusers.d/<name>.conf` + `systemd-sysusers` in `postinst` / `%post` / `.install`, then `groupadd`/`useradd`/`usermod` for what is missing | kept (id reuse) |
| tar.* (linux) | ships the sysusers.d file only | — |
| pkg / productbuild | `dseditgroup` / `dscl` in `postinstall`; free ids 499→400 (system) or 501+ (regular) | kept (id reuse) |
| msi / nsis (per machine) | `install-accounts.bat` (`net localgroup` / `net user`, users disabled without password) | only accounts the installer created; upgrades keep them |
| appimage / flatpak / snap / app / dmg / brew | ignored, eval warning | — |

Accounts are created before services are enabled/loaded; at boot systemd already orders units after `systemd-sysusers.service`. `addInstallingUser` only acts on a fresh install (deb `configure` without a previous version, rpm `$1 = 1`, arch `post_install`, macOS without a receipt, Windows without the installer's registry marker). Windows services still run as `windows.account`, not as declared users.

## Common patterns

### GUI app + tray daemon

Combine: one `desktopEntries` for the GUI binary, one `services` for the daemon.

```nix
info = {
  desktopEntries = [{
    name = "My App";
    exec = "/opt/my-app/bin/my-app";
    categories = [ "Utility" ];
    icon = "my-app";
    iconPath = ./assets/icon.png;
  }];

  services = [{
    name = "my-app-agent";
    exec = "/opt/my-app/bin/my-app --agent";
    description = "Sync agent for My App";
    restart = "always";
  }];
};
```

### CLI daemon, no GUI

Just `services`. Omit `desktopEntries` entirely.

### `appimage` + services → eval error

AppImages cannot host services (no persistent install location). The schema rejects this combo at eval time.
