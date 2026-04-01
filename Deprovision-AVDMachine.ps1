<#
.SYNOPSIS
    One-click AVD Machine Deprovisioning Script.
    Removes user assignment, RBAC role, session host registration, and deletes
    the VM with all associated resources (NIC, OS Disk).

.DESCRIPTION
    Production-grade deprovisioning automation for Azure Virtual Desktop.

    Execution Flow:
    ╔══════════════════════════════════════════════════════════════╗
    ║  STEP 1  │ Delete device from Entra ID                     ║
    ║  STEP 2  │ Remove device from Intune                        ║
    ║  STEP 3  │ Remove RBAC role assignment                     ║
    ║  STEP 4  │ Remove session host from host pool              ║
    ║  STEP 5  │ Delete VM + NIC + OS Disk                       ║
    ╚══════════════════════════════════════════════════════════════╝

.PARAMETER VMName
    Name of the VM to deprovision (e.g., MQTLSCUS-90).

.PARAMETER ConfigPath
    Path to Config.json. Default: ./Config.json

.PARAMETER Force
    Skip confirmation prompts.

.PARAMETER WhatIf
    Dry-run mode. Shows what would happen without making changes.

.EXAMPLE
    .\Deprovision-AVDMachine.ps1 -VMName "MQTLSCUS-90"

.EXAMPLE
    .\Deprovision-AVDMachine.ps1 -VMName "MQTLSCUS-90" -Force

.NOTES
    Prerequisites:
      - Az.Compute, Az.Network, Az.DesktopVirtualization, Az.Resources modules
      - Permissions: Contributor + User Access Administrator on the resource group
#>

[CmdletBinding(SupportsShouldProcess)]
param (
    [Parameter(Mandatory = $true, HelpMessage = "Name of the VM to deprovision (e.g., MQTLSCUS-90)")]
    [ValidateNotNullOrEmpty()]
    [string]$VMName,

    [Parameter(Mandatory = $false)]
    [string]$ConfigPath = ".\Config.json",

    [Parameter(Mandatory = $false)]
    [switch]$Force
)

# ============================================================================
# INITIALIZATION
# ============================================================================
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$Script:StepResults = @()

# --- Load Configuration ---
if (-not (Test-Path $ConfigPath)) {
    Write-Error "Config file not found at $ConfigPath. Please provide a valid Config.json."
    exit 1
}
$Config = Get-Content $ConfigPath -Raw | ConvertFrom-Json

# --- Setup Logging ---
$LogDir = $Config.Logging.LogDirectory
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force -WhatIf:$false | Out-Null }
$LogFile = Join-Path $LogDir "Deprovision_${VMName}_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"

if ($Config.Logging.EnableTranscript -and -not $WhatIfPreference) {
    Start-Transcript -Path $LogFile -Append
}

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

function Write-SummaryReport {
    Write-Host ""
    Write-Host "════════════════════════════════════════════════════════════════" -ForegroundColor Cyan
    Write-Host "  DEPROVISIONING SUMMARY REPORT" -ForegroundColor Cyan
    Write-Host "  VM: $VMName" -ForegroundColor Cyan
    Write-Host "  Time: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor Cyan
    Write-Host "════════════════════════════════════════════════════════════════" -ForegroundColor Cyan
    foreach ($Result in $Script:StepResults) {
        $Color = if ($Result.Status -eq "PASS") { "Green" } else { "Red" }
        Write-Host "  [$($Result.Status)] Step $($Result.Step): $($Result.Name)" -ForegroundColor $Color
        if ($Result.Message) { Write-Host "         $($Result.Message)" -ForegroundColor Gray }
    }
    Write-Host "════════════════════════════════════════════════════════════════" -ForegroundColor Cyan
    $FailCount = @($Script:StepResults | Where-Object { $_.Status -eq "FAIL" }).Count
    if ($FailCount -gt 0) {
        Write-Host "  RESULT: $FailCount step(s) FAILED. Review log: $LogFile" -ForegroundColor Red
    }
    else {
        Write-Host "  RESULT: All steps PASSED. Machine fully deprovisioned." -ForegroundColor Green
    }
    Write-Host "════════════════════════════════════════════════════════════════" -ForegroundColor Cyan
}

