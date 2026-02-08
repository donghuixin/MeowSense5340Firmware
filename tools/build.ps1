$env:ZEPHYR_BASE = "C:\ncs\v3.0.1\zephyr"
$env:PATH = "C:\ncs\toolchains\0b393f9e1b\opt\bin;C:\ncs\toolchains\0b393f9e1b\opt\bin\Scripts;C:\ncs\toolchains\0b393f9e1b\opt\bin\Lib;C:\ncs\toolchains\0b393f9e1b\mingw\bin;C:\ncs\toolchains\0b393f9e1b\opt\nanopb\generator-bin;" + $env:PATH

Set-Location E:\peripheral_nus

west build -b nrf5340dk/nrf5340/cpuapp --sysbuild -p 2>&1 | Out-File -FilePath E:\peripheral_nus\build_log4.txt -Encoding utf8

$exitCode = $LASTEXITCODE
"EXIT_CODE=$exitCode" | Out-File -FilePath E:\peripheral_nus\build_status.txt -Encoding utf8
if (Test-Path build\merged.hex) {
    "APP_HEX=OK size=$((Get-Item build\merged.hex).Length)" | Add-Content E:\peripheral_nus\build_status.txt
} else {
    "APP_HEX=MISSING" | Add-Content E:\peripheral_nus\build_status.txt
}
if (Test-Path build\merged_CPUNET.hex) {
    "NET_HEX=OK size=$((Get-Item build\merged_CPUNET.hex).Length)" | Add-Content E:\peripheral_nus\build_status.txt
}
"TIMESTAMP=$(Get-Date)" | Add-Content E:\peripheral_nus\build_status.txt
