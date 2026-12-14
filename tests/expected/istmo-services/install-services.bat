@echo off
rem nix-bundle-app: install Windows services
sc create "hello-agent" binPath= "\"%~dp0hello.exe\" --daemon" start= auto ^
  DisplayName= "demo" obj= LocalSystem ^
  error= normal 
sc description "hello-agent" "demo"
sc start "hello-agent"

sc create "dev.acequia.coordinator" binPath= "\"%~dp0acequia-coordinator.exe\" --config /etc/acequia-coordinator/coordinator.toml" start= auto ^
  DisplayName= "acequia coordinator" obj= LocalSystem ^
  error= normal depend= Tcpip 
sc description "dev.acequia.coordinator" "acequia coordinator"
sc failure "dev.acequia.coordinator" reset= 60 actions= restart/5000/restart/5000/restart/5000
sc failureflag "dev.acequia.coordinator" 1
reg add "HKLM\SYSTEM\CurrentControlSet\Services\dev.acequia.coordinator" /v Environment /t REG_MULTI_SZ /d "XDG_CONFIG_HOME=/etc/acequia-coordinator\0XDG_STATE_HOME=/var/lib/acequia-coordinator" /f
sc start "dev.acequia.coordinator"

sc create "com.example.myapp.indexer" binPath= "\"%~dp0myapp-indexer.exe\"" start= auto ^
  DisplayName= "MyApp Indexer" obj= myapp ^
  error= normal depend= Tcpip/Dnscache 
sc description "com.example.myapp.indexer" "MyApp system-wide indexer"
sc failure "com.example.myapp.indexer" reset= 120 actions= restart/5000/restart/10000/restart/30000
sc start "com.example.myapp.indexer"

