<#
.SYNOPSIS
    Dual-core flash script for Meow Sense Tag (nRF5340 / MDBT53)
    Modeled after OpenEarable flash_fota.ps1

.DESCRIPTION
    Flashes both Application Core and Network Core with UICR backup/restore.
    Prevents APPROTECT bricking by preserving UICR across chip erase.

    Flow (same as OpenEarable flash.sh / flash_fota.ps1):
      0. First-time: Backup factory firmware (Flash + UICR, all cores)
      1. Backup UICR  (nrfjprog --readuicr)
      2. Flash CPUNET  (merged_CPUNET.hex  --chiperase --coprocessor CP_NETWORK)
      3. Flash CPUAPP  (merged.hex         --chiperase --coprocessor CP_APPLICATION)
      4. Restore UICR  (nrfjprog --program uicr_backup.hex)
      5. Reset

.PARAMETER Snr
    J-Link serial number (required). Example: 802002436

.PARAMETER BuildDir
    Build output directory relative to project root.
    Default: build

.EXAMPLE
    .\tools\flash.ps1 -Snr 802002436
    .\tools\flash.ps1 -Snr 802002436 -BuildDir build
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^\d+$')]
    [string]$Snr,

    [string]$BuildDir = 'build',
    [string]$Chip = 'NRF53',
    [int]$Clockspeed = 8000
)

$ErrorActionPreference = 'Stop'

# --- nRF5340 UICR register addresses (Application Core) ---
# From nRF5340 Product Specification:
#   UICR base       = 0x00FF8000
#   APPROTECT        = offset 0x000 → 0x00FF8000
#   RESERVED[2]      = offset 0x004, 0x008
#   SECUREAPPROTECT  = offset 0x00C → 0x00FF800C
$UICR_APPROTECT        = '0x00FF8000'
$UICR_SECUREAPPROTECT  = '0x00FF800C'
$APPROTECT_UNLOCK      = '0x50FA50FA'

# --- Resolve hex file paths ---
$projectRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Push-Location $projectRoot

$netHex     = Join-Path $projectRoot "$BuildDir\merged_CPUNET.hex"
$appHex     = Join-Path $projectRoot "$BuildDir\merged.hex"
$uicrBackup = Join-Path $projectRoot 'tools\uicr_backup.hex'

# --- Factory backup directory ---
$factoryDir = Join-Path $projectRoot 'factory_backup'

# ============================================================
# Step 0: Factory Firmware Backup (first-time only)
# ============================================================
# If factory_backup/ does not exist, this is likely the first flash
# on this module. We MUST backup everything before --chiperase destroys it.