function Test-AzureLogin {
    Write-Host "  Checking Azure login status..." -ForegroundColor Gray
    $Context = Get-AzContext -ErrorAction SilentlyContinue
    if (-not $Context) {
        Write-Host "  No Azure context found. Attempting login..." -ForegroundColor Yellow
        Connect-AzAccount -ErrorAction Stop
        $Context = Get-AzContext
    }
    if ($Config.Azure.SubscriptionId -and $Config.Azure.SubscriptionId -ne '<YOUR-SUBSCRIPTION-ID>') {
        Set-AzContext -SubscriptionId $Config.Azure.SubscriptionId -ErrorAction Stop | Out-Null
    }
    Write-Host "  Logged in as: $($Context.Account.Id)" -ForegroundColor Gray
    Write-Host "  Subscription: $($Context.Subscription.Name)" -ForegroundColor Gray
    return $true
}

function Test-RequiredModules {
    $RequiredModules = @("Az.Compute", "Az.Network", "Az.DesktopVirtualization", "Az.Resources")
    $Missing = @()
    foreach ($Module in $RequiredModules) {
        if (-not (Get-Module -ListAvailable -Name $Module)) {
            $Missing += $Module
        }
    }
    
    # Graph Modules are finicky and Must be exactly the same version to avoid GetTokenAsync errors
    $GraphModules = @("Microsoft.Graph.Authentication", "Microsoft.Graph.Identity.DirectoryManagement", "Microsoft.Graph.DeviceManagement")
    $TargetGraphVersion = "2.23.0" # A known stable version
    $GraphNeedsInstall = $false

    foreach ($GMod in $GraphModules) {
        $Installed = Get-Module -ListAvailable -Name $GMod
        if (-not $Installed -or ($Installed.Version -notin $TargetGraphVersion)) {
            $GraphNeedsInstall = $true
            break
        }
    }

    if ($Missing.Count -gt 0) {
        Write-Host "  Missing required Azure modules: $($Missing -join ', '). Attempting to install..." -ForegroundColor Yellow
        Install-Module -Name $Missing -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
        Write-Host "  Successfully installed Azure modules." -ForegroundColor Green
    }
    
    if ($GraphNeedsInstall) {
        Write-Host "  Microsoft Graph modules are missing or have mismatched versions." -ForegroundColor Yellow
        Write-Host "  Wiping existing Graph modules to prevent GetTokenAsync errors..." -ForegroundColor Gray
        
        # Suppress errors if they don't exist
        Get-InstalledModule -Name "Microsoft.Graph*" -ErrorAction Ignore | ForEach-Object { 
            Uninstall-Module -Name $_.Name -AllVersions -Force -ErrorAction Ignore 
        }

        Write-Host "  Installing clean Microsoft Graph modules (Version $TargetGraphVersion)..." -ForegroundColor Yellow
        foreach ($GMod in $GraphModules) {
            Write-Host "  Installing $GMod..." -ForegroundColor Gray
            Install-Module -Name $GMod -RequiredVersion $TargetGraphVersion -Scope CurrentUser -Force -AllowClobber -ErrorAction Stop
        }
        Write-Host "  Successfully installed matching Graph modules." -ForegroundColor Green
    }

    Write-Host "  All required modules are available and version-matched." -ForegroundColor Gray
}

# ============================================================================
# PRE-FLIGHT CHECKS
# ============================================================================
Write-Host ""
Write-Host "╔══════════════════════════════════════════════════════════════╗" -ForegroundColor Red
Write-Host "║  AVD ONE-CLICK DEPROVISIONING                              ║" -ForegroundColor Red
Write-Host "║  VM: $($VMName.PadRight(53))║" -ForegroundColor Red
Write-Host "╚══════════════════════════════════════════════════════════════╝" -ForegroundColor Red

Write-Host ""
Write-Host "  Pre-flight checks..." -ForegroundColor Cyan
Test-RequiredModules
Test-AzureLogin

# Extract config values
$ResourceGroup = $Config.ResourceGroup.Name
$HostPoolName = $Config.HostPool.Name
$HostPoolRG = $Config.HostPool.ResourceGroup

# --- Discover VM and associated resources ---
Write-Host ""
Write-Host "  Discovering resources for VM '$VMName'..." -ForegroundColor Cyan

