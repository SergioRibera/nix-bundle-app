# `info` field reference (condensed)

Canonical schema lives in `lib/schema.nix`; this is a hand-curated quick-lookup. For exhaustive option docs see `docs/options.md`.

## Identity (defaults derived from `drv`)

| Field | Type | Default | Purpose |
|-------|------|---------|---------|
| `name` | str | `drv.pname` | Package name. |
| `version` | str | `drv.version` | Package version. |
| `summary` | str | `drv.meta.description or "<name>"` | One-line summary (deb `Description:` first line, rpm `Summary:`). |
| `description` | str | `summary` | Short description. |
| `longDescription` | str | `description` | Multi-paragraph description. |
| `license` | str | `"Unspecified"` | SPDX-style. Used by deb/rpm/archlinux/brew/Formula. |
| `maintainer` | str | `"Unknown <unknown@example.com>"` | Deb/rpm `Maintainer:`. **Set this for real packages.** |
| `homepage` | str | `drv.meta.homepage or ""` | Used in all manifests. |
| `bundleId` | str | `"com.example.<name>"` | Reverse-DNS. Drives macOS bundle id, MSI UpgradeCode derivation, AppStream id. |

## Layout

| Field | Type | Default | Purpose |
|-------|------|---------|---------|
| `binDir` | str | `"bin"` | Where bin/ sits inside the staged tree. |
| `libDir` | str | `"lib"` | Where libs sit. `$ORIGIN/../lib` rpath assumes this. |

## Dependencies

| Field | Type | Default | Purpose |
|-------|------|---------|---------|
| `autoDepends` | bool | `true` | Scan `patchelf --print-needed` → `lib/lib-map.nix` → merge into `depends.<distro>`. Auto-detected entries never replace user ones. |
| `depends.deb` | [str] | `[]` | Extra deb `Depends:`. |
| `depends.debRecommends` | [str] | `[]` | deb `Recommends:`. |
| `depends.rpm` | [str] | `[]` | Extra rpm `Requires:`. |
| `depends.rpmRecommends` | [str] | `[]` | rpm `Recommends:`. |
| `depends.rpmGroup` | str | `"Applications"` | rpm `Group:`. |
| `depends.archlinux` | [str] | `[]` | PKGBUILD `depends=()`. |
| `depends.archlinuxOptional` | [str] | `[]` | PKGBUILD `optdepends=()`. |
| `depends.brew` | [str] | `[]` | `Formula.rb` `depends_on`. |
| `depends.nsis` | [str] | `[]` | NSIS install-time prerequisites. |

Tip: turn `autoDepends` off and switch to explicit lists when shipping a hermetic bundle with every lib copied — you don't *want* `libc6` listed as a runtime dep because you ship your own.

## Extra system files (linux installer formats)

`extraFiles = { "<dest>" = <src>; ... }` — drop files into the staged tree at fixed install paths. Honoured by `deb`, `rpm`, `archlinux`. Ignored by `appimage`, `flatpak`, `snap` (no system install location), and by darwin/windows formats.

| Key | Type | Meaning |
|-----|------|---------|
| destination path | `str` (absolute) | Where the file lands inside the installed package (e.g. `/lib/udev/rules.d/61-foo.rules`, `/etc/modprobe.d/foo.conf`). |
| source | `path` or `str` | Nix path/store path copied as-is, or an inline string materialised via `pkgs.writeText`. |

When any destination is under `/lib/udev/rules.d/`, `/usr/lib/udev/rules.d/`, or `/etc/udev/rules.d/`, the generated maintainer scripts also run `udevadm control --reload-rules && udevadm trigger` on install/remove.

The maintainer scripts (deb postinst, rpm %post, archlinux `.INSTALL`) are emitted whenever the bundle has either `services` or `extraFiles` with udev rules — pure-data extras still get staged without scripts.

```nix
info.extraFiles = {
  "/lib/udev/rules.d/61-foo.rules" = ./contrib/foo.rules;
  "/etc/modprobe.d/foo.conf"       = "options foo_mod debug=1\n";
  "/etc/modules-load.d/foo.conf"   = ./contrib/modules-load.conf;
};
```

## Desktop entries

Each entry: `{ name; exec; type ? "Application"; genericName ? null; comment ? null; tryExec ? null; icon ? null; iconPath ? null; categories ? []; mimeTypes ? []; keywords ? []; terminal ? false; startupNotify ? null; startupWMClass ? null; noDisplay ? false; hidden ? false; dbusActivatable ? false; prefersNonDefaultGPU ? false; singleMainWindow ? false; fileName ? "<name>.desktop"; actions ? { <id> = { name; exec; icon ? null; }; }; extra ? {}; }`.