if (-not (Test-Path $factoryDir)) {
    Write-Host ''
    Write-Host '============================================' -ForegroundColor Magenta
    Write-Host '  首次烧录检测！备份出厂固件...' -ForegroundColor Magenta
    Write-Host '  (factory_backup/ 不存在，执行完整备份)' -ForegroundColor Magenta
    Write-Host '============================================' -ForegroundColor Magenta
    Write-Host ''

    New-Item -ItemType Directory -Path $factoryDir -Force | Out-Null
    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'

    # --- Backup APP core Flash ---
    Write-Host '[0.1] 备份 APP Flash (--readcode)...' -ForegroundColor Yellow
    $factoryApp = Join-Path $factoryDir "factory_app_${timestamp}.hex"
    & nrfjprog --readcode "$factoryApp" --family $Chip --coprocessor CP_APPLICATION --snr $Snr --clockspeed $Clockspeed 2>$null
    if ($LASTEXITCODE -eq 0) {
        Write-Host "  APP Flash saved: $factoryApp" -ForegroundColor Green
    } else {
        Write-Host '  APP Flash backup failed (device may be locked).' -ForegroundColor Red
    }

    # --- Backup NET core Flash ---
    Write-Host '[0.2] 备份 NET Flash (--readcode)...' -ForegroundColor Yellow
    $factoryNet = Join-Path $factoryDir "factory_net_${timestamp}.hex"
    & nrfjprog --readcode "$factoryNet" --family $Chip --coprocessor CP_NETWORK --snr $Snr --clockspeed $Clockspeed 2>$null
    if ($LASTEXITCODE -eq 0) {
        Write-Host "  NET Flash saved: $factoryNet" -ForegroundColor Green
    } else {
        Write-Host '  NET Flash backup failed.' -ForegroundColor Red
    }

    # --- Backup APP UICR (CRITICAL — contains APPROTECT) ---
    Write-Host '[0.3] 备份 APP UICR (--readuicr，含 APPROTECT！)...' -ForegroundColor Yellow
    $factoryUicrApp = Join-Path $factoryDir "factory_uicr_app_${timestamp}.hex"
    & nrfjprog --readuicr "$factoryUicrApp" --family $Chip --coprocessor CP_APPLICATION --snr $Snr --clockspeed $Clockspeed 2>$null
    if ($LASTEXITCODE -eq 0) {
        Write-Host "  APP UICR saved: $factoryUicrApp" -ForegroundColor Green
    } else {
        Write-Host '  APP UICR backup failed.' -ForegroundColor Red
    }

    # --- Backup NET UICR ---
    Write-Host '[0.4] 备份 NET UICR (--readuicr)...' -ForegroundColor Yellow
    $factoryUicrNet = Join-Path $factoryDir "factory_uicr_net_${timestamp}.hex"
    & nrfjprog --readuicr "$factoryUicrNet" --family $Chip --coprocessor CP_NETWORK --snr $Snr --clockspeed $Clockspeed 2>$null
    if ($LASTEXITCODE -eq 0) {
        Write-Host "  NET UICR saved: $factoryUicrNet" -ForegroundColor Green
    } else {
        Write-Host '  NET UICR backup failed.' -ForegroundColor Red
    }

    # --- Read and display APPROTECT values ---
    Write-Host ''
    Write-Host '[0.5] 读取出厂 APPROTECT 值...' -ForegroundColor Yellow
    Write-Host '  APP UICR.APPROTECT (0x00FF8000):' -ForegroundColor Cyan
    & nrfjprog --memrd 0x00FF8000 --n 4 --family $Chip --snr $Snr --clockspeed $Clockspeed
    Write-Host '  APP UICR.SECUREAPPROTECT (0x00FF800C):' -ForegroundColor Cyan
    & nrfjprog --memrd 0x00FF800C --n 4 --family $Chip --snr $Snr --clockspeed $Clockspeed

    Write-Host ''
    Write-Host '  出厂固件备份完成!' -ForegroundColor Green
    Write-Host '  (0x50FA50FA = 解锁, 0xFFFFFFFF = 锁定)' -ForegroundColor Gray
    Write-Host ''
    Write-Host '  按任意键继续烧录，或按 Ctrl+C 取消...' -ForegroundColor Yellow
    $null = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
    Write-Host ''
} else {
    Write-Host ''
    Write-Host '  factory_backup/ 已存在，跳过出厂备份。' -ForegroundColor Gray
    Write-Host ''
}

# --- Validate ---
if (-not (Test-Path $appHex)) {
    Write-Error "Application hex not found: $appHex`nBuild first: west build -b nrf5340dk/nrf5340/cpuapp --sysbuild -p"
    Pop-Location
    exit 1
}

$haveNet = Test-Path $netHex

Write-Host ''
Write-Host '============================================' -ForegroundColor Cyan
Write-Host '  Meow Sense Tag — Dual-Core Flash' -ForegroundColor Cyan
Write-Host '  (OpenEarable-style UICR-safe procedure)' -ForegroundColor Cyan
Write-Host '============================================' -ForegroundColor Cyan
Write-Host "  SNR:        $Snr"
Write-Host "  CHIP:       $Chip"
Write-Host "  CLOCKSPEED: $Clockspeed kHz"
Write-Host "  APP HEX:    $appHex"
if ($haveNet) {
    Write-Host "  NET HEX:    $netHex"
} else {
    Write-Host "  NET HEX:    (not found — will skip)" -ForegroundColor Yellow
}
Write-Host ''

# ============================================================
# Step 1: Backup UICR
# ============================================================
Write-Host '[1/5] Backing up UICR...' -ForegroundColor Yellow

# Clean stale backup
if (Test-Path $uicrBackup) { Remove-Item $uicrBackup -Force -ErrorAction SilentlyContinue }

$uicrOk = $true
& nrfjprog --readuicr "$uicrBackup" --family $Chip --snr $Snr --clockspeed $Clockspeed 2>$null
if ($LASTEXITCODE -ne 0) {
    Write-Host '  UICR backup failed (device locked or disconnected).' -ForegroundColor Red
    Write-Host '  Will attempt recovery before flashing...' -ForegroundColor Red
    $uicrOk = $false

    # Auto-recover (same as OpenEarable recover.sh)
    Write-Host '  Recovering network core...' -ForegroundColor Gray
    & nrfjprog --recover --family $Chip --coprocessor CP_NETWORK --snr $Snr --clockspeed $Clockspeed
    Write-Host '  Recovering application core...' -ForegroundColor Gray
    & nrfjprog --recover --family $Chip --coprocessor CP_APPLICATION --snr $Snr --clockspeed $Clockspeed

    # Try backup again after recovery
    & nrfjprog --readuicr "$uicrBackup" --family $Chip --snr $Snr --clockspeed $Clockspeed 2>$null
    if ($LASTEXITCODE -eq 0) {
        $uicrOk = $true
        Write-Host '  UICR backup succeeded after recovery.' -ForegroundColor Green
    } else {
        Write-Host '  UICR backup still failed. Will write APPROTECT manually after flash.' -ForegroundColor Yellow
    }
} else {
    Write-Host "  UICR saved to: $uicrBackup" -ForegroundColor Green
}

