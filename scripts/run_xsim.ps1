<#
    run_xsim.ps1 -- run the assertion + covergroup tier on AMD Vivado XSim

    The Icarus tier (make regress) is the portable one and runs in CI.
    XSim adds what Icarus cannot compile: bound SystemVerilog assertions,
    covergroups, and the constrained random test.

        .\scripts\run_xsim.ps1                     # whole suite
        .\scripts\run_xsim.ps1 -Tests smoke,random_sv
        .\scripts\run_xsim.ps1 -VivadoBin "C:\Xilinx\2024.1\Vivado\bin"
#>
param(
    [string[]] $Tests = @(),
    [string]   $VivadoBin = "C:\AMDDesignTools\2026.1\Vivado\bin",
    [switch]   $KeepGoing
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

if (-not (Test-Path $VivadoBin)) {
    throw "Vivado bin not found at '$VivadoBin'. Pass -VivadoBin <path>."
}

# Vivado's launchers are .bat files; this environment variable makes bare
# name .bat spawns fail, so clear it before calling them.
Remove-Item Env:NoDefaultCurrentDirectoryInExePath -ErrorAction SilentlyContinue
$env:PATH = "$VivadoBin;$env:PATH"

$work = Join-Path $root "build_xsim"
New-Item -ItemType Directory -Force $work | Out-Null
New-Item -ItemType Directory -Force (Join-Path $root "results") | Out-Null

$sources = @(
    "rtl/i2c_pkg.sv", "rtl/i2c_bit_ctrl.sv", "rtl/i2c_byte_ctrl.sv", "rtl/i2c_master.sv",
    "tb/tb_log.sv", "tb/apb_master_bfm.sv", "tb/i2c_slave_model.sv",
    "tb/i2c_other_master.sv", "tb/i2c_monitor.sv", "tb/i2c_coverage.sv",
    "tb/i2c_scoreboard.sv", "tb/i2c_reg_api.sv", "tb/tb_top.sv",
    "sva/i2c_sva.sv"
)

Write-Host "analysing ..." -ForegroundColor Cyan
$vlogArgs = @("-sv", "-i", "tb/tests",
              "-d", "SV_COVERGROUPS", "-d", "SV_RANDOM", "-d", "SVA_ON",
              "-log", "$work/xvlog.log") + $sources
& cmd /c "xvlog $($vlogArgs -join ' ') 2>&1" | Tee-Object -Variable vlogOut | Out-Null
if ($vlogOut -match "^ERROR") { $vlogOut | Where-Object { $_ -match "ERROR" }; throw "xvlog failed" }

Write-Host "elaborating ..." -ForegroundColor Cyan
& cmd /c "xelab -relax -s mh_i2c -log $work/xelab.log tb_top 2>&1" |
    Tee-Object -Variable elabOut | Out-Null
if ($elabOut -match "^ERROR") { $elabOut | Where-Object { $_ -match "ERROR" }; throw "xelab failed" }

if ($Tests.Count -eq 0) {
    # same source of truth as the Icarus regression, plus the _sv tests
    $svh = Get-Content "tb/tests/i2c_tests.svh" -Raw
    $Tests = [regex]::Matches($svh, 'test_name\s*==\s*"([A-Za-z0-9_]+)"') |
             ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
}

$fails = 0
$rows  = @()
foreach ($t in $Tests) {
    $out = & cmd /c "xsim mh_i2c -runall -testplusarg ""TEST=$t"" -testplusarg ""VERB=1"" -log $work/$t.log 2>&1"
    $line = $out | Where-Object { $_ -match "TEST_RESULT:" } | Select-Object -First 1
    $cov  = $out | Where-Object { $_ -match "covergroups:" } | Select-Object -First 1

    # A failing concurrent assertion reaches the log through $error, which
    # XSim prints as "Error: <message>" - the word "assert" never appears.
    # Matching on it counted every real assertion failure as zero, and since
    # the verdict came only from the testbench's own TEST_RESULT line, this
    # tier would report [ok] for a design that violated its assertions on
    # every bit.  Both halves of that are fixed here.
    $asrtLines = $out | Where-Object { $_ -match '^\s*Error:' }
    $asrt      = $asrtLines.Count

    if (($line -match "PASS") -and ($asrt -eq 0)) {
        Write-Host ("  [ok  ] {0,-14} {1}" -f $t, $cov) -ForegroundColor Green
    } else {
        $fails++
        $why = if ($asrt -gt 0) { "$asrt assertion failure(s)" } else { $line }
        Write-Host ("  [FAIL] {0,-14} {1}" -f $t, $why) -ForegroundColor Red
        $asrtLines + ($out | Where-Object { $_ -match "ERROR" }) |
            Select-Object -Unique -First 6 |
            ForEach-Object { Write-Host "         $_" }
        if (-not $KeepGoing) { break }
    }
    $rows += [pscustomobject]@{ test = $t; result = $line; assertions = $asrt }
}

Write-Host ""
Write-Host ("xsim: {0}/{1} tests passed" -f ($Tests.Count - $fails), $Tests.Count)
exit $fails