$VM = Get-AzVM -ResourceGroupName $ResourceGroup -Name $VMName -ErrorAction SilentlyContinue
if (-not $VM) {
    Write-Host "  VM '$VMName' not found in resource group '$ResourceGroup'." -ForegroundColor Red
    Write-Host "  Nothing to deprovision." -ForegroundColor Yellow
    if ($Config.Logging.EnableTranscript) { Stop-Transcript }
    exit 0
}

# Discover NIC
$NICId = $VM.NetworkProfile.NetworkInterfaces[0].Id
$NICName = ($NICId -split '/')[-1]

# Discover OS Disk
$OSDiskName = $VM.StorageProfile.OsDisk.Name

# Discover assigned user from host pool
$AssignedUser = $null
$SessionHost = $null
try {
    $AllHosts = Get-AzWvdSessionHost -ResourceGroupName $HostPoolRG -HostPoolName $HostPoolName -ErrorAction SilentlyContinue
    $SessionHost = $AllHosts | Where-Object { $_.Name -like "*$VMName*" } | Select-Object -First 1
    if ($SessionHost -and $SessionHost.AssignedUser) {
        $AssignedUser = $SessionHost.AssignedUser
    }
}
catch {
    Write-Host "  Could not query host pool (non-critical)." -ForegroundColor Yellow
}

# --- Display Confirmation ---
Write-Host ""
Write-Host "  ┌──────────────────────────────────────────────────────────┐" -ForegroundColor Yellow
Write-Host "  │  RESOURCES TO BE DELETED:                               │" -ForegroundColor Yellow
Write-Host "  │  VM:            $($VMName.PadRight(40))│" -ForegroundColor Yellow
Write-Host "  │  NIC:           $($NICName.PadRight(40))│" -ForegroundColor Yellow
Write-Host "  │  OS Disk:       $($OSDiskName.PadRight(40))│" -ForegroundColor Yellow
$UserDisplay = if ($AssignedUser) { $AssignedUser } else { "(none)" }
Write-Host "  │  Assigned User: $($UserDisplay.PadRight(40))│" -ForegroundColor Yellow
$HostDisplay = if ($SessionHost) { "Yes" } else { "No" }
Write-Host "  │  In Host Pool:  $($HostDisplay.PadRight(40))│" -ForegroundColor Yellow
Write-Host "  └──────────────────────────────────────────────────────────┘" -ForegroundColor Yellow

if (-not $Force -and -not $WhatIfPreference) {
    Write-Host ""
    $Confirm = Read-Host "  [WARN] Are you sure you want to DELETE all above resources? (yes/no)"
    if ($Confirm -notin @("yes", "y", "YES", "Y")) {
        Write-Host "  Deprovisioning cancelled by user." -ForegroundColor Yellow
        if ($Config.Logging.EnableTranscript) { Stop-Transcript }
        exit 0
    }
}

# ============================================================================
# STEP 1: Delete Device from Entra ID
# ============================================================================

Write-StepHeader "1/5" "Delete Device from Entra ID"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Delete device '$VMName' from Entra ID")) {

        # Connect to Microsoft Graph with device management scopes
        Write-Host "  Connecting to Microsoft Graph..." -ForegroundColor Gray
        
        # Stagger parallel executions to prevent Graph token cache and module load collisions
        Start-Sleep -Seconds (Get-Random -Minimum 1 -Maximum 15)
        
        Import-Module Microsoft.Graph.Authentication -ErrorAction Stop
        Import-Module Microsoft.Graph.Identity.DirectoryManagement -ErrorAction Stop

        $TenantId = $Config.Azure.TenantId
        Connect-MgGraph -Scopes "Device.Read.All", "Device.ReadWrite.All", "DeviceManagementManagedDevices.ReadWrite.All" -TenantId $TenantId -NoWelcome -ErrorAction Stop

        # Find all device records matching the VM name
        Write-Host "  Searching for device '$VMName' in Entra ID..." -ForegroundColor Gray
        $Devices = Get-MgDevice -Filter "displayName eq '$VMName'" -ErrorAction Stop

        if ($Devices -and @($Devices).Count -gt 0) {
            foreach ($Device in @($Devices)) {
                Write-Host "  Deleting Entra ID device: $($Device.DisplayName) (ID: $($Device.Id))..." -ForegroundColor Gray
                Remove-MgDevice -DeviceId $Device.Id -ErrorAction Stop
            }
            Write-Host "  Entra ID device record(s) deleted." -ForegroundColor Green
            Write-StepResult "1/5" "Delete Entra Device" $true "Removed $(@($Devices).Count) device record(s)"
        }
        else {
            Write-Host "  No Entra ID device record found for '$VMName'." -ForegroundColor Gray
            Write-StepResult "1/5" "Delete Entra Device" $true "No device found (skipped)"
        }
    }
}
catch {
    Write-StepResult "1/5" "Delete Entra Device" $false $_.Exception.Message
    Write-Host "  WARNING: Failed to delete Entra ID device. Continuing..." -ForegroundColor Yellow
}

