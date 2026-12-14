@echo off
rem nix-bundle-app: uninstall Windows services
sc stop "hello-agent" 1>nul 2>nul
sc delete "hello-agent"

sc stop "dev.acequia.coordinator" 1>nul 2>nul
sc delete "dev.acequia.coordinator"

sc stop "com.example.myapp.indexer" 1>nul 2>nul
sc delete "com.example.myapp.indexer"

