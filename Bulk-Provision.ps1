<#
.SYNOPSIS
    Bulk provision multiple AVD machines in parallel from a CSV file.

.DESCRIPTION
    Reads machines.csv and provisions all VMs in parallel using background jobs.
    Each row specifies VMName, UserUPN, and Password.

    +--------------------------------------------------------------+
    |  CSV Format:                                                 |
    |  VMName,UserUPN,Password                                     |
    |  MQTLSCUS-90,user@domain.com,P@ssw0rd!                       |
    +--------------------------------------------------------------+

.PARAMETER CsvPath
    Path to the CSV file. Default: .\machines.csv

.PARAMETER SkipWait
    Skip the 30-minute post-deploy wait (for testing).

.PARAMETER MaxParallel
    Maximum number of parallel deployments. Default: 5

.EXAMPLE
    .\Bulk-Provision.ps1
    .\Bulk-Provision.ps1 -SkipWait
    .\Bulk-Provision.ps1 -CsvPath ".\my-machines.csv" -MaxParallel 3

.NOTES
    Prerequisites:
      - Az.Compute, Az.Network, Az.DesktopVirtualization, Az.Resources modules
      - Azure CLI (az) installed and logged in
      - Permissions: Contributor + User Access Administrator on the resource group
#>

param (
    [string]$CsvPath = ".\machines.csv",
    [switch]$SkipWait,
    [int]$MaxParallel = 5
)

# Temporarily bypass execution policy for this process to avoid execution errors
Set-ExecutionPolicy -ExecutionPolicy Bypass -Scope Process -Force

$ErrorActionPreference = "Stop"
$Script:StepResults = @()

# ============================================================================
# HELPER FUNCTIONS
# ============================================================================

