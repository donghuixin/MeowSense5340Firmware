<#
.SYNOPSIS
    Recovery script for bricked Meow Sense Tag boards (nRF5340 / MDBT53)
    Modeled after OpenEarable recover.sh

.DESCRIPTION
    Recovers boards with locked APPROTECT or corrupted flash.

    BEFORE running this script:
      1. Connect J-Link to the board via SWD
      2. If /RESET is stuck at 0V (BQ25120A holding it low):
         a. Connect USB power (PG pin may release /RESET)
         b. OR solder a wire from P0.17 pad to VDD to force CD HIGH
         c. OR hold a wire touching P0.17 to VDD while running this script
      3. If the board has battery — make sure it is connected

    The script:
      a. Recovers network core  (nrfjprog --recover --coprocessor CP_NETWORK)
      b. Recovers application core (nrfjprog --recover --coprocessor CP_APPLICATION)
      c. Verifies SWD connection
      d. Writes APPROTECT + SECUREAPPROTECT unlock to UICR
      e. Resets

.PARAMETER Snr
    J-Link serial number (required)

.EXAMPLE
    .\tools\recover.ps1 -Snr 802002436
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^\d+$')]
    [string]$Snr,

    [string]$Chip = 'NRF53',
    [int]$Clockspeed = 8000
)

$ErrorActionPreference = 'Continue'

# --- nRF5340 UICR register addresses ---
# APPROTECT:       offset 0x000  → 0x00FF8000
# SECUREAPPROTECT: offset 0x00C  → 0x00FF800C   (NOT 0x004!)
$UICR_APPROTECT        = '0x00FF8000'
$UICR_SECUREAPPROTECT  = '0x00FF800C'
$APPROTECT_UNLOCK      = '0x50FA50FA'

Write-Host ''
Write-Host '============================================' -ForegroundColor Cyan
Write-Host '  nRF5340 Board Recovery' -ForegroundColor Cyan
Write-Host '============================================' -ForegroundColor Cyan
Write-Host "  SNR: $Snr"
Write-Host ''
Write-Host 'IMPORTANT: If /RESET is stuck at 0V you need to:' -ForegroundColor Yellow
Write-Host '  - Connect USB (PG pin wakes BQ25120A)' -ForegroundColor Yellow
Write-Host '  - OR hold P0.17 (CD) to VDD with a wire' -ForegroundColor Yellow
Write-Host ''

# ============================================================
# Step 1: Recover Network Core
# ============================================================
Write-Host '[1/5] Recovering network core...' -ForegroundColor Yellow
& nrfjprog --recover --family $Chip --coprocessor CP_NETWORK --snr $Snr --clockspeed $Clockspeed
if ($LASTEXITCODE -eq 0) {
    Write-Host '  Network core recovered' -ForegroundColor Green
} else {
    Write-Host "  Network core recovery failed (exit $LASTEXITCODE)" -ForegroundColor Red
    Write-Host '  Retrying with slower clock (1000 kHz)...' -ForegroundColor Gray
    & nrfjprog --recover --family $Chip --coprocessor CP_NETWORK --snr $Snr --clockspeed 1000
    if ($LASTEXITCODE -eq 0) {
        Write-Host '  Network core recovered (slow clock)' -ForegroundColor Green
    } else {
        Write-Host '  Network core recovery still failed' -ForegroundColor Red
    }
}

# ============================================================
# Step 2: Recover Application Core
# ============================================================
Write-Host '[2/5] Recovering application core...' -ForegroundColor Yellow
& nrfjprog --recover --family $Chip --coprocessor CP_APPLICATION --snr $Snr --clockspeed $Clockspeed
if ($LASTEXITCODE -eq 0) {
    Write-Host '  Application core recovered' -ForegroundColor Green
} else {
    Write-Host "  Application core recovery failed (exit $LASTEXITCODE)" -ForegroundColor Red
    Write-Host '  Retrying with slower clock (1000 kHz)...' -ForegroundColor Gray
    & nrfjprog --recover --family $Chip --coprocessor CP_APPLICATION --snr $Snr --clockspeed 1000
    if ($LASTEXITCODE -eq 0) {
        Write-Host '  Application core recovered (slow clock)' -ForegroundColor Green
    } else {
        Write-Host '  Application core recovery still failed' -ForegroundColor Red
    }
}

# ============================================================
# Step 3: Verify SWD connection
# ============================================================
Write-Host '[3/5] Verifying SWD connection...' -ForegroundColor Yellow
& nrfjprog --readregs --family $Chip --snr $Snr --clockspeed $Clockspeed 2>$null
if ($LASTEXITCODE -eq 0) {
    Write-Host '  SWD connection OK' -ForegroundColor Green
} else {
    Write-Host '  Cannot connect to device via SWD.' -ForegroundColor Red
    Write-Host ''
    Write-Host '  Recovery FAILED. Possible causes:' -ForegroundColor Red
    Write-Host '    1. /RESET held LOW by BQ25120A — need hardware intervention' -ForegroundColor Red
    Write-Host '    2. SWD wiring issue (check SWDIO/SWDCLK/GND)' -ForegroundColor Red
    Write-Host '    3. No power to nRF5340' -ForegroundColor Red
    Write-Host ''
    Write-Host '  Hardware fix:' -ForegroundColor Yellow
    Write-Host '    - Solder 10K pullup from P0.17 (CD) to VDD' -ForegroundColor Yellow
    Write-Host '    - Or short P0.17 (CD) to VDD temporarily, then retry' -ForegroundColor Yellow
    exit 1
}

# ============================================================
# Step 4: Write APPROTECT unlock to UICR
# ============================================================
Write-Host '[4/5] Writing APPROTECT unlock to UICR...' -ForegroundColor Yellow
# Address reference (nRF5340 Product Specification):
#   UICR.APPROTECT       = 0x00FF8000  (offset 0x000)
#   UICR.SECUREAPPROTECT = 0x00FF800C  (offset 0x00C)  ← NOT 0x004!
#   Unlock key            = 0x50FA50FA
& nrfjprog --memwr $UICR_APPROTECT --val $APPROTECT_UNLOCK --family $Chip --snr $Snr --clockspeed $Clockspeed
& nrfjprog --memwr $UICR_SECUREAPPROTECT --val $APPROTECT_UNLOCK --family $Chip --snr $Snr --clockspeed $Clockspeed
if ($LASTEXITCODE -eq 0) {
    Write-Host '  APPROTECT + SECUREAPPROTECT unlocked in UICR' -ForegroundColor Green
} else {
    Write-Host '  Failed to write UICR' -ForegroundColor Red
}

# ============================================================
# Step 5: Reset
# ============================================================
Write-Host '[5/5] Resetting device...' -ForegroundColor Yellow
& nrfjprog --reset --family $Chip --snr $Snr --clockspeed $Clockspeed

Write-Host ''
Write-Host '============================================' -ForegroundColor Green
Write-Host '  Recovery Complete' -ForegroundColor Green
Write-Host '============================================' -ForegroundColor Green
Write-Host ''
Write-Host 'Board should now be accessible via SWD.' -ForegroundColor Green
Write-Host 'Next step — flash the firmware:' -ForegroundColor Yellow
Write-Host "  .\tools\flash.ps1 -Snr $Snr" -ForegroundColor Cyan