# ============================================================================
# STEP 2: Remove Device from Intune
# ============================================================================

Write-StepHeader "2/5" "Remove Device from Intune"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Remove device '$VMName' from Intune")) {
        Write-Host "  Searching for device '$VMName' in Intune..." -ForegroundColor Gray
        
        # Stagger to prevent parallel load issues
        Start-Sleep -Seconds (Get-Random -Minimum 1 -Maximum 10)
        
        Import-Module Microsoft.Graph.DeviceManagement -ErrorAction Stop

        $IntuneDevices = Get-MgDeviceManagementManagedDevice -Filter "deviceName eq '$VMName'" -ErrorAction Stop

        if ($IntuneDevices -and @($IntuneDevices).Count -gt 0) {
            foreach ($IntuneDevice in @($IntuneDevices)) {
                Write-Host "  Deleting Intune device: $($IntuneDevice.DeviceName) (ID: $($IntuneDevice.Id))..." -ForegroundColor Gray
                Remove-MgDeviceManagementManagedDevice -ManagedDeviceId $IntuneDevice.Id -ErrorAction Stop
            }
            Write-Host "  Intune device record(s) deleted." -ForegroundColor Green
            Write-StepResult "2/5" "Remove from Intune" $true "Removed $(@($IntuneDevices).Count) Intune device(s)"
        }
        else {
            Write-Host "  No Intune device record found for '$VMName'." -ForegroundColor Gray
            Write-StepResult "2/5" "Remove from Intune" $true "No Intune device found (skipped)"
        }
    }
}
catch {
    Write-StepResult "2/5" "Remove from Intune" $false $_.Exception.Message
    Write-Host "  WARNING: Failed to remove Intune device. Continuing..." -ForegroundColor Yellow
}

# ============================================================================
# STEP 3: Remove RBAC Role Assignment
# ============================================================================

Write-StepHeader "3/5" "Remove RBAC Role Assignment"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Remove 'Virtual Machine User Login' RBAC role")) {
        if ($AssignedUser) {
            $RoleName = "Virtual Machine User Login"
            Write-Host "  Checking for role '$RoleName' on VM scope..." -ForegroundColor Gray

            $ExistingRole = Get-AzRoleAssignment `
                -SignInName $AssignedUser `
                -RoleDefinitionName $RoleName `
                -Scope $VM.Id `
                -ErrorAction SilentlyContinue

            if ($ExistingRole) {
                Remove-AzRoleAssignment `
                    -SignInName $AssignedUser `
                    -RoleDefinitionName $RoleName `
                    -Scope $VM.Id `
                    -ErrorAction Stop | Out-Null
                Write-Host "  RBAC role removed for $AssignedUser." -ForegroundColor Green
                Write-StepResult "3/5" "Remove RBAC Role" $true "Removed '$RoleName' from $AssignedUser"
            }
            else {
                Write-Host "  No role assignment found (already clean)." -ForegroundColor Gray
                Write-StepResult "3/5" "Remove RBAC Role" $true "No role found (skipped)"
            }
        }
        else {
            Write-Host "  No assigned user. Skipping RBAC cleanup." -ForegroundColor Gray
            Write-StepResult "3/5" "Remove RBAC Role" $true "No user to remove role from (skipped)"
        }
    }
}
catch {
    Write-StepResult "3/5" "Remove RBAC Role" $false $_.Exception.Message
    Write-Host "  WARNING: Failed to remove RBAC role. Continuing..." -ForegroundColor Yellow
}

