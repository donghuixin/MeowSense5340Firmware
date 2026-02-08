$ErrorActionPreference = 'Continue'
Set-Location E:\peripheral_nus
$snr = '802002436'

Write-Output "=== Step 1: Recover APP core ==="
nrfjprog --recover --family NRF53 --coprocessor CP_APPLICATION --snr $snr --clockspeed 1000 2>&1
$r1 = $LASTEXITCODE
Write-Output "APP recover exit: $r1"

Write-Output "=== Step 2: Recover NET core ==="
nrfjprog --recover --family NRF53 --coprocessor CP_NETWORK --snr $snr --clockspeed 1000 2>&1
$r2 = $LASTEXITCODE
Write-Output "NET recover exit: $r2"

Write-Output "=== Step 3: Verify SWD ==="
nrfjprog --memrd 0x00FF8000 --n 16 --family NRF53 --snr $snr --clockspeed 1000 2>&1
$r3 = $LASTEXITCODE
Write-Output "SWD verify exit: $r3"

# Write results
@"
RECOVER_APP=$r1
RECOVER_NET=$r2
SWD_VERIFY=$r3
TIMESTAMP=$(Get-Date)
"@ | Out-File E:\peripheral_nus\recover_status.txt -Encoding utf8
