# Runs on the Windows laptop, elevated. Streams its real desktop (and real GPU) to Moonlight on the iPhone.
#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'
$exe = "$env:ProgramFiles\Sunshine\sunshine.exe"

if (-not (Test-Path $exe)) {
    winget install --id LizardByte.Sunshine --exact --silent --accept-package-agreements --accept-source-agreements
    if (-not (Test-Path $exe)) { throw 'Sunshine did not install.' }
}

# Accept connections from Tailscale only
Get-NetFirewallApplicationFilter -Program $exe -ErrorAction SilentlyContinue | Get-NetFirewallRule |
    Where-Object Direction -eq 'Inbound' | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName 'Sunshine (Tailscale only)' -Direction Inbound -Action Allow -Program $exe -RemoteAddress 100.64.0.0/10 | Out-Null

powercfg /change standby-timeout-ac 0         # stay reachable while plugged in
Set-Service SunshineService -StartupType Automatic
Restart-Service SunshineService
"Ready. Set a login at https://localhost:47990, then add $(tailscale ip -4) in Moonlight."