# ============================================================================
# STEP 3: Remove Session Host from Host Pool
# ============================================================================

Write-StepHeader "4/5" "Remove Session Host from Host Pool"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Remove session host from host pool '$HostPoolName'")) {
        if ($SessionHost) {
            # Extract the session host name (format: HostPoolName/FQDN)
            $SessionHostFullName = $SessionHost.Name
            # The Name property is like "HostPoolName/vm.domain.com", we need just the FQDN part
            $SessionHostFQDN = ($SessionHostFullName -split '/')[-1]

            Write-Host "  Removing session host '$SessionHostFQDN' from host pool..." -ForegroundColor Gray
            Remove-AzWvdSessionHost `
                -ResourceGroupName $HostPoolRG `
                -HostPoolName $HostPoolName `
                -Name $SessionHostFQDN `
                -Force `
                -ErrorAction Stop | Out-Null

            Write-Host "  Session host removed from host pool." -ForegroundColor Green
            Write-StepResult "4/5" "Remove from Host Pool" $true "Deregistered from $HostPoolName"
        }
        else {
            Write-Host "  Session host not in host pool. Skipping." -ForegroundColor Gray
            Write-StepResult "4/5" "Remove from Host Pool" $true "Not in host pool (skipped)"
        }
    }
}
catch {
    Write-StepResult "4/5" "Remove from Host Pool" $false $_.Exception.Message
    Write-Host "  WARNING: Failed to remove session host. Continuing..." -ForegroundColor Yellow
}

# ============================================================================
# STEP 5: Delete VM + Associated Resources (NIC, OS Disk)
# ============================================================================

Write-StepHeader "5/5" "Delete VM and Associated Resources"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Delete VM, NIC ($NICName), and OS Disk ($OSDiskName)")) {

        # 4a. Delete the VM
        Write-Host "  Deleting VM '$VMName'... (this may take a few minutes)" -ForegroundColor Yellow
        Remove-AzVM `
            -ResourceGroupName $ResourceGroup `
            -Name $VMName `
            -Force `
            -ErrorAction Stop | Out-Null
        Write-Host "  VM '$VMName' deleted." -ForegroundColor Green

        # 4b. Delete the NIC
        Write-Host "  Deleting NIC '$NICName'..." -ForegroundColor Gray
        $NICExists = Get-AzNetworkInterface -ResourceGroupName $ResourceGroup -Name $NICName -ErrorAction SilentlyContinue
        if ($NICExists) {
            Remove-AzNetworkInterface `
                -ResourceGroupName $ResourceGroup `
                -Name $NICName `
                -Force `
                -ErrorAction Stop | Out-Null
            Write-Host "  NIC '$NICName' deleted." -ForegroundColor Green
        }
        else {
            Write-Host "  NIC '$NICName' not found (may have been auto-deleted)." -ForegroundColor Gray
        }

        # 4c. Delete the OS Disk
        Write-Host "  Deleting OS Disk '$OSDiskName'..." -ForegroundColor Gray
        $DiskExists = Get-AzDisk -ResourceGroupName $ResourceGroup -DiskName $OSDiskName -ErrorAction SilentlyContinue
        if ($DiskExists) {
            Remove-AzDisk `
                -ResourceGroupName $ResourceGroup `
                -DiskName $OSDiskName `
                -Force `
                -ErrorAction Stop | Out-Null
            Write-Host "  OS Disk '$OSDiskName' deleted." -ForegroundColor Green
        }
        else {
            Write-Host "  OS Disk $OSDiskName not found (may have been auto-deleted)." -ForegroundColor Gray
        }

        Write-StepResult "5/5" "Delete VM + Resources" $true "VM, NIC, OS Disk deleted"
    }
}
catch {
    Write-StepResult "5/5" "Delete VM + Resources" $false $_.Exception.Message
    Write-Host "  ERROR: Failed to delete VM or associated resources." -ForegroundColor Red
}

# ============================================================================
# SUMMARY REPORT
# ============================================================================

Write-SummaryReport

if ($Config.Logging.EnableTranscript -and -not $WhatIfPreference) {
    Stop-Transcript
    Write-Host ""
    Write-Host "  [LOG] Full log saved to: $LogFile" -ForegroundColor Gray
}
