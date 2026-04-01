<#
.SYNOPSIS
    Bulk deprovision multiple AVD machines in parallel from a CSV file.

.DESCRIPTION
    Reads machines.csv and deprovisions all VMs in parallel using background jobs.
    Only the VMName column is needed for deprovisioning.

.PARAMETER CsvPath
    Path to the CSV file. Default: .\machines.csv

.PARAMETER MaxParallel
    Maximum number of parallel deprovisions. Default: 5

.EXAMPLE
    .\Bulk-Deprovision.ps1
    .\Bulk-Deprovision.ps1 -CsvPath ".\my-machines.csv" -MaxParallel 3

.NOTES
    Prerequisites:
      - Az.Compute, Az.Network, Az.DesktopVirtualization, Az.Resources modules
      - Microsoft.Graph.Identity.DirectoryManagement module
      - Permissions: Contributor + User Access Administrator on the resource group
#>

param (
    [string]$CsvPath = ".\machines.csv",
    [int]$MaxParallel = 5
)

$ErrorActionPreference = "Stop"
$Script:StepResults = @()

# ============================================================================
# HELPER FUNCTIONS
# ============================================================================

function Write-StepHeader {
    param([string]$StepNumber, [string]$StepName)
    Write-Host ""
    Write-Host "╔══════════════════════════════════════════════════════════════╗" -ForegroundColor Cyan
    Write-Host "║  STEP $StepNumber │ $($StepName.PadRight(49))║" -ForegroundColor Cyan
    Write-Host "╚══════════════════════════════════════════════════════════════╝" -ForegroundColor Cyan
}

function Write-StepResult {
    param([string]$StepNumber, [string]$StepName, [bool]$Success, [string]$Message = "")
    $Status = if ($Success) { "PASS" } else { "FAIL" }
    $Color = if ($Success) { "Green" } else { "Red" }
    $Script:StepResults += [PSCustomObject]@{
        Step    = $StepNumber
        Name    = $StepName
        Status  = $Status
        Message = $Message
    }
    Write-Host "  [$Status] $StepName" -ForegroundColor $Color
    if ($Message) { Write-Host "         $Message" -ForegroundColor Gray }
}

# ============================================================================
# INITIALIZATION
# ============================================================================

Write-Host ""
Write-Host "╔══════════════════════════════════════════════════════════════╗" -ForegroundColor Red
Write-Host "║  AVD BULK DEPROVISIONING                                   ║" -ForegroundColor Red
Write-Host "╚══════════════════════════════════════════════════════════════╝" -ForegroundColor Red
Write-Host ""

# ============================================================================
# STEP 1: VALIDATE INPUT
# ============================================================================

Write-StepHeader "1/4" "Validate Input & Configuration"

try {
    $ScriptDir = $PSScriptRoot
    $CsvFullPath = (Resolve-Path $CsvPath -ErrorAction Stop).Path
    $DeprovisionScript = Join-Path $ScriptDir "Deprovision-AVDMachine.ps1"
    $ConfigFullPath = Join-Path $ScriptDir "Config.json"

    if (-not (Test-Path $DeprovisionScript)) {
        throw "Deprovision-AVDMachine.ps1 not found at $DeprovisionScript"
    }
    if (-not (Test-Path $ConfigFullPath)) {
        throw "Config.json not found at $ConfigFullPath"
    }

    $Machines = Import-Csv $CsvFullPath
    if (-not $Machines -or @($Machines).Count -eq 0) {
        throw "No machines found in $CsvFullPath"
    }

    Write-Host "  CSV file: $CsvFullPath" -ForegroundColor Gray
    Write-Host "  Machines found: $(@($Machines).Count)" -ForegroundColor Gray
    Write-Host "  Max parallel: $MaxParallel" -ForegroundColor Gray
    Write-StepResult "1/4" "Validate Input" $true "$(@($Machines).Count) machine(s) loaded from CSV"
}
catch {
    Write-StepResult "1/4" "Validate Input" $false $_.Exception.Message
    exit 1
}

# ============================================================================
# STEP 2: PRE-FLIGHT CHECKS
# ============================================================================

Write-StepHeader "2/4" "Pre-flight Checks"

try {
    Write-Host "  Checking Azure login status..." -ForegroundColor Gray
    $Context = Get-AzContext -ErrorAction SilentlyContinue
    if (-not $Context) {
        Write-Host "  No Azure context found. Attempting login..." -ForegroundColor Yellow
        Connect-AzAccount -ErrorAction Stop
        $Context = Get-AzContext
    }
    Write-Host "  Logged in as: $($Context.Account.Id)" -ForegroundColor Gray
    Write-Host "  Subscription: $($Context.Subscription.Name)" -ForegroundColor Gray

    Write-Host "  Saving Azure context for parallel jobs..." -ForegroundColor Gray
    $AzContextPath = Join-Path $env:TEMP "AzContext_BulkDeprovision.json"
    Save-AzContext -Path $AzContextPath -Force | Out-Null

    Write-StepResult "2/4" "Pre-flight Checks" $true "Azure context saved for $(@($Machines).Count) parallel job(s)"
}
catch {
    Write-StepResult "2/4" "Pre-flight Checks" $false $_.Exception.Message
    exit 1
}

# ============================================================================
# DISPLAY PLAN & CONFIRM
# ============================================================================

