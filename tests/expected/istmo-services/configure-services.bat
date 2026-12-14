@echo off
rem nix-bundle-app: configure Windows services
sc failure "dev.acequia.coordinator" reset= 60 actions= restart/5000/restart/5000/restart/5000
sc failureflag "dev.acequia.coordinator" 1
reg add "HKLM\SYSTEM\CurrentControlSet\Services\dev.acequia.coordinator" /v Environment /t REG_MULTI_SZ /d "XDG_CONFIG_HOME=/etc/acequia-coordinator\0XDG_STATE_HOME=/var/lib/acequia-coordinator" /f
sc failure "com.example.myapp.indexer" reset= 120 actions= restart/5000/restart/10000/restart/30000
