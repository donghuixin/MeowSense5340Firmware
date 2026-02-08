$ErrorActionPreference = 'Continue'
$snr = '802002436'
$log = 'E:\peripheral_nus\recovery_log.txt'

# Clear log
"=== Recovery started $(Get-Date) ===" | Out-File $log

# Try APP core recovery up to 5 times
$ok = $false
for ($i = 1; $i -le 5; $i++) {
    "--- APP attempt $i ---" | Out-File $log -Append
    $out = nrfjprog --recover --family NRF53 --coprocessor CP_APPLICATION --snr $snr --clockspeed 1000 2>&1
    $out | Out-File $log -Append
    "EXIT: $LASTEXITCODE" | Out-File $log -Append
    if ($LASTEXITCODE -eq 0) { $ok = $true; break }
    Start-Sleep 3
}

if (-not $ok) {
    "APP RECOVERY FAILED after 5 attempts" | Out-File $log -Append
    # Try nrfutil as fallback
    "--- Trying nrfutil device recover ---" | Out-File $log -Append
    $out = nrfutil device recover --serial-number $snr 2>&1
    $out | Out-File $log -Append
    "nrfutil EXIT: $LASTEXITCODE" | Out-File $log -Append
}

# Try NET core
"--- NET core recovery ---" | Out-File $log -Append
for ($i = 1; $i -le 3; $i++) {
    $out = nrfjprog --recover --family NRF53 --coprocessor CP_NETWORK --snr $snr --clockspeed 1000 2>&1
    $out | Out-File $log -Append
    "NET EXIT: $LASTEXITCODE" | Out-File $log -Append
    if ($LASTEXITCODE -eq 0) { break }
    Start-Sleep 3
}

# Verify
"--- SWD verify ---" | Out-File $log -Append
$out = nrfjprog --memrd 0x00FF8000 --n 16 --family NRF53 --snr $snr --clockspeed 1000 2>&1
$out | Out-File $log -Append
"VERIFY EXIT: $LASTEXITCODE" | Out-File $log -Append

# Flash
"--- Flashing ---" | Out-File $log -Append
$net = 'E:\peripheral_nus\build\merged_CPUNET.hex'
$app = 'E:\peripheral_nus\build\merged.hex'

if (Test-Path $net) {
    $out = nrfjprog --program $net --chiperase --verify --family NRF53 --coprocessor CP_NETWORK --snr $snr --clockspeed 1000 2>&1
    $out | Out-File $log -Append
    "FLASH_NET EXIT: $LASTEXITCODE" | Out-File $log -Append
}
if (Test-Path $app) {
    $out = nrfjprog --program $app --chiperase --verify --family NRF53 --coprocessor CP_APPLICATION --snr $snr --clockspeed 1000 2>&1
    $out | Out-File $log -Append
    "FLASH_APP EXIT: $LASTEXITCODE" | Out-File $log -Append
}

# APPROTECT unlock
"--- APPROTECT unlock ---" | Out-File $log -Append
nrfjprog --memwr 0x00FF8000 --val 0x50FA50FA --family NRF53 --snr $snr --clockspeed 1000 2>&1 | Out-File $log -Append
nrfjprog --memwr 0x00FF800C --val 0x50FA50FA --family NRF53 --snr $snr --clockspeed 1000 2>&1 | Out-File $log -Append

# Reset
nrfjprog --reset --family NRF53 --snr $snr --clockspeed 1000 2>&1 | Out-File $log -Append

"=== DONE $(Get-Date) ===" | Out-File $log -Append