Write-Host ""
Write-Host "  ┌──────────────────────────────────────────────────────────┐" -ForegroundColor Red
Write-Host "  │  MACHINES TO DELETE:                                    │" -ForegroundColor Red
foreach ($m in $Machines) {
    $Entry = "  │  $($m.VMName)".PadRight(61) + "│"
    Write-Host $Entry -ForegroundColor Red
}
Write-Host "  └──────────────────────────────────────────────────────────┘" -ForegroundColor Red
Write-Host ""

$Confirm = Read-Host "  [WARN] Are you sure you want to DELETE all $(@($Machines).Count) machine(s)? (yes/no)"
if ($Confirm -ne "yes") {
    Write-Host "  Deprovisioning cancelled by user." -ForegroundColor Yellow
    Remove-Item $AzContextPath -Force -ErrorAction SilentlyContinue
    exit 0
}

# ============================================================================
# STEP 3: LAUNCH PARALLEL JOBS
# ============================================================================

Write-StepHeader "3/4" "Deprovision $(@($Machines).Count) Machine(s) in Parallel"

$Jobs = @()
$JobMap = @{}

foreach ($m in $Machines) {
    while (($Jobs | Where-Object { $_.State -eq 'Running' }).Count -ge $MaxParallel) {
        Start-Sleep -Seconds 5
    }

    Write-Host "  Starting job: $($m.VMName)" -ForegroundColor Gray

    $Job = Start-Job -ScriptBlock {
        param($Script, $VM, $AzCtxPath, $CfgPath, $WorkingDir)
        
        # Set working directory so relative paths (like ./Logs) resolve correctly
        Set-Location -Path $WorkingDir

        Import-Module Az.Accounts -ErrorAction Stop
        Import-AzContext -Path $AzCtxPath -ErrorAction Stop | Out-Null
        & $Script -VMName $VM -ConfigPath $CfgPath -Force
    } -ArgumentList $DeprovisionScript, $m.VMName, $AzContextPath, $ConfigFullPath, $ScriptDir

    $Jobs += $Job
    $JobMap[$Job.Id] = $m.VMName
}

Write-Host ""
Write-Host "  All $(@($Jobs).Count) job(s) launched. Monitoring progress..." -ForegroundColor Yellow
Write-Host ""

# Monitor progress
$CompletedJobs = @()
while ($CompletedJobs.Count -lt $Jobs.Count) {
    foreach ($Job in $Jobs) {
        if ($Job.State -ne 'Running' -and $Job.Id -notin $CompletedJobs) {
            $VMName = $JobMap[$Job.Id]
            if ($Job.State -eq 'Completed') {
                Write-Host "  [DONE] $VMName deprovisioned" -ForegroundColor Green
            }
            else {
                Write-Host "  [FAIL] $VMName - Job state: $($Job.State)" -ForegroundColor Red
                try {
                    $JobErrors = $Job | Receive-Job -ErrorAction SilentlyContinue 2>&1
                    $JobErrors | ForEach-Object {
                        $line = $_.ToString()
                        if ($line -match "FAIL|Error|Exception|CRITICAL") {
                            Write-Host "         $line" -ForegroundColor Red
                        }
                    }
                }
                catch {}
            }
            $CompletedJobs += $Job.Id
        }
    }
    if ($CompletedJobs.Count -lt $Jobs.Count) {
        $RunningCount = @($Jobs | Where-Object { $_.State -eq 'Running' }).Count
        Write-Host "  ... $RunningCount job(s) still running ..." -ForegroundColor Gray
        Start-Sleep -Seconds 15
    }
}

$PassedJobs = @($Jobs | Where-Object { $_.State -eq 'Completed' }).Count
$FailedJobs = @($Jobs | Where-Object { $_.State -ne 'Completed' }).Count

if ($FailedJobs -eq 0) {
    Write-StepResult "3/4" "Deprovision Machines" $true "All $(@($Machines).Count) machine(s) deleted"
}
else {
    Write-StepResult "3/4" "Deprovision Machines" $false "$FailedJobs of $(@($Machines).Count) machine(s) failed"
}

# ============================================================================
# STEP 4: SUMMARY REPORT
# ============================================================================

Write-Host ""
Write-Host "════════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host "  BULK DEPROVISIONING SUMMARY REPORT" -ForegroundColor Cyan
Write-Host "  Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor Cyan
Write-Host "════════════════════════════════════════════════════════════════" -ForegroundColor Cyan

foreach ($Job in $Jobs) {
    $VMName = $JobMap[$Job.Id]
    if ($Job.State -eq 'Completed') {
        Write-Host "  [PASS] $VMName" -ForegroundColor Green
    }
    else {
        Write-Host "  [FAIL] $VMName ($($Job.State))" -ForegroundColor Red
    }
}

Write-Host "════════════════════════════════════════════════════════════════" -ForegroundColor Cyan

if ($FailedJobs -eq 0) {
    Write-Host "  RESULT: All $(@($Machines).Count) machine(s) PASSED. Cleanup complete." -ForegroundColor Green
}
else {
    Write-Host "  RESULT: $FailedJobs of $(@($Machines).Count) machine(s) FAILED. Review individual logs." -ForegroundColor Red
}

Write-Host "════════════════════════════════════════════════════════════════" -ForegroundColor Cyan

# Cleanup
$Jobs | Remove-Job -Force -ErrorAction SilentlyContinue
Remove-Item $AzContextPath -Force -ErrorAction SilentlyContinue

