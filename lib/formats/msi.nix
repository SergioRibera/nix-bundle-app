{
  stdenv,
  lib,
  utils,
  services,
  signing,
  drv,
  format,
  meta,
  target,
  msitools,
  coreutils,
  gnused,
  gawk,
  rsync,
  findutils,
  file,
  gnugrep,
  patchelf,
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
  winArch = if target.arch == "x86_64" then "x64" else target.arch;
  outFile = "${meta.name}-${meta.version}-${winArch}.msi";

  win = meta.windows;
  perUser = win.scope == "perUser";

  upgradeCode =
    if win.upgradeCode != null then
      win.upgradeCode
    else
      let
        h = builtins.hashString "md5" meta.bundleId;
      in
      lib.toUpper "${builtins.substring 0 8 h}-${builtins.substring 8 4 h}-${builtins.substring 12 4 h}-${builtins.substring 16 4 h}-${builtins.substring 20 12 h}";

  msiArchAttr = if target.arch == "x86_64" then ''Platform="x64"'' else "";
  programFilesId = if target.arch == "x86_64" then "ProgramFiles64Folder" else "ProgramFilesFolder";

  esc = utils.xmlEscape;
  hasIcon = meta.iconSet != null;

  svcXmlByBin = services.msiServiceXmlByBin meta.services;
  svcBinNames = builtins.attrNames svcXmlByBin;

  # Delayed start, failure actions and environment: `<ServiceInstall>` has
  # no field for them, so a batch file in the install folder sets them as
  # LocalSystem after InstallServices, before StartServices starts them.
  servicesConfigBat = services.renderMsiConfigureBat meta.services;
  hasServicesConfig = servicesConfigBat != null;
  servicesConfigActions = lib.optionalString hasServicesConfig ''
    <Property Id="NBSVCCMD" Value="cmd.exe"/>
    <CustomAction Id="ServicesConfigure" Property="NBSVCCMD" Execute="deferred" Impersonate="no" Return="check"
                  ExeCommand="/c &quot;&quot;[INSTALLFOLDER]configure-services.bat&quot;&quot;"/>
  '';
  servicesConfigSequence = lib.optionalString hasServicesConfig ''
    <Custom Action="ServicesConfigure" After="InstallServices">NOT REMOVE="ALL"</Custom>
  '';

  fileAssociations = import ../file-associations.nix { inherit lib; };
  urlSchemes = import ../url-schemes.nix { inherit lib; };
  assocComponent = fileAssociations.wixComponent meta;
  schemeComponent = urlSchemes.wixComponent meta;

  # Inbound allow rules for the declared ports, or one for the program on any
  # port, added after the files land and dropped before they go. netsh comes
  # from the system PATH (CustomAction type 50); rules need admin, so per-user
  # installs get none.
  local = meta.permissions.network.local;
  firewallRules = lib.optionals (local != null && !perUser) (
    if local.anyPort then
      [
        {
          id = "Any";
          match = "";
        }
      ]
    else
      lib.optional (local.udp != [ ]) (portRule "Udp" "UDP" local.udp)
      ++ lib.optional (local.tcp != [ ]) (portRule "Tcp" "TCP" local.tcp)
  );
  portRule = id: protocol: ports: {
    inherit id;
    match = " protocol=${protocol} localport=${lib.concatMapStringsSep "," toString ports}";
  };
  ruleName = esc meta.displayName;
  firewallActions = lib.optionalString (firewallRules != [ ]) ''
    <Property Id="NETSH" Value="netsh.exe"/>
    ${lib.concatMapStrings (r: ''
      <CustomAction Id="FirewallAdd${r.id}" Property="NETSH" Execute="deferred" Impersonate="no" Return="ignore"
                    ExeCommand="advfirewall firewall add rule name=&quot;${ruleName}&quot; dir=in action=allow${r.match} program=&quot;[INSTALLFOLDER]${esc meta.name}.exe&quot; enable=yes"/>
    '') firewallRules}
    <CustomAction Id="FirewallRemove" Property="NETSH" Execute="deferred" Impersonate="no" Return="ignore"
                  ExeCommand="advfirewall firewall delete rule name=&quot;${ruleName}&quot;"/>
  '';
  firewallSequence = lib.optionalString (firewallRules != [ ]) ''
    ${lib.concatMapStrings (r: ''
      <Custom Action="FirewallAdd${r.id}" After="InstallFiles">NOT Installed</Custom>
    '') firewallRules}
    <Custom Action="FirewallRemove" Before="RemoveFiles">REMOVE="ALL"</Custom>
  '';

  # Local groups and users: batch files shipped in the install folder, run
  # by cmd.exe as LocalSystem once the files are in place (before services
  # start) and before they go on removal. A major upgrade removes the old
  # product with UPGRADINGPRODUCTCODE set, which keeps the accounts.
  accounts = import ../accounts.nix { inherit lib; };
  accountsBats = {
    install = accounts.windowsInstallBat meta { win64 = target.arch == "x86_64"; };
    uninstall = accounts.windowsUninstallBat meta { win64 = target.arch == "x86_64"; };
  };
  hasAccounts = accounts.hasAccounts meta;
  accountsActions = lib.optionalString hasAccounts ''
    <Property Id="NBACMD" Value="cmd.exe"/>
    <CustomAction Id="AccountsCreate" Property="NBACMD" Execute="deferred" Impersonate="no" Return="ignore"
                  ExeCommand="/c &quot;&quot;[INSTALLFOLDER]install-accounts.bat&quot; &quot;[LogonUser]&quot;&quot;"/>
    <CustomAction Id="AccountsRemove" Property="NBACMD" Execute="deferred" Impersonate="no" Return="ignore"
                  ExeCommand="/c &quot;&quot;[INSTALLFOLDER]uninstall-accounts.bat&quot;&quot;"/>
  '';
  accountsSequence = lib.optionalString hasAccounts ''
    <Custom Action="AccountsCreate" After="InstallFiles">NOT REMOVE="ALL"</Custom>
    <Custom Action="AccountsRemove" Before="RemoveFiles">REMOVE="ALL" AND NOT UPGRADINGPRODUCTCODE</Custom>
  '';

  customActionsXml = lib.optionalString (firewallRules != [ ] || hasAccounts || hasServicesConfig) ''
    ${firewallActions}
    ${accountsActions}
    ${servicesConfigActions}
    <InstallExecuteSequence>
      ${firewallSequence}
      ${accountsSequence}
      ${servicesConfigSequence}
    </InstallExecuteSequence>
  '';

  arpProperties = lib.filterAttrs (_: v: v != null && v != "") {
    ARPURLINFOABOUT = meta.homepage;
    ARPHELPLINK = win.arp.helpUrl;
    ARPURLUPDATEINFO = win.arp.updateUrl;
    ARPCONTACT = win.arp.contact;
    ARPCOMMENTS = win.arp.comments;
  };

  # Shortcut components need a registry KeyPath; HKCU is what Windows
  # Installer expects for shortcuts.
  shortcutComponent = id: dir: ''
    <DirectoryRef Id="${dir}">
      <Component Id="${id}" Guid="*">
        <Shortcut Id="${id}Link"
                  Name="${esc meta.displayName}"
                  Description="${esc meta.summary}"
                  Target="[INSTALLFOLDER]${esc (utils.windowsMainExecutable meta)}.exe"
                  ${lib.optionalString hasIcon ''Icon="AppIcon.ico"''}
                  WorkingDirectory="INSTALLFOLDER"/>
        ${lib.optionalString (
          dir == "ApplicationProgramsFolder"
        ) ''<RemoveFolder Id="RemoveAppMenuFolder" On="uninstall"/>''}
        <RegistryValue Root="HKCU"
                       Key="Software\${esc meta.name}"
                       Name="${id}"
                       Type="integer"
                       Value="1"
                       KeyPath="yes"/>
      </Component>
    </DirectoryRef>
  '';
  shortcuts =
    lib.optional win.shortcuts.startMenu {
      id = "ApplicationShortcut";
      dir = "ApplicationProgramsFolder";
    }
    ++ lib.optional win.shortcuts.desktop {
      id = "DesktopShortcut";
      dir = "DesktopFolder";
    };

  wxs = ''
    <?xml version="1.0" encoding="UTF-8"?>
    <Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">
      <Product Id="*"
               Name="${esc meta.displayName}"
               Language="1033"
               Version="${esc meta.numericVersion}"
               Manufacturer="${esc meta.publisher}"
               UpgradeCode="${upgradeCode}">
        <Package InstallerVersion="200"
                 Compressed="yes"
                 InstallScope="${win.scope}"
                 ${msiArchAttr}
                 Description="${esc meta.summary}"
                 Manufacturer="${esc meta.publisher}"/>
        <MajorUpgrade DowngradeErrorMessage="A newer version of ${esc meta.displayName} is already installed."/>
        <MediaTemplate EmbedCab="yes"/>
        ${lib.optionalString hasIcon ''
          <Icon Id="AppIcon.ico" SourceFile="app-icon.ico"/>
          <Property Id="ARPPRODUCTICON" Value="AppIcon.ico"/>
        ''}
        ${lib.concatStrings (
          lib.mapAttrsToList (k: v: ''
            <Property Id="${k}" Value="${esc v}"/>
          '') arpProperties
        )}

        <Directory Id="TARGETDIR" Name="SourceDir">
          ${
            if perUser then
              ''
                <Directory Id="LocalAppDataFolder">
                  <Directory Id="UserProgramsFolder" Name="Programs">
                    <Directory Id="INSTALLFOLDER" Name="${esc meta.installDirName}"/>
                  </Directory>
                </Directory>
              ''
            else
              ''
                <Directory Id="${programFilesId}">
                  <Directory Id="INSTALLFOLDER" Name="${esc meta.installDirName}"/>
                </Directory>
              ''
          }
          <Directory Id="ProgramMenuFolder">
            <Directory Id="ApplicationProgramsFolder" Name="${esc meta.displayName}"/>
          </Directory>
          <Directory Id="DesktopFolder"/>
        </Directory>

        ${lib.concatMapStrings (s: shortcutComponent s.id s.dir) shortcuts}
        ${lib.optionalString win.addToPath ''
          <DirectoryRef Id="INSTALLFOLDER">
            <Component Id="PathEntry" Guid="*">
              <Environment Id="PathEntryValue"
                           Name="PATH"
                           Value="[INSTALLFOLDER]"
                           Action="set"
                           Part="last"
                           Permanent="no"
                           System="${if perUser then "no" else "yes"}"/>
              <RegistryValue Root="${if perUser then "HKCU" else "HKLM"}"
                             Key="Software\${esc meta.name}"
                             Name="PathEntry"
                             Type="integer"
                             Value="1"
                             KeyPath="yes"/>
            </Component>
          </DirectoryRef>
        ''}
        ${assocComponent}
        ${schemeComponent}
        ${customActionsXml}
        <Feature Id="MainFeature" Title="${esc meta.displayName}" Level="1">
          <ComponentGroupRef Id="MainComponents"/>
          ${lib.concatMapStrings (s: ''<ComponentRef Id="${s.id}"/>'') shortcuts}
          ${lib.optionalString win.addToPath ''<ComponentRef Id="PathEntry"/>''}
          ${lib.optionalString (assocComponent != "") ''<ComponentRef Id="FileAssociations"/>''}
          ${lib.optionalString (schemeComponent != "") ''<ComponentRef Id="UrlSchemes"/>''}
        </Feature>
      </Product>
    </Wix>
  '';

  writeServiceXmlFiles = lib.concatStrings (
    lib.imap1 (i: bn: ''
      cat > "$svcdir/${bn}.xml" <<'SVCXML_${toString i}_EOF'
      ${svcXmlByBin.${bn}}
      SVCXML_${toString i}_EOF
    '') svcBinNames
  );

  injectScript = ''
    awk -v inj_dir="$svcdir" -v binnames="${lib.concatStringsSep " " svcBinNames}" '
      BEGIN {
        n = split(binnames, arr, " ")
        for (i = 1; i <= n; i++) has[arr[i]] = 1
        armed = ""
      }
      /<File / {
        if (match($0, /Source="[^"]*"/)) {
          src = substr($0, RSTART + 8, RLENGTH - 9)
          np = split(src, parts, "/")
          bn = parts[np]
          if (has[bn]) armed = inj_dir "/" bn ".xml"
        }
        print
        next
      }
      /<\/Component>/ {
        if (armed != "") {
          while ((getline line < armed) > 0) print line
          close(armed)
          armed = ""
        }
        print
        next
      }
      { print }
    ' components.wxs > components.wxs.new
    mv components.wxs.new components.wxs
  '';
in
stdenv.mkDerivation {
  name = outFile;
  dontUnpack = true;
  nativeBuildInputs = [
    msitools
    coreutils
    gnused
    gawk
    rsync
    findutils
  ];

  buildCommand = ''
    mkdir -p payload
    ${deps.copyBinaries drv "payload"}
    ${deps.copyWindowsDlls drv "payload"}
    if [ -d "${drv}/share" ]; then
      ${rsync}/bin/rsync -a --copy-links "${drv}/share/" "payload/share/" || true
    fi
    ${lib.optionalString hasAccounts ''
      cat > payload/install-accounts.bat <<'INSTALL_ACCOUNTS_EOF'
      ${accountsBats.install}
      INSTALL_ACCOUNTS_EOF
      cat > payload/uninstall-accounts.bat <<'UNINSTALL_ACCOUNTS_EOF'
      ${accountsBats.uninstall}
      UNINSTALL_ACCOUNTS_EOF
    ''}
    ${lib.optionalString hasServicesConfig ''
      cat > payload/configure-services.bat <<'CONFIGURE_SERVICES_EOF'
      ${servicesConfigBat}
      CONFIGURE_SERVICES_EOF
    ''}
    chmod -R u+w payload

    ${lib.optionalString hasIcon ''cp "${meta.iconSet}/icon.ico" app-icon.ico''}
    cat > installer.wxs <<'WXS_EOF'
    ${wxs}
    WXS_EOF
    ${gnused}/bin/sed -i 's/^    //' installer.wxs

    find payload -type f \
      | wixl-heat \
          --prefix "payload/" \
          --var "var.SourceDir" \
          --component-group MainComponents \
          --directory-ref INSTALLFOLDER \
          ${lib.optionalString (target.arch == "x86_64") "--win64"} \
        > components.wxs

    ${lib.optionalString (svcBinNames != [ ]) ''
      svcdir=$PWD/svc-xml
      mkdir -p "$svcdir"
      ${writeServiceXmlFiles}
      ${injectScript}
    ''}

    wixl --arch ${if target.arch == "x86_64" then "x64" else "x86"} \
         -D SourceDir=payload \
         -D Win64=${if target.arch == "x86_64" then "yes" else "no"} \
         -o "${outFile}" \
         installer.wxs components.wxs

    mkdir -p $out
    cp "${outFile}" "$out/${outFile}"

    ${signing.emitSignScript {
      inherit meta format;
      artifactGlob = "*.msi";
    }}
  '';

  passthru = {
    info = meta;
    inherit
      target
      format
      outFile
      wxs
      accountsBats
      servicesConfigBat
      ;
  };
}