function Write-StepHeader {
    param([string]$StepNumber, [string]$StepName)
    Write-Host ""
    Write-Host "+--------------------------------------------------------------+" -ForegroundColor Cyan
    Write-Host "|  STEP $StepNumber | $($StepName.PadRight(49))|" -ForegroundColor Cyan
    Write-Host "+--------------------------------------------------------------+" -ForegroundColor Cyan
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
Write-Host "+--------------------------------------------------------------+" -ForegroundColor Cyan
Write-Host "|  AVD BULK PROVISIONING                                       |" -ForegroundColor Cyan
Write-Host "+--------------------------------------------------------------+" -ForegroundColor Cyan
Write-Host ""

# ============================================================================
# STEP 1: VALIDATE INPUT
# ============================================================================

Write-StepHeader "1/4" "Validate Input & Configuration"

try {
    # Resolve all paths to absolute
    $ScriptDir = $PSScriptRoot
    $CsvFullPath = (Resolve-Path $CsvPath -ErrorAction Stop).Path
    $ProvisionScript = Join-Path $ScriptDir "Provision-AVDMachine.ps1"
    $ConfigFullPath = Join-Path $ScriptDir "Config.json"

    if (-not (Test-Path $ProvisionScript)) {
        throw "Provision-AVDMachine.ps1 not found at $ProvisionScript"
    }
    if (-not (Test-Path $ConfigFullPath)) {
        throw "Config.json not found at $ConfigFullPath"
    }

    $Config = Get-Content $ConfigFullPath -Raw | ConvertFrom-Json

    $Machines = Import-Csv $CsvFullPath
    if (-not $Machines -or @($Machines).Count -eq 0) {
        throw "No machines found in $CsvFullPath"
    }

    # Validate CSV columns
    $RequiredColumns = @("VMName", "UserUPN", "Password")
    foreach ($col in $RequiredColumns) {
        if ($col -notin $Machines[0].PSObject.Properties.Name) {
            throw "Missing required column '$col' in CSV. Required columns: $($RequiredColumns -join ', ')"
        }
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

    # Setup Master bulk log
    $LogDir = $Config.Logging.LogDirectory
    if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
    $MasterLog = Join-Path $LogDir "BulkProvision_Master_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"
    Start-Transcript -Path $MasterLog -Append
    Write-Host "  Master log started: $MasterLog" -ForegroundColor Gray

    # Save Azure context so background jobs can restore it
    Write-Host "  Saving Azure context for parallel jobs..." -ForegroundColor Gray
    $AzContextPath = Join-Path $env:TEMP "AzContext_BulkProvision.json"
    Save-AzContext -Path $AzContextPath -Force | Out-Null

    # --- Pre-generate Host Pool Registration Token ---
    $HostPoolName = $Config.HostPool.Name
    $HostPoolRG = $Config.HostPool.ResourceGroup
    
    Write-Host "  Ensuring valid Host Pool registration token exists..." -ForegroundColor Gray
    $HostPoolObj = Get-AzWvdHostPool -ResourceGroupName $HostPoolRG -Name $HostPoolName -ErrorAction Stop
    $RegistrationToken = ''
    
    try {
        if ($null -ne $HostPoolObj.RegistrationInfo -and $null -ne $HostPoolObj.RegistrationInfo.ExpirationTime) {
            $CurrentExpiryTime = $HostPoolObj.RegistrationInfo.ExpirationTime
            if ($CurrentExpiryTime -is [string]) { $CurrentExpiryTime = [datetime]::Parse($CurrentExpiryTime) }
            
            if ($CurrentExpiryTime.ToUniversalTime() -gt (Get-Date).ToUniversalTime().AddMinutes(30)) {
                $RegistrationToken = $HostPoolObj.RegistrationInfo.Token
                Write-Host "  Valid token already exists." -ForegroundColor Green
            }
        }
    }
    catch {
        # Property missing or strict mode error, continue to token generation
    }
    
    if ([string]::IsNullOrEmpty($RegistrationToken)) {
        Write-Host "  Generating new Master host pool registration token..." -ForegroundColor Yellow
        $TokenExpiry = (Get-Date).ToUniversalTime().AddHours(24).ToString('yyyy-MM-ddTHH:mm:ss.fffffffZ')
        $RegInfo = New-AzWvdRegistrationInfo -ResourceGroupName $HostPoolRG -HostPoolName $HostPoolName -ExpirationTime $TokenExpiry -ErrorAction Stop
        Write-Host "  Master registration token generated." -ForegroundColor Green
    }
    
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
Write-Host "  +----------------------------------------------------------+" -ForegroundColor White
Write-Host "  |  MACHINES TO PROVISION:                                  |" -ForegroundColor White
foreach ($m in $Machines) {
    $Entry = "  |  $($m.VMName.PadRight(16)) -> $($m.UserUPN)".PadRight(62) + "|"
    Write-Host $Entry -ForegroundColor White
}
Write-Host "  +----------------------------------------------------------+" -ForegroundColor White
Write-Host ""

$Confirm = Read-Host "  [WARN] Proceed with provisioning $(@($Machines).Count) machine(s)? (yes/no)"
if ($Confirm -ne "yes") {
    Write-Host "  Provisioning cancelled by user." -ForegroundColor Yellow
    Remove-Item $AzContextPath -Force -ErrorAction SilentlyContinue
    exit 0
}

# ============================================================================
# STEP 3: LAUNCH PARALLEL JOBS
# ============================================================================

Write-StepHeader "3/4" "Deploy $(@($Machines).Count) Machine(s) in Parallel"

$Jobs = @()
$JobMap = @{}
$SkipWaitFlag = $SkipWait.IsPresent

foreach ($m in $Machines) {
    # Throttle: wait if we've hit max parallel
    while (($Jobs | Where-Object { $_.State -eq 'Running' }).Count -ge $MaxParallel) {
        Start-Sleep -Seconds 5
    }

    Write-Host "  Starting job: $($m.VMName) -> $($m.UserUPN)" -ForegroundColor Gray

    $Job = Start-Job -ScriptBlock {
        param($Script, $VM, $User, $PassPlain, $DoSkipWait, $ConfigPath, $AzCtxPath, $WorkingDir)

        $ErrorActionPreference = "Stop"

        # Set working directory so relative paths resolve correctly
        Set-Location -Path $WorkingDir

        # Restore Azure context securely
        Import-Module Az.Accounts -ErrorAction Stop
        Import-AzContext -Path $AzCtxPath -ErrorAction Stop | Out-Null

        # Convert password to SecureString INSIDE the job to survive serialization
        $SecurePass = ConvertTo-SecureString $PassPlain -AsPlainText -Force

        try {
            if ($DoSkipWait) {
                & $Script -VMName $VM -UserUPN $User -AdminPassword $SecurePass -ConfigPath $ConfigPath -SkipWait
            }
            else {
                & $Script -VMName $VM -UserUPN $User -AdminPassword $SecurePass -ConfigPath $ConfigPath
            }
        }
        catch {
            throw "Provisioning script failed for $VM : $_"
        }
    } -ArgumentList $ProvisionScript, $m.VMName, $m.UserUPN, $m.Password, $SkipWaitFlag, $ConfigFullPath, $AzContextPath, $ScriptDir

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
        $VMName = $JobMap[$Job.Id]

        # Stream live output
        if ($Job.State -eq 'Running') {
            $LiveOutput = Receive-Job -Job $Job -ErrorAction SilentlyContinue
            if ($LiveOutput) {
                foreach ($line in $LiveOutput) {
                    Write-Host "  [$VMName] $line" -ForegroundColor DarkCyan
                }
            }
        }

        if ($Job.State -ne 'Running' -and $Job.Id -notin $CompletedJobs) {
            if ($Job.State -eq 'Completed') {
                Write-Host "  [DONE] $VMName provisioned successfully" -ForegroundColor Green
            }
            else {
                Write-Host "  [FAIL] $VMName - Job state: $($Job.State)" -ForegroundColor Red
                try {
                    $ReasonMessage = if ($Job.ChildJobs -and $Job.ChildJobs[0].JobStateInfo.Reason) { 
                        $Job.ChildJobs[0].JobStateInfo.Reason.Message 
                    }
                    else { 
                        "Unknown parallel job crash." 
                    }
                    Write-Host "--- Crash Reason for $VMName ---" -ForegroundColor Red
                    Write-Host "  $ReasonMessage" -ForegroundColor Red
                    Write-Host "----------------------------------" -ForegroundColor Red

                    $JobOutput = Receive-Job -Job $Job -ErrorAction SilentlyContinue
                    if ($JobOutput) {
                        Write-Host "--- Output for $VMName ---" -ForegroundColor DarkGray
                        $JobOutput | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
                        Write-Host "------------------------" -ForegroundColor DarkGray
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
    Write-StepResult "3/4" "Deploy Machines" $true "All $(@($Machines).Count) machine(s) provisioned"
}
else {
    Write-StepResult "3/4" "Deploy Machines" $false "$FailedJobs of $(@($Machines).Count) machine(s) failed"
}

# ============================================================================
# STEP 4: SUMMARY REPORT
# ============================================================================

Write-Host ""
Write-Host "----------------------------------------------------------------" -ForegroundColor Cyan
Write-Host "  BULK PROVISIONING SUMMARY REPORT" -ForegroundColor Cyan
Write-Host "  Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor Cyan
Write-Host "----------------------------------------------------------------" -ForegroundColor Cyan

foreach ($Job in $Jobs) {
    $VMName = $JobMap[$Job.Id]
    if ($Job.State -eq 'Completed') {
        Write-Host "  [PASS] $VMName" -ForegroundColor Green
    }
    else {
        Write-Host "  [FAIL] $VMName ($($Job.State))" -ForegroundColor Red
    }
}

Write-Host "----------------------------------------------------------------" -ForegroundColor Cyan

if ($FailedJobs -eq 0) {
    Write-Host "  RESULT: All $(@($Machines).Count) machine(s) PASSED. Ready for use." -ForegroundColor Green
}
else {
    Write-Host "  RESULT: $FailedJobs of $(@($Machines).Count) machine(s) FAILED. Review individual logs." -ForegroundColor Red
}

Write-Host "----------------------------------------------------------------" -ForegroundColor Cyan

# Cleanup
if (Get-Command Stop-Transcript -ErrorAction SilentlyContinue) { Stop-Transcript -ErrorAction SilentlyContinue }
$Jobs | Remove-Job -Force -ErrorAction SilentlyContinue
Remove-Item $AzContextPath -Force -ErrorAction SilentlyContinue