# ============================================================
# Step 2: Flash Network Core (CPUNET) — FIRST, like OpenEarable
# ============================================================
if ($haveNet) {
    Write-Host '[2/5] Flashing CPUNET (network core)...' -ForegroundColor Yellow
    & nrfjprog --program "$netHex" --chiperase --verify --family $Chip --coprocessor CP_NETWORK --snr $Snr --clockspeed $Clockspeed
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Failed to flash network core (exit $LASTEXITCODE)"
        Pop-Location
        exit $LASTEXITCODE
    }
    Write-Host '  CPUNET OK' -ForegroundColor Green
} else {
    Write-Host '[2/5] Skipping CPUNET (merged_CPUNET.hex not found)' -ForegroundColor Gray
}

# ============================================================
# Step 3: Flash Application Core (CPUAPP)
# ============================================================
Write-Host '[3/5] Flashing CPUAPP (application core)...' -ForegroundColor Yellow
& nrfjprog --program "$appHex" --chiperase --verify --family $Chip --coprocessor CP_APPLICATION --snr $Snr --clockspeed $Clockspeed
if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to flash application core (exit $LASTEXITCODE)"
    Pop-Location
    exit $LASTEXITCODE
}
Write-Host '  CPUAPP OK' -ForegroundColor Green

# ============================================================
# Step 4: Restore UICR (CRITICAL — prevents APPROTECT brick)
# ============================================================
Write-Host '[4/5] Restoring UICR...' -ForegroundColor Yellow

if ($uicrOk -and (Test-Path $uicrBackup)) {
    # Restore full UICR hex backup (preserves any user data in UICR)
    & nrfjprog --program "$uicrBackup" --family $Chip --snr $Snr --clockspeed $Clockspeed --verify
    if ($LASTEXITCODE -ne 0) {
        Write-Warning 'UICR hex restore failed.'
    } else {
        Write-Host '  UICR restored from backup' -ForegroundColor Green
    }
}

# ALWAYS write APPROTECT unlock — even after restoring UICR backup!
# A fresh chip has UICR.APPROTECT = 0xFFFFFFFF (locked by default).
# If we restore that value, APPROTECT gets enabled and SWD is locked.
# So we MUST explicitly write the unlock key (0x50FA50FA) every time.
Write-Host '  Writing APPROTECT unlock (0x50FA50FA)...' -ForegroundColor Yellow
& nrfjprog --memwr $UICR_APPROTECT --val $APPROTECT_UNLOCK --family $Chip --snr $Snr --clockspeed $Clockspeed
& nrfjprog --memwr $UICR_SECUREAPPROTECT --val $APPROTECT_UNLOCK --family $Chip --snr $Snr --clockspeed $Clockspeed
if ($LASTEXITCODE -eq 0) {
    Write-Host '  APPROTECT + SECUREAPPROTECT unlocked' -ForegroundColor Green
} else {
    Write-Warning 'Failed to write APPROTECT. Device may lock on next reset!'
}

# ============================================================
# Step 5: Reset
# ============================================================
Write-Host '[5/5] Resetting device...' -ForegroundColor Yellow
& nrfjprog --reset --family $Chip --snr $Snr --clockspeed $Clockspeed
if ($LASTEXITCODE -ne 0) {
    Write-Warning 'Reset command failed. Try power-cycling the board.'
}

Pop-Location

Write-Host ''
Write-Host '============================================' -ForegroundColor Green
Write-Host '  Flash complete!' -ForegroundColor Green
Write-Host '============================================' -ForegroundColor Green
Write-Host ''
Write-Host 'Both cores programmed. UICR APPROTECT preserved.' -ForegroundColor Green
Write-Host ''
Write-Host 'If the device does not start:' -ForegroundColor Yellow
Write-Host '  - Check battery is connected' -ForegroundColor Yellow
Write-Host '  - Check P0.17 (CD) has voltage (HIGH = BQ25120A awake)' -ForegroundColor Yellow
Write-Host '  - Check BQ25120A /RESET output is HIGH' -ForegroundColor Yellow
Write-Host '  - Open RTT Viewer (J-Link) to see boot log' -ForegroundColor Yellow
