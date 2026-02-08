<#
.SYNOPSIS
    Robust recovery script - retries multiple times and uses J-Link Commander fallback

.DESCRIPTION
    nrfjprog --recover fails when SWD connection is marginal.
    This script:
      1. Retries nrfjprog --recover up to 5 times with delays
      2. If that fails, uses J-Link Commander which auto-retries SWD connection
      3. After recovery, writes APPROTECT unlock
      4. Then flashes the new firmware

.EXAMPLE
    Open a NEW PowerShell window (not VS Code), then:
      cd E:\peripheral_nus
      powershell -ExecutionPolicy Bypass -File .\tools\recover_and_flash.ps1
#>

$ErrorActionPreference = 'Continue'
$snr = '802002436'
$jlink = 'C:\Program Files\SEGGER\JLink_V894\JLink.exe'

Write-Host ''
Write-Host '============================================' -ForegroundColor Cyan
Write-Host '  Robust Recovery + Flash Script' -ForegroundColor Cyan
Write-Host '============================================' -ForegroundColor Cyan
Write-Host ''
Write-Host 'STEP 0: Power cycle the board NOW!' -ForegroundColor Yellow
Write-Host '  - Unplug battery/USB' -ForegroundColor Yellow
Write-Host '  - Wait 5 seconds' -ForegroundColor Yellow
Write-Host '  - Reconnect power' -ForegroundColor Yellow
Write-Host ''
Read-Host 'Press ENTER after power is reconnected'

# ============================================================
# STEP 1: Try nrfjprog --recover with retries
# ============================================================
$recovered = $false

for ($attempt = 1; $attempt -le 5; $attempt++) {
    Write-Host "--- Attempt $attempt/5: Recovering APP core ---" -ForegroundColor Yellow
    nrfjprog --recover --family NRF53 --coprocessor CP_APPLICATION --snr $snr --clockspeed 1000 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Host "  APP core recovered!" -ForegroundColor Green
        $recovered = $true
        break
    }
    Write-Host "  Failed (exit $LASTEXITCODE). Retrying in 3s..." -ForegroundColor Red
    Start-Sleep -Seconds 3
}

if (-not $recovered) {
    Write-Host ''
    Write-Host 'nrfjprog failed 5 times. Trying J-Link Commander fallback...' -ForegroundColor Yellow
    Write-Host ''
    
    # J-Link Commander approach: connect + mass erase via CTRL-AP
    # nRF5340 CTRL-AP for APP core = AP index 2
    # CTRL-AP.ERASEALL register = offset 0x004 (AP register bank 0x00, reg 1)
    # CTRL-AP.ERASEALLSTATUS = offset 0x008 (AP register bank 0x00, reg 2)
    # CTRL-AP.APPROTECT.DISABLE = offset 0x010 (AP register bank 0x10, reg 0)
    # CTRL-AP.SECUREAPPROTECT.DISABLE = offset 0x014 (AP register bank 0x10, reg 1)
    
    $jlinkCmds = @"
connect
NRF5340_XXAA_APP
SWD
1000
sleep 500
WriteDP 2 0x02000000
sleep 100
WriteAP 1 0x00000001
sleep 2000
ReadAP 2
sleep 100
WriteDP 2 0x02000010
sleep 100
WriteAP 0 0x50FA50FA
sleep 100
WriteAP 1 0x50FA50FA
sleep 100
r
exit
"@
    $jlinkCmds | & $jlink 2>&1 | ForEach-Object { Write-Host $_ }
    
    Write-Host ''
    Write-Host 'J-Link Commander mass erase attempted.' -ForegroundColor Yellow
    Write-Host 'Trying nrfjprog recover again...' -ForegroundColor Yellow
    Start-Sleep -Seconds 3
    
    # Try recover again after JLink erase
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        Write-Host "--- Post-JLink attempt $attempt/3 ---" -ForegroundColor Yellow
        nrfjprog --recover --family NRF53 --coprocessor CP_APPLICATION --snr $snr --clockspeed 1000 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Host "  APP core recovered!" -ForegroundColor Green
            $recovered = $true
            break
        }
        Start-Sleep -Seconds 3
    }
}