`exec` supports XDG placeholders `%F %U %f %u`. `iconPath` (path) ships the file at `/usr/share/icons/hicolor/512x512/apps/<icon>.png`; `icon` (string) is just the icon-theme name.

## Services

Cross-OS service struct. Each entry: `{ name; exec; description ? ""; user ? null; group ? null; workingDirectory ? null; environment ? {}; restart ? "on-failure"; restartSec ? 5; startAtBoot ? true; after ? [ "network.target" ]; requires ? []; wants ? []; type ? "simple"; stdout ? null; stderr ? null; systemd ? {…}; launchd ? {…}; windows ? {…}; }`.

Per-OS overrides only fill gaps the generic struct can't express:
- `systemd.unitOverrides`, `systemd.serviceOverrides` (`null` drops a generated field), `systemd.installOverrides`, `systemd.serviceLines` (one line per entry: `DeviceAllow`, empty `CapabilityBoundingSet=`), `systemd.wantedBy`.
- `launchd.label`, `launchd.processType`, `launchd.keepAlive` (bool or `{ SuccessfulExit = false; }`), `launchd.runAtLoad`, `launchd.throttleInterval`, `launchd.exitTimeOut`, `launchd.standardOutPath` / `standardErrorPath` (launchd-only logs), `launchd.abandonProcessGroup`.
- `windows.serviceName`, `windows.displayName`, `windows.account` (`LocalSystem` / `LocalService` / `NetworkService` / `Virtual` / any account name), `windows.start` (`auto` / `delayed-auto` / `demand` / `disabled`), `windows.errorControl`, `windows.depends`, `windows.failureActions` (`[ { action = "restart" | "reboot"; delayMs; } ]`), `windows.failureResetPeriod`, `windows.failureActionsOnNonCrash`. `environment` reaches Windows services too (registry `Environment`).

`type` is `simple` / `exec` / `forking` / `oneshot` / `notify` / `dbus`.

