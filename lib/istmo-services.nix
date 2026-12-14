# Reads the desktop services file istmo-build writes (`desktop-services.json`,
# format `istmo-desktop-services`, version 1) and returns `info.services`
# entries that install what each contract declares: the same systemd unit,
# launchd plist and Windows service istmo renders, field for field.
#
# The file is strict: every key must be known and present, every value of
# the expected type, and anything nix-bundle-app cannot render faithfully
# fails evaluation with the service, the field and the reason.
{ lib }:

let
  showList = xs: lib.concatMapStringsSep ", " (x: "`${x}`") xs;

  fail = where: msg: throw "nix-bundle-app: istmo desktop services: ${where}: ${msg}";

  # An object with exactly these keys.
  object =
    where: keys: v:
    let
      present = builtins.attrNames v;
      unknown = lib.subtractLists keys present;
      missing = lib.subtractLists present keys;
    in
    if !builtins.isAttrs v then
      fail where "expected an object, got ${builtins.typeOf v}"
    else if unknown != [ ] then
      fail where "unknown key(s) ${showList unknown}; this importer reads version 1 of the format and refuses fields it would drop, update nix-bundle-app"
    else if missing != [ ] then
      fail where "missing key(s) ${showList missing}"
    else
      v;

  str =
    where: v:
    if builtins.isString v then v else fail where "expected a string, got ${builtins.typeOf v}";
  bool =
    where: v: if builtins.isBool v then v else fail where "expected a bool, got ${builtins.typeOf v}";
  uint =
    where: v:
    if builtins.isInt v && v >= 0 then
      v
    else
      fail where "expected a non-negative integer, got ${builtins.toJSON v}";
  nullOr =
    check: where: v:
    if v == null then null else check where v;
  listOf =
    check: where: v:
    if builtins.isList v then
      lib.imap0 (i: x: check "${where}[${toString i}]" x) v
    else
      fail where "expected a list, got ${builtins.typeOf v}";
  enum =
    values: where: v:
    if builtins.isString v && builtins.elem v values then
      v
    else
      fail where "expected one of ${showList values}, got ${builtins.toJSON v}";
  matching =
    regex: what: where: v:
    if builtins.match regex (str where v) != null then v else fail where "${builtins.toJSON v} ${what}";

  # Characters each renderer would have to escape. `exec` is split on spaces
  # and written unquoted to systemd, launchd and sc.exe; `%` is a systemd
  # specifier and a batch variable, `$` a systemd variable, `"` and `\` end or
  # escape a quoted systemd / batch value.
  word = matching "[^[:space:]]+" "is empty or holds whitespace";
  execWord = matching "[^[:space:]\"'\\\\%$;]+" (
    "cannot be written to an `exec` string: it is empty or holds whitespace, a quote, "
    + "`\\`, `%`, `$` or `;`"
  );
  text = matching "[^\"%\n\r]*" "holds `\"`, `%` or a line break, which the systemd unit or the Windows batch file would misread";
  path = matching "[^%\n\r]*" "holds `%` or a line break, which systemd would misread";
  envName = matching "[A-Za-z_][A-Za-z0-9_]*" "is not a portable environment variable name";
  envValue = matching "[^\"\\\\%\n\r]*" "holds `\"`, `\\`, `%` or a line break, which the systemd unit or the Windows registry value would misread";
  label = matching "[A-Za-z0-9._@-]+" "is not a service name (ASCII letters, digits, `.`, `-`, `_`, `@`)";
  directive = matching "[A-Za-z]+" "is not a systemd directive name";
  capability = matching "CAP_[A-Z_]+" "is not a capability name";
  family = matching "AF_[A-Z0-9]+" "is not an address family";
  mode = matching "[0-7]{3,4}" "is not an octal mode";
  directory = matching "[^/%[:space:]][^%[:space:]]*" "is not a relative directory name";
  noNewline = matching "[^\n\r]*" "holds a line break";

  nameValue =
    valueCheck: where: v:
    let
      o = object where [ "name" "value" ] v;
    in
    {
      name = str "${where}.name" o.name;
      value = valueCheck "${where}.value" o.value;
    };

  hardeningSwitches = {
    no_new_privileges = "NoNewPrivileges";
    private_tmp = "PrivateTmp";
    private_devices = "PrivateDevices";
    protect_kernel_tunables = "ProtectKernelTunables";
    protect_kernel_modules = "ProtectKernelModules";
    protect_kernel_logs = "ProtectKernelLogs";
    protect_control_groups = "ProtectControlGroups";
    protect_clock = "ProtectClock";
    protect_hostname = "ProtectHostname";
    restrict_namespaces = "RestrictNamespaces";
    restrict_realtime = "RestrictRealtime";
    restrict_suid_sgid = "RestrictSUIDSGID";
    lock_personality = "LockPersonality";
    memory_deny_write_execute = "MemoryDenyWriteExecute";
  };

  directoryKinds = {
    state = "State";
    runtime = "Runtime";
    configuration = "Configuration";
    logs = "Logs";
    cache = "Cache";
  };

  parseHardening =
    where: v:
    let
      o = object where (
        builtins.attrNames hardeningSwitches
        ++ [
          "protect_system"
          "protect_home"
        ]
      ) v;
    in
    lib.mapAttrs (k: _: bool "${where}.${k}" o.${k}) hardeningSwitches
    // {
      protect_system = nullOr (enum [
        "yes"
        "full"
        "strict"
      ]) "${where}.protect_system" o.protect_system;
      protect_home = nullOr (enum [
        "yes"
        "read-only"
        "tmpfs"
      ]) "${where}.protect_home" o.protect_home;
    };

  parseDirectories =
    where: v:
    let
      o = object where (builtins.attrNames directoryKinds) v;
    in
    lib.mapAttrs (
      k: _:
      let
        w = "${where}.${k}";
        d = object w [ "names" "mode" ] o.${k};
      in
      {
        names = listOf directory "${w}.names" d.names;
        mode = nullOr mode "${w}.mode" d.mode;
      }
    ) directoryKinds;

  parseSystemd =
    where: v:
    let
      o = object where [
        "service_type"
        "dynamic_user"
        "watchdog_ms"
        "wants"
        "wanted_by"
        "ambient_capabilities"
        "capability_bounding_set"
        "hardening"
        "device_allow"
        "restrict_address_families"
        "system_call_filter"
        "directories"
        "read_write_paths"
        "extra"
      ] v;
      w = k: "${where}.${k}";
    in
    {
      service_type = enum [ "simple" "exec" "notify" ] (w "service_type") o.service_type;
      dynamic_user = bool (w "dynamic_user") o.dynamic_user;
      watchdog_ms = nullOr uint (w "watchdog_ms") o.watchdog_ms;
      wants = listOf word (w "wants") o.wants;
      wanted_by = listOf word (w "wanted_by") o.wanted_by;
      ambient_capabilities = listOf capability (w "ambient_capabilities") o.ambient_capabilities;
      capability_bounding_set =
        nullOr (listOf capability) (w "capability_bounding_set")
          o.capability_bounding_set;
      hardening = parseHardening (w "hardening") o.hardening;
      device_allow = listOf (
        where: d:
        let
          e = object where [ "device" "access" ] d;
        in
        {
          device = word "${where}.device" e.device;
          access = matching "[rwm]*" "is not a device access (`r`, `w`, `m`)" "${where}.access" e.access;
        }
      ) (w "device_allow") o.device_allow;
      restrict_address_families =
        listOf family (w "restrict_address_families")
          o.restrict_address_families;
      system_call_filter = listOf word (w "system_call_filter") o.system_call_filter;
      directories = parseDirectories (w "directories") o.directories;
      read_write_paths = listOf noNewline (w "read_write_paths") o.read_write_paths;
      extra = listOf (nameValue noNewline) (w "extra") o.extra;
    };

  parseLaunchd =
    where: v:
    let
      o = object where [ "stdout_path" "stderr_path" "process_type" ] v;
    in
    {
      stdout_path = nullOr noNewline "${where}.stdout_path" o.stdout_path;
      stderr_path = nullOr noNewline "${where}.stderr_path" o.stderr_path;
      process_type = nullOr (enum [
        "Background"
        "Standard"
        "Adaptive"
        "Interactive"
      ]) "${where}.process_type" o.process_type;
    };

  parseWindows =
    where: v:
    let
      o = object where [
        "account"
        "delayed_auto_start"
        "failure_actions"
        "failure_reset_period_ms"
        "failure_actions_on_non_crash"
      ] v;
      w = k: "${where}.${k}";
    in
    {
      account = nullOr (enum [
        "LocalSystem"
        "LocalService"
        "NetworkService"
        "Virtual"
      ]) (w "account") o.account;
      delayed_auto_start = bool (w "delayed_auto_start") o.delayed_auto_start;
      failure_actions = listOf (
        where: a:
        let
          e = object where [ "action" "delay_ms" ] a;
        in
        {
          action = enum [ "restart" "reboot" ] "${where}.action" e.action;
          delay_ms = uint "${where}.delay_ms" e.delay_ms;
        }
      ) (w "failure_actions") o.failure_actions;
      failure_reset_period_ms = nullOr uint (w "failure_reset_period_ms") o.failure_reset_period_ms;
      failure_actions_on_non_crash = bool (w "failure_actions_on_non_crash") o.failure_actions_on_non_crash;
    };

  serviceKeys = [
    "name"
    "label"
    "description"
    "exec_path"
    "args"
    "working_directory"
    "env"
    "restart"
    "restart_delay_ms"
    "start_type"
    "scope"
    "user"
    "group"
    "after"
    "windows_display_name"
    "windows_dependencies"
    "launchd_keep_alive"
    "stop_timeout_seconds"
    "systemd"
    "launchd"
    "windows"
  ];

  # Every field read and checked, so a bad value fails even where no
  # renderer would look at it.
  parseService =
    where: v:
    let
      o = object where serviceKeys v;
      w = k: "${where}: ${k}";
    in
    {
      name = label (w "name") o.name;
      label = label (w "label") o.label;
      description = text (w "description") o.description;
      exec_path =
        if builtins.isString o.exec_path && !lib.hasPrefix "/" o.exec_path then
          fail (w "exec_path") "${builtins.toJSON o.exec_path} is not an absolute path starting with `/`"
        else
          execWord (w "exec_path") o.exec_path;
      args = listOf execWord (w "args") o.args;
      working_directory = nullOr path (w "working_directory") o.working_directory;
      env = listOf (
        where: e: (nameValue envValue where e) // { name = envName "${where}.name" e.name; }
      ) (w "env") o.env;
      restart = enum [ "never" "on-failure" "always" ] (w "restart") o.restart;
      restart_delay_ms = nullOr uint (w "restart_delay_ms") o.restart_delay_ms;
      start_type = enum [ "auto" "manual" "disabled" ] (w "start_type") o.start_type;
      scope =
        if o.scope == "user" then
          fail (w "scope") (
            "per-user services are not supported: nix-bundle-app installs system services only "
            + "(systemd system units, /Library/LaunchDaemons, Windows services)"
          )
        else
          enum [ "system" ] (w "scope") o.scope;
      user = nullOr word (w "user") o.user;
      group = nullOr word (w "group") o.group;
      after = listOf word (w "after") o.after;
      windows_display_name = nullOr text (w "windows_display_name") o.windows_display_name;
      windows_dependencies =
        listOf (matching "[^[:space:]/]+" "is empty or holds whitespace or `/`") (w "windows_dependencies")
          o.windows_dependencies;
      launchd_keep_alive = nullOr bool (w "launchd_keep_alive") o.launchd_keep_alive;
      stop_timeout_seconds = uint (w "stop_timeout_seconds") o.stop_timeout_seconds;
      systemd = parseSystemd (w "systemd") o.systemd;
      launchd = parseLaunchd (w "launchd") o.launchd;
      windows = parseWindows (w "windows") o.windows;
    };

  # systemd's time span syntax, as istmo writes it.
  timespan = ms: if lib.mod ms 1000 == 0 then "${toString (ms / 1000)}s" else "${toString ms}ms";

  # One double-quoted word of a list-valued directive.
  quote = v: ''"${lib.replaceStrings [ "\\" "\"" "%" ] [ "\\\\" "\\\"" "%%" ] v}"'';

  yesOrNull = b: if b then true else null;

  toService =
    where: c:
    let
      sd = c.systemd;
      restarts = c.restart != "never";
      delay = if restarts then c.restart_delay_ms else null;
      envNames = map (e: e.name) c.env;
      dupEnv = lib.unique (builtins.filter (n: lib.count (m: m == n) envNames > 1) envNames);

      serviceOverrides = lib.filterAttrs (_: v: v != null && v != [ ]) (
        {
          # Unset, systemd's default; nix-bundle-app's own default (5) is dropped.
          RestartSec = if delay != null then timespan delay else null;
          NotifyAccess = if sd.service_type == "notify" then "main" else null;
          DynamicUser = yesOrNull sd.dynamic_user;
          TimeoutStopSec = c.stop_timeout_seconds;
          WatchdogSec = if sd.watchdog_ms != null then timespan sd.watchdog_ms else null;
          AmbientCapabilities = sd.ambient_capabilities;
          CapabilityBoundingSet =
            if sd.capability_bounding_set != null && sd.capability_bounding_set != [ ] then
              sd.capability_bounding_set
            else
              null;
          ProtectSystem = sd.hardening.protect_system;
          ProtectHome = sd.hardening.protect_home;
          RestrictAddressFamilies = sd.restrict_address_families;
          SystemCallFilter = sd.system_call_filter;
          ReadWritePaths = map quote sd.read_write_paths;
        }
        // lib.mapAttrs' (k: d: lib.nameValuePair d (yesOrNull sd.hardening.${k})) hardeningSwitches
        // lib.concatMapAttrs (
          k: kind:
          let
            d = sd.directories.${k};
          in
          lib.optionalAttrs (d.names != [ ]) {
            "${kind}Directory" = d.names;
            "${kind}DirectoryMode" = d.mode;
          }
        ) directoryKinds
      );

      typedLines = lib.filterAttrs (_: v: v != [ ]) {
        DeviceAllow = map (d: "${d.device} ${d.access}") sd.device_allow;
        # Present and empty: every capability dropped.
        CapabilityBoundingSet = lib.optional (sd.capability_bounding_set == [ ]) "";
      };

      # The [Service] directives the import writes, which `extra` may not repeat.
      written = [
        "Type"
        "ExecStart"
        "Restart"
      ]
      ++ lib.optional (c.working_directory != null) "WorkingDirectory"
      ++ lib.optional (c.user != null) "User"
      ++ lib.optional (c.group != null) "Group"
      ++ lib.optional (c.env != [ ]) "Environment"
      ++ builtins.attrNames serviceOverrides
      ++ builtins.attrNames typedLines;
      extraNames = lib.unique (map (e: directive "${where}: systemd.extra[].name" e.name) sd.extra);
      clashes = lib.intersectLists extraNames written;

      extraLines = lib.genAttrs extraNames (
        n: map (e: e.value) (builtins.filter (e: e.name == n) sd.extra)
      );

      failureActions =
        if c.windows.failure_actions != [ ] then
          map (a: {
            inherit (a) action;
            delayMs = a.delay_ms;
          }) c.windows.failure_actions
        else if !restarts then
          [ ]
        else if c.restart_delay_ms != null then
          builtins.genList (_: {
            action = "restart";
            delayMs = c.restart_delay_ms;
          }) 3
        else
          map
            (ms: {
              action = "restart";
              delayMs = ms;
            })
            [
              5000
              10000
              30000
            ];
    in
    if dupEnv != [ ] then
      fail "${where}: env" "variable(s) ${showList dupEnv} set twice"
    else if clashes != [ ] then
      fail "${where}: systemd.extra" "directive(s) ${showList clashes} are already written from typed fields"
    else
      {
        name = c.label;
        exec = lib.concatStringsSep " " ([ c.exec_path ] ++ c.args);
        inherit (c) description user group;
        workingDirectory = c.working_directory;
        environment = lib.listToAttrs (map (e: lib.nameValuePair e.name e.value) c.env);
        restart =
          {
            never = "no";
            on-failure = "on-failure";
            always = "always";
          }
          .${c.restart};
        startAtBoot = c.start_type == "auto";
        inherit (c) after;
        requires = [ ];
        inherit (sd) wants;
        type = sd.service_type;
        # Log redirection is launchd's only; systemd keeps the journal.
        stdout = null;
        stderr = null;
        systemd = {
          wantedBy = if sd.wanted_by == [ ] then [ "multi-user.target" ] else sd.wanted_by;
          # `RestartSec` comes back as null when unset, to drop the default.
          serviceOverrides = serviceOverrides // lib.optionalAttrs (delay == null) { RestartSec = null; };
          serviceLines = typedLines // extraLines;
        };
        launchd = {
          inherit (c) label;
          keepAlive =
            if c.restart == "on-failure" then
              { SuccessfulExit = false; }
            else if c.launchd_keep_alive != null then
              c.launchd_keep_alive
            else
              c.restart == "always";
          runAtLoad = c.start_type == "auto";
          # Whole seconds, at least one: launchd's minimum spacing.
          throttleInterval = if delay != null then lib.max 1 (delay / 1000) else null;
          exitTimeOut = c.stop_timeout_seconds;
          standardOutPath = c.launchd.stdout_path;
          standardErrorPath = c.launchd.stderr_path;
          processType = c.launchd.process_type;
        };
        windows = {
          serviceName = c.label;
          displayName = if c.windows_display_name != null then c.windows_display_name else c.description;
          account =
            if c.windows.account != null then
              c.windows.account
            else if c.user != null then
              c.user
            else
              "LocalSystem";
          start =
            {
              auto = if c.windows.delayed_auto_start then "delayed-auto" else "auto";
              manual = "demand";
              disabled = "disabled";
            }
            .${c.start_type};
          depends = c.windows_dependencies;
          inherit failureActions;
          failureResetPeriod =
            if c.windows.failure_reset_period_ms != null then
              c.windows.failure_reset_period_ms / 1000
            else
              2 * c.stop_timeout_seconds;
          failureActionsOnNonCrash = c.windows.failure_actions_on_non_crash;
        };
      };

  readFile =
    src:
    if builtins.isAttrs src && !(src ? outPath) then src else builtins.fromJSON (builtins.readFile src);

  # `src`: the path of `desktop-services.json`, or its contents already
  # parsed (`builtins.fromJSON`). Returns a list of `info.services` entries.
  importServices =
    src:
    let
      file = object "file" [ "format" "version" "services" ] (readFile src);
      checked =
        if file.format != "istmo-desktop-services" then
          fail "format" "expected \"istmo-desktop-services\", got ${builtins.toJSON file.format}"
        else if file.version != 1 then
          fail "version" "${builtins.toJSON file.version} is not supported; this nix-bundle-app reads version 1"
        else
          listOf (_: v: v) "services" file.services;
      parsed = lib.imap0 (
        i: v:
        let
          where = "service ${
            if builtins.isAttrs v && builtins.isString (v.label or null) then
              builtins.toJSON v.label
            else
              "#${toString i}"
          }";
          c = parseService where v;
        in
        {
          inherit where;
          contract = builtins.deepSeq c c;
        }
      ) checked;
      labels = map (p: p.contract.label) parsed;
      dupLabels = lib.unique (builtins.filter (l: lib.count (m: m == l) labels > 1) labels);
      services = map (p: toService p.where p.contract) parsed;
    in
    if dupLabels != [ ] then
      fail "services" "label(s) ${showList dupLabels} declared twice"
    else
      builtins.deepSeq services services;
in
{
  inherit importServices;
}