if (-not $recovered) {
    Write-Host ''
    Write-Host 'RECOVERY FAILED after all attempts.' -ForegroundColor Red
    Write-Host 'Possible hardware issues:' -ForegroundColor Red
    Write-Host '  1. BQ25120A holding /RESET low - connect USB + battery simultaneously' -ForegroundColor Yellow
    Write-Host '  2. SWD wires too long or loose - check connections' -ForegroundColor Yellow
    Write-Host '  3. Try: disconnect power, hold P0.17 to VDD, reconnect, retry' -ForegroundColor Yellow
    exit 1
}

# ============================================================
# STEP 2: Recover NET core
# ============================================================
Write-Host ''
Write-Host '--- Recovering NET core ---' -ForegroundColor Yellow
for ($attempt = 1; $attempt -le 5; $attempt++) {
    nrfjprog --recover --family NRF53 --coprocessor CP_NETWORK --snr $snr --clockspeed 1000 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Host "  NET core recovered!" -ForegroundColor Green
        break
    }
    Write-Host "  Attempt $attempt failed. Retrying..." -ForegroundColor Red
    Start-Sleep -Seconds 3
}

# ============================================================
# STEP 3: Verify SWD
# ============================================================
Write-Host ''
Write-Host '--- Verifying SWD connection ---' -ForegroundColor Yellow
nrfjprog --memrd 0x00FF8000 --n 16 --family NRF53 --snr $snr --clockspeed 1000 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Host '  SWD verification failed, but continuing to try flash...' -ForegroundColor Yellow
}

# ============================================================
# STEP 4: Flash NET core
# ============================================================
$netHex = 'E:\peripheral_nus\build\merged_CPUNET.hex'
$appHex = 'E:\peripheral_nus\build\merged.hex'

if (Test-Path $netHex) {
    Write-Host ''
    Write-Host '--- Flashing NET core ---' -ForegroundColor Yellow
    nrfjprog --program $netHex --chiperase --verify --family NRF53 --coprocessor CP_NETWORK --snr $snr --clockspeed 1000 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Host '  NET core flashed OK' -ForegroundColor Green
    } else {
        Write-Host "  NET flash failed (exit $LASTEXITCODE)" -ForegroundColor Red
    }
}

# ============================================================
# STEP 5: Flash APP core
# ============================================================
if (Test-Path $appHex) {
    Write-Host ''
    Write-Host '--- Flashing APP core ---' -ForegroundColor Yellow
    nrfjprog --program $appHex --chiperase --verify --family NRF53 --coprocessor CP_APPLICATION --snr $snr --clockspeed 1000 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Host '  APP core flashed OK' -ForegroundColor Green
    } else {
        Write-Host "  APP flash failed (exit $LASTEXITCODE)" -ForegroundColor Red
    }
}

# ============================================================
# STEP 6: Write APPROTECT unlock (CRITICAL!)
# ============================================================
Write-Host ''
Write-Host '--- Writing APPROTECT unlock ---' -ForegroundColor Yellow
nrfjprog --memwr 0x00FF8000 --val 0x50FA50FA --family NRF53 --snr $snr --clockspeed 1000 2>&1
nrfjprog --memwr 0x00FF800C --val 0x50FA50FA --family NRF53 --snr $snr --clockspeed 1000 2>&1
if ($LASTEXITCODE -eq 0) {
    Write-Host '  APPROTECT + SECUREAPPROTECT unlocked' -ForegroundColor Green
} else {
    Write-Host '  WARNING: APPROTECT write may have failed!' -ForegroundColor Red
}

# ============================================================
# STEP 7: Reset
# ============================================================
Write-Host ''
Write-Host '--- Resetting ---' -ForegroundColor Yellow
nrfjprog --reset --family NRF53 --snr $snr --clockspeed 1000 2>&1

Write-Host ''
Write-Host '============================================' -ForegroundColor Green
Write-Host '  Done! Check:' -ForegroundColor Green
Write-Host '  1. Does the LED light up blue?' -ForegroundColor Green
Write-Host '  2. Can you see "Meow Sense Tag" in nRF Connect?' -ForegroundColor Green
Write-Host '============================================' -ForegroundColor Green