`istmoServices = ./desktop-services.json;` (path or parsed attrs) appends the services an istmo app declared (istmo-build's `desktop-services.json`, format `istmo-desktop-services` v1) to `services`, mapped field for field onto istmo's own renders. Unknown keys, other versions, `scope = "user"` and values the renderers cannot write faithfully fail evaluation. Same import as a function: `lib.importIstmoServices` (flake) / `pkgs.lib.nixBundleApp.importIstmoServices`. Field table: `services-desktop.md`.

## Format-specific

| Field | Format(s) | Purpose |
|-------|-----------|---------|
| `appImageRuntime` | appimage | Path/url of the type2-runtime ELF. Override for stable releases. |
| `appImageTerminal` | appimage | Mark the AppImage as a terminal app. |
| `flatpak.runtime` | flatpak | e.g. `org.freedesktop.Platform`. |
| `flatpak.runtimeVersion` | flatpak | e.g. `"23.08"`. |
| `flatpak.sdk` | flatpak | e.g. `org.freedesktop.Sdk`. |
| `flatpak.command` | flatpak | Entry-point inside the sandbox. |
| `flatpak.finishArgs` | flatpak | `--share=...`, `--socket=...`, `--filesystem=...`. |
| `flatpak.extraModules` | flatpak | Extra module blocks appended to the manifest. |
| `snap.base` | snap | `"core22"` (Ubuntu 22.04), `"core24"`, … |
| `snap.confinement` | snap | `"strict"` / `"classic"` / `"devmode"`. |
| `snap.grade` | snap | `"stable"` / `"devel"`. |
| `snap.plugs` | snap | List of interfaces (`network`, `home`, …). |
| `snap.summary` | snap | One-line summary (snap-store visible). |
| `archlinux.output` | archlinux | `"pkg"` / `"aur"` / `"both"` (default). |
| `productbuild.welcome` / `.license` / `.readme` / `.conclusion` | productbuild | Paths to rich-text screens. |
| `productbuild.background` | productbuild | Path to the background image. |
| `productbuild.title`, `.organization` | productbuild | Strings. |
| `productbuild.allowCustomize` | productbuild | bool. |
| `macos.icns` | app/dmg/pkg/productbuild | `.icns` (path) replacing the one rendered from `icon`. Was `macOsIcon`. |
| `macos.minimumSystemVersion` | darwin formats | `LSMinimumSystemVersion`, e.g. `"11.0"`. Was `minimumSystemVersion`. |
| `macos.bundleSignature` | darwin formats | 4-char creator code, default `"????"`. Was `bundleSignature`. |
| `macos.category`, `.copyright`, `.buildVersion` | darwin formats | `LSApplicationCategoryType`, `NSHumanReadableCopyright`, `CFBundleVersion`. |
| `macos.infoPlist` | darwin formats | Extra `Info.plist` keys (attrset), applied last. |
| `macos.entitlements` | darwin signing | Entitlements attrset embedded in `sign.sh`; exclusive with `signing.darwin.entitlements`. |
| `permissions.network.local.reason` | darwin formats | `NSLocalNetworkUsageDescription`; without it macOS blocks LAN traffic silently. |
| `permissions.network.local.anyPort` | msi/nsis/snap | `true` when the app listens on ports picked at run time: one inbound firewall rule for the program on every port (replaces the per-port rules) in a `perMachine` Windows install; snap `network-bind`. |
| `permissions.network.local.udp`, `.tcp` | msi/nsis/snap | Ports (list of int): inbound firewall rule in a `perMachine` Windows install; snap `network-bind`. Any `network.local` also adds flatpak `--share=network` and snap `network`. |
| `appstream.{enable,releaseDate,screenshots,metadataLicense}` | linux formats | AppStream metainfo at `/usr/share/metainfo/<bundleId>.metainfo.xml`; on by default with `desktopEntries`. Without `releaseDate` no `<release>` is listed. |
| `windows.upgradeCode` | msi | Pin a stable UUID for released MSIs. Leaving it derived from `bundleId` is fine for first release but locks you in. Was `msiUpgradeCode`. |
| `windows.installDirName` | msi/nsis | Install folder name, default `name`. Was `installDirName`. |
| `windows.scope` | msi/nsis | `"perMachine"` (default: Program Files, admin, HKLM) or `"perUser"` (`%LOCALAPPDATA%\Programs`, no admin, HKCU; no firewall rules, no services). |
| `windows.publisher` | msi/nsis | Manufacturer / Publisher, default `maintainer` without the email. |
| `windows.shortcuts.startMenu`, `.desktop` | msi/nsis | bools, default `true` / `false`. |
| `windows.arp.{helpUrl,updateUrl,contact,comments}` | msi/nsis | Extra "Apps & features" fields. |

## Misc

| Field | Type | Default | Purpose |
|-------|------|---------|---------|
| `downloadUrl` | str | `""` | Used by archlinux AUR `source=()` + `sha256sums=()`. |
| `keepInterpreter` | bool | `false` | If `true`, skip `patchelf --set-interpreter` on linux. Use when the binary expects a host glibc. |
| `signing.{darwin,windows,linux}` | submodule | disabled | See `signing.md`. |

## System groups and users

`groups.<name>` and `users.<name>` (attribute name = account name, `[a-z_][a-z0-9_-]*`, ≤ 31 chars, ≤ 20 for Windows users). Created by deb/rpm/archlinux, pkg/productbuild, msi/nsis (per machine); see `services-desktop.md` for per-format behavior.

| Field | Type | Default | Purpose |
|-------|------|---------|---------|
| `groups.<n>.gid` / `users.<n>.uid` | int/null | `null` | Fixed id (linux, macOS); `null` picks a free one. |
| `groups.<n>.system` / `users.<n>.system` | bool | `true` | System range, no login, hidden. `false`: regular account (`groupadd`/`useradd` without `-r` on linux). |
| `groups.<n>.description` / `users.<n>.description` | str | `""` | Comment / GECOS. Letters, digits, spaces and `. _ , ( ) / + @ -` only. |
| `groups.<n>.addInstallingUser` | bool | `false` | Fresh installs add the installing person (`SUDO_USER` / `PKEXEC_UID`, macOS console user, Windows launching user). |
| `users.<n>.group` | str/null | `null` | Primary group; `null` creates one named after the user. |
| `users.<n>.extraGroups` | [str] | `[]` | Supplementary groups. |
| `users.<n>.home` | str/null | `null` | `/` (linux) or `/var/empty` (macOS) for system users. |
| `users.<n>.createHome` | bool | `false` | Create `home` (0750). A system user needs an explicit `home`. |
| `users.<n>.shell` | str/null | `null` | `nologin` (linux) / `/usr/bin/false` (macOS). |

## Common gotchas

- Don't set `name` or `version` manually unless they differ from the drv — easy to drift.
- `desktopEntries.*.icon` (string) without `iconPath` (file) means you rely on the system having the icon already.
- `services.*.type = "notify"` on systemd needs the binary to call `sd_notify`.
- `services.*.user` is not created by itself: declare it in `users` (and `groups`) so the installer creates it before the service starts.
- Windows shares one namespace for users and groups: a `users.foo` and a `groups.foo` cannot both exist there (eval error on msi/nsis).
- `windows.upgradeCode` must be a UUID — schema enforces format.
