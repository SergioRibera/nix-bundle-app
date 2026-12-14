{ lib, utils }:

let
  serviceDefaults = {
    description = "";
    user = null;
    group = null;
    workingDirectory = null;
    environment = { };
    restart = "on-failure";
    restartSec = 5;
    startAtBoot = true;
    after = [ "network.target" ];
    requires = [ ];
    wants = [ ];
    type = "simple";
    stdout = null;
    stderr = null;

    systemd = {
      unitOverrides = { };
      serviceOverrides = { };
      installOverrides = { };
      serviceLines = { };
      wantedBy = [ "multi-user.target" ];
    };

    launchd = {
      label = null;
      keepAlive = true;
      runAtLoad = true;
      abandonProcessGroup = false;
      throttleInterval = null;
      exitTimeOut = null;
      standardOutPath = null;
      standardErrorPath = null;
      processType = null;
    };

    windows = {
      serviceName = null;
      displayName = null;
      account = "LocalSystem";
      start = "auto";
      depends = [ ];
      errorControl = "normal";
      failureActions = [ ];
      failureResetPeriod = 86400;
      failureActionsOnNonCrash = false;
    };
  };

  normalize = svc: lib.recursiveUpdate serviceDefaults svc;

  iniLine =
    k: v:
    if v == null then
      null
    else if v == "" then
      null
    else if builtins.isList v then
      if v == [ ] then null else "${k}=${lib.concatStringsSep " " (map toString v)}"
    else if builtins.isBool v then
      "${k}=${if v then "yes" else "no"}"
    else
      "${k}=${toString v}";

  iniSection =
    header: pairs:
    let
      lines = builtins.filter (l: l != null) (lib.mapAttrsToList iniLine pairs);
    in
    if lines == [ ] then null else lib.concatStringsSep "\n" ([ "[${header}]" ] ++ lines);

  renderSystemd =
    raw:
    let
      s = normalize raw;
      envLines = lib.mapAttrsToList (k: v: ''Environment="${k}=${toString v}"'') s.environment;
      envBlock = if envLines == [ ] then null else lib.concatStringsSep "\n" envLines;

      unitKv = lib.recursiveUpdate {
        Description = s.description;
        After = s.after;
        Requires = s.requires;
        Wants = s.wants;
      } s.systemd.unitOverrides;

      serviceKv = lib.recursiveUpdate {
        Type = s.type;
        ExecStart = s.exec;
        User = s.user;
        Group = s.group;
        WorkingDirectory = s.workingDirectory;
        Restart = s.restart;
        RestartSec = s.restartSec;
        StandardOutput = if s.stdout != null then "append:${s.stdout}" else null;
        StandardError = if s.stderr != null then "append:${s.stderr}" else null;
      } s.systemd.serviceOverrides;

      installKv = lib.recursiveUpdate {
        WantedBy = if s.startAtBoot then s.systemd.wantedBy else [ ];
      } s.systemd.installOverrides;

      # One line per entry, so directives systemd reads as a list (`DeviceAllow=`)
      # repeat and an empty string writes an empty value.
      repeatedLines = lib.concatLists (
        lib.mapAttrsToList (k: vs: map (v: "${k}=${v}") vs) s.systemd.serviceLines
      );

      unitBlock = iniSection "Unit" unitKv;
      serviceBlock = lib.concatStringsSep "\n" (
        builtins.filter (b: b != null) ([
          (iniSection "Service" serviceKv)
          envBlock
        ])
        ++ repeatedLines
      );
      installBlock = iniSection "Install" installKv;

      sections = builtins.filter (b: b != null) [
        unitBlock
        serviceBlock
        installBlock
      ];
      content = lib.concatStringsSep "\n\n" sections + "\n";
    in
    {
      filename = "${s.name}.service";
      content = content;
      name = s.name;
      enable = s.startAtBoot;
    };

  xmlEsc = utils.xmlEscape;

  renderLaunchd =
    raw:
    let
      s = normalize raw;
      label =
        if (s.launchd.label or null) != null && s.launchd.label != "" then s.launchd.label else s.name;
      argv = builtins.filter (x: x != "") (lib.splitString " " s.exec);
      argvLines = map (a: "    <string>${xmlEsc a}</string>") argv;

      optStr =
        k: v: if v == null then null else "  <key>${k}</key><string>${xmlEsc (toString v)}</string>";

      optBool = k: v: "  <key>${k}</key><${if v then "true" else "false"}/>";

      optInt = k: v: if v == null then null else "  <key>${k}</key><integer>${toString v}</integer>";

      # A bool, or a dict of conditions (`{ SuccessfulExit = false; }`).
      keepAliveLines =
        let
          v = s.launchd.keepAlive;
        in
        if builtins.isAttrs v then
          [
            "  <key>KeepAlive</key>"
            "  <dict>"
          ]
          ++ lib.mapAttrsToList (k: b: "    <key>${xmlEsc k}</key><${if b then "true" else "false"}/>") v
          ++ [ "  </dict>" ]
        else
          [ (optBool "KeepAlive" v) ];

      stdoutPath = if s.launchd.standardOutPath != null then s.launchd.standardOutPath else s.stdout;
      stderrPath = if s.launchd.standardErrorPath != null then s.launchd.standardErrorPath else s.stderr;

      envBlock =
        if s.environment == { } then
          [ ]
        else
          [
            "  <key>EnvironmentVariables</key>"
            "  <dict>"
          ]
          ++ lib.mapAttrsToList (
            k: v: "    <key>${xmlEsc k}</key><string>${xmlEsc (toString v)}</string>"
          ) s.environment
          ++ [ "  </dict>" ];

      mainLines = [
        ''<?xml version="1.0" encoding="UTF-8"?>''
        ''<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">''
        ''<plist version="1.0">''
        "<dict>"
        "  <key>Label</key><string>${xmlEsc label}</string>"
        "  <key>ProgramArguments</key>"
        "  <array>"
      ]
      ++ argvLines
      ++ [
        "  </array>"
      ]
      ++ keepAliveLines
      ++ [
        (optBool "RunAtLoad" s.launchd.runAtLoad)
      ]
      ++ (lib.optional s.launchd.abandonProcessGroup (optBool "AbandonProcessGroup" true))
      ++ [
        (optStr "UserName" s.user)
        (optStr "GroupName" s.group)
        (optStr "WorkingDirectory" s.workingDirectory)
        (optStr "StandardOutPath" stdoutPath)
        (optStr "StandardErrorPath" stderrPath)
        (optStr "ProcessType" s.launchd.processType)
        (optInt "ThrottleInterval" s.launchd.throttleInterval)
        (optInt "ExitTimeOut" s.launchd.exitTimeOut)
      ]
      ++ envBlock
      ++ [
        "</dict>"
        "</plist>"
      ];

      kept = builtins.filter (l: l != null) mainLines;
      content = lib.concatStringsSep "\n" kept + "\n";
    in
    {
      filename = "${label}.plist";
      content = content;
      label = label;
      name = s.name;
    };

  # Returns service identity values used by both the .bat shim and native
  # MSI <ServiceInstall>. Both paths must agree on these names or upgrades
  # mismatch.
  windowsServiceFields =
    raw:
    let
      s = normalize raw;
      svcName = if s.windows.serviceName != null then s.windows.serviceName else s.name;
      display =
        if s.windows.displayName != null then
          s.windows.displayName
        else if s.description != "" then
          s.description
        else
          svcName;
      execTokens = builtins.filter (x: x != "") (lib.splitString " " s.exec);
      execArgs = lib.concatStringsSep " " (builtins.tail execTokens);
    in
    {
      inherit svcName display;
      inherit (s)
        description
        startAtBoot
        environment
        user
        group
        windows
        ;
      args = execArgs;
      accountName = windowsAccountName svcName s.windows.account;
      # `sc failure ... actions=`, empty when the SCM does nothing on failure.
      failureActions = lib.concatMapStringsSep "/" (
        a: "${a.action}/${toString a.delayMs}"
      ) s.windows.failureActions;
    };

  # The account `obj=` / MSI `Account=` names: the built-in ones by their
  # full name, a virtual account after the service, anything else as given.
  windowsAccountName =
    svcName: a:
    if a == "LocalService" then
      "NT AUTHORITY\\LocalService"
    else if a == "NetworkService" then
      "NT AUTHORITY\\NetworkService"
    else if a == "Virtual" then
      "NT SERVICE\\${svcName}"
    else
      a;

  # `%` expands variables in a batch file.
  batEscape = lib.replaceStrings [ "%" ] [ "%%" ];

  # Commands that finish a service's registration after `sc create`: delayed
  # start (MSI only; `sc create` takes it directly), failure actions and the
  # environment, a REG_MULTI_SZ the Service Control Manager passes to the
  # process.
  windowsConfigLines =
    raw:
    {
      delayedStart ? false,
    }:
    let
      f = windowsServiceFields raw;
      env = lib.mapAttrsToList (k: v: batEscape "${k}=${toString v}") f.environment;
    in
    lib.optional (
      delayedStart && f.windows.start == "delayed-auto"
    ) ''sc config "${f.svcName}" start= delayed-auto''
    ++
      lib.optional (f.failureActions != "")
        ''sc failure "${f.svcName}" reset= ${toString f.windows.failureResetPeriod} actions= ${f.failureActions}''
    ++ lib.optional f.windows.failureActionsOnNonCrash ''sc failureflag "${f.svcName}" 1''
    ++
      lib.optional (env != [ ])
        ''reg add "HKLM\SYSTEM\CurrentControlSet\Services\${f.svcName}" /v Environment /t REG_MULTI_SZ /d "${lib.concatStringsSep "\\0" env}" /f'';

  renderWindowsInstall =
    raw:
    {
      exeRelative ? null,
      binDir ? null,
    }:
    let
      f = windowsServiceFields raw;
      depends =
        if f.windows.depends == [ ] then
          ""
        else
          "depend= " + lib.concatStringsSep "/" f.windows.depends + " ";
      # The program is quoted inside the command line, so the SCM never
      # splits an install path holding spaces.
      program =
        if binDir != null then
          "${binDir}${windowsBinName raw}"
        else if exeRelative != null then
          "%~dp0${exeRelative}"
        else
          null;
      # sc.exe needs the full command-line as a single quoted string after binPath=.
      binPathQuoted =
        if program != null then
          ''"\"${program}\"${lib.optionalString (f.args != "") " ${f.args}"}"''
        else
          ''"${(normalize raw).exec}"'';
      obj = if lib.hasInfix " " f.accountName then ''"${f.accountName}"'' else f.accountName;
      # The built-in accounts that have a password take an empty one.
      password = lib.optionalString (builtins.elem f.windows.account [
        "LocalService"
        "NetworkService"
      ]) ''password= "" '';
      configLines = lib.concatMapStrings (l: "\n" + l) (windowsConfigLines raw { });
      startCmd = if f.startAtBoot then ''sc start "${f.svcName}"'' else "";
    in
    ''
      sc create "${f.svcName}" binPath= ${binPathQuoted} start= ${f.windows.start} ^
        DisplayName= "${f.display}" obj= ${obj} ${password}^
        error= ${f.windows.errorControl} ${depends}
      ${
        lib.optionalString (f.description != "") ''sc description "${f.svcName}" "${f.description}"''
      }${configLines}
      ${startCmd}
    '';

  renderWindowsUninstall =
    raw:
    let
      f = windowsServiceFields raw;
    in
    ''
      sc stop "${f.svcName}" 1>nul 2>nul
      sc delete "${f.svcName}"
    '';

  renderAllSystemd = services: map renderSystemd services;
  renderAllLaunchd = services: map renderLaunchd services;

  # Filename of the service binary (first token of `exec`, basename only).
  serviceBinName =
    raw:
    let
      s = normalize raw;
      tok = builtins.head (builtins.filter (x: x != "") (lib.splitString " " s.exec));
      parts = lib.splitString "/" tok;
    in
    lib.last parts;

  renderMsiServiceInstall =
    raw:
    let
      f = windowsServiceFields raw;
      svcId = "svc_" + utils.sanitizeName f.svcName;
      ctlId = "svcctl_" + utils.sanitizeName f.svcName;
      argsAttr = lib.optionalString (f.args != "") " Arguments=\"${xmlEsc f.args}\"";
      descAttr = lib.optionalString (f.description != "") " Description=\"${xmlEsc f.description}\"";
      depXml = lib.concatMapStringsSep "\n  " (
        d: ''<ServiceDependency Id="${xmlEsc d}"/>''
      ) f.windows.depends;
      # Windows Installer has no delayed start; `windowsConfigLines` sets it.
      start = if f.windows.start == "delayed-auto" then "auto" else f.windows.start;
      installOpen = ''<ServiceInstall Id="${svcId}" Name="${xmlEsc f.svcName}" DisplayName="${xmlEsc f.display}" Type="ownProcess" Start="${start}" ErrorControl="${f.windows.errorControl}" Account="${xmlEsc f.accountName}" Vital="yes"${descAttr}${argsAttr}'';
      install =
        if f.windows.depends == [ ] then
          "${installOpen}/>"
        else
          "${installOpen}>\n  ${depXml}\n</ServiceInstall>";
      startInstall = lib.optionalString f.startAtBoot " Start=\"install\"";
      control = ''<ServiceControl Id="${ctlId}" Name="${xmlEsc f.svcName}"${startInstall} Stop="both" Remove="uninstall" Wait="yes"/>'';
    in
    install + "\n" + control;

  # The Windows binary basename for a service. Users typically write exec
  # in unix style (`/opt/app/bin/app --daemon`); on Windows the actual file
  # is `app.exe`. Append `.exe` when missing.
  windowsBinName =
    raw:
    let
      bn = serviceBinName raw;
    in
    if lib.hasSuffix ".exe" bn then bn else "${bn}.exe";

  # Maps service-binary basename (with .exe) → concatenated
  # ServiceInstall/Control XML, used to inject into wixl-heat output.
  msiServiceXmlByBin =
    services:
    lib.foldl' (
      acc: s:
      let
        bn = windowsBinName s;
        prior = acc.${bn} or "";
        merged =
          if prior == "" then renderMsiServiceInstall s else prior + "\n" + renderMsiServiceInstall s;
      in
      acc // { ${bn} = merged; }
    ) { } services;

  renderWindowsBundleBat =
    services:
    {
      exeRelative ? null,
      binDir ? null,
    }:
    if services == [ ] then
      null
    else
      ''
        @echo off
        rem nix-bundle-app: install Windows services
        ${lib.concatMapStringsSep "\n" (s: renderWindowsInstall s { inherit exeRelative binDir; }) services}
      '';

  # What `<ServiceInstall>` cannot express, run by the MSI after it installs
  # the services and before it starts them; null when nothing needs it.
  renderMsiConfigureBat =
    services:
    let
      lines = lib.concatMap (s: windowsConfigLines s { delayedStart = true; }) services;
    in
    if lines == [ ] then
      null
    else
      ''
        @echo off
        rem nix-bundle-app: configure Windows services
        ${lib.concatStringsSep "\n" lines}
      '';

  renderWindowsUninstallBat =
    services:
    if services == [ ] then
      null
    else
      ''
        @echo off
        rem nix-bundle-app: uninstall Windows services
        ${lib.concatMapStringsSep "\n" renderWindowsUninstall services}
      '';
in
{
  inherit
    normalize
    renderSystemd
    renderLaunchd
    renderWindowsInstall
    renderWindowsUninstall
    windowsServiceFields
    renderAllSystemd
    renderAllLaunchd
    renderWindowsBundleBat
    renderWindowsUninstallBat
    serviceBinName
    windowsBinName
    renderMsiServiceInstall
    renderMsiConfigureBat
    msiServiceXmlByBin
    windowsConfigLines
    ;
}
