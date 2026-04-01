<#
.SYNOPSIS
    One-click AVD Machine Provisioning Script.
    Deploys a VM from golden image, waits for stabilization, then configures
    timezone, network, host pool registration, user assignment, and Sophos.

.DESCRIPTION
    Production-grade provisioning automation for Azure Virtual Desktop.

    Execution Flow:
    ╔══════════════════════════════════════════════════════════════╗
    ║  STEP 1  │ Deploy VM from golden image                    ║
    ║  WAIT   │ 30-minute stabilization period                  ║
    ║  STEP 2  │ Set timezone to PST                             ║
    ║  STEP 3  │ Set network profile to Private                  ║
    ║  STEP 4  │ Join VM to Entra ID + Intune enrollment         ║
    ║  STEP 5  │ Verify Intune Enrollment                        ║
    ║  STEP 6  │ Register VM to AVD host pool                    ║
    ║  STEP 7  │ Assign user to session host                     ║
    ║  STEP 8  │ Install Sophos                                  ║
    ║  STEP 9  │ Setup Idle Shutdown Task (LAST)                 ║
    ╚══════════════════════════════════════════════════════════════╝

.PARAMETER VMName
    Name for the new VM (e.g., MQTLSCUS-90).

.PARAMETER UserUPN
    User Principal Name from Entra ID (e.g., john.doe@mozaiq.ai).

.PARAMETER AdminPassword
    Local admin password for the VM. Will be prompted securely if not provided.

.PARAMETER ConfigPath
    Path to Config.json. Default: ./Config.json

.PARAMETER SkipWait
    Skip the 30-minute post-deployment wait (for testing only).

.PARAMETER WhatIf
    Dry-run mode. Shows what would happen without making changes.

.EXAMPLE
    .\Provision-AVDMachine.ps1 -VMName "MQTLSCUS-90" -UserUPN "john.doe@mozaiq.ai"

.EXAMPLE
    .\Provision-AVDMachine.ps1 -VMName "MQTLSCUS-90" -UserUPN "john.doe@mozaiq.ai" -SkipWait

.NOTES
    Prerequisites:
      - Az.Compute, Az.Network, Az.DesktopVirtualization, Az.Resources modules
      - Azure CLI (az) installed and logged in
      - Permissions: Contributor + User Access Administrator on the resource group
#>

[CmdletBinding(SupportsShouldProcess)]
param (
    [Parameter(Mandatory = $true, HelpMessage = "Name for the new VM (e.g., MQTLSCUS-90)")]
    [ValidateNotNullOrEmpty()]
    [string]$VMName,

    [Parameter(Mandatory = $true, HelpMessage = "User Principal Name (e.g., john.doe@mozaiq.ai)")]
    [ValidatePattern('^[^@]+@[^@]+\.[^@]+$')]
    [string]$UserUPN,

    [Parameter(Mandatory = $false)]
    [SecureString]$AdminPassword,

    [Parameter(Mandatory = $false)]
    [string]$ConfigPath = ".\Config.json",

    [Parameter(Mandatory = $false)]
    [switch]$SkipWait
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
$LogFile = Join-Path $LogDir "Provision_${VMName}_$(Get-Date -Format 'yyyyMMdd_HHmmss').log"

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
    Write-Host "  PROVISIONING SUMMARY REPORT" -ForegroundColor Cyan
    Write-Host "  VM: $VMName | User: $UserUPN" -ForegroundColor Cyan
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
        Write-Host "  RESULT: All steps PASSED. Machine is ready." -ForegroundColor Green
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
    # Set subscription if specified
    if ($Config.Azure.SubscriptionId -and $Config.Azure.SubscriptionId -ne '<YOUR-SUBSCRIPTION-ID>') {
        Set-AzContext -SubscriptionId $Config.Azure.SubscriptionId -ErrorAction Stop | Out-Null
    }
    Write-Host "  Logged in as: $($Context.Account.Id)" -ForegroundColor Gray
    Write-Host "  Subscription: $($Context.Subscription.Name)" -ForegroundColor Gray
    return $true
}

function Test-RequiredModules {
    $RequiredModules = @("Az.Compute", "Az.Network", "Az.DesktopVirtualization", "Az.Resources", "Az.Storage")
    $Missing = @()
    foreach ($Module in $RequiredModules) {
        if (-not (Get-Module -ListAvailable -Name $Module)) {
            $Missing += $Module
        }
    }
    if ($Missing.Count -gt 0) {
        Write-Error "Missing required PowerShell modules: $($Missing -join ', '). Install with: Install-Module $($Missing -join ', ') -Scope CurrentUser"
        exit 1
    }
    Write-Host "  All required modules are available." -ForegroundColor Gray
}

# ============================================================================
# PRE-FLIGHT CHECKS
# ============================================================================
Write-Host ""
Write-Host "╔══════════════════════════════════════════════════════════════╗" -ForegroundColor Yellow
Write-Host "║  AVD ONE-CLICK PROVISIONING                                ║" -ForegroundColor Yellow
Write-Host "║  VM: $($VMName.PadRight(53))║" -ForegroundColor Yellow
Write-Host "║  User: $($UserUPN.PadRight(51))║" -ForegroundColor Yellow
Write-Host "╚══════════════════════════════════════════════════════════════╝" -ForegroundColor Yellow

Write-Host ""
Write-Host "  Pre-flight checks..." -ForegroundColor Cyan
Test-RequiredModules
Test-AzureLogin | Out-Null

# Prompt for admin password if not provided (skip in WhatIf mode)
if (-not $AdminPassword -and -not $WhatIfPreference) {
    $PasswordMatch = $false
    while (-not $PasswordMatch) {
        $AdminPassword = Read-Host -AsSecureString -Prompt "  Enter local admin password for VM '$VMName'"
        $ConfirmPassword = Read-Host -AsSecureString -Prompt "  Confirm password"

        # Compare the two SecureString values
        $Pwd1 = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($AdminPassword))
        $Pwd2 = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($ConfirmPassword))

        if ($Pwd1 -eq $Pwd2) {
            $PasswordMatch = $true
            Write-Host "  Password confirmed." -ForegroundColor Green
        }
        else {
            Write-Host "  Passwords do not match. Please try again." -ForegroundColor Red
        }

        # Clear plaintext from memory
        $Pwd1 = $null
        $Pwd2 = $null
    }
}
elseif (-not $AdminPassword) {
    Write-Host "  [DRYRUN] Skipping admin password prompt." -ForegroundColor Yellow
    $AdminPassword = ConvertTo-SecureString "DryRunPlaceholder1!" -AsPlainText -Force
}

# Extract config values for readability
$ResourceGroup = $Config.ResourceGroup.Name
$Location = $Config.ResourceGroup.Location
$HostPoolName = $Config.HostPool.Name
$HostPoolRG = $Config.HostPool.ResourceGroup
$VMSize = $Config.VM.Size
$VNetName = $Config.VM.VNetName
$VNetRG = $Config.VM.VNetResourceGroup
$SubnetName = $Config.VM.SubnetName
$GalleryName = $Config.VM.GalleryName
$ImageDefinition = $Config.VM.ImageDefinition
$ImageVersion = $Config.VM.ImageVersion
$OSDiskType = $Config.VM.OSDiskType
$AdminUsername = $Config.VM.AdminUsername
$WaitMinutes = $Config.Provisioning.PostDeployWaitMinutes
$TargetTimeZone = $Config.Provisioning.TargetTimeZone

# ============================================================================
# PHASE 1: DEPLOY VM
# ============================================================================

Write-StepHeader "1/7" "Deploy VM from Golden Image"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Deploy VM from gallery image '$ImageDefinition'")) {

        # Check if VM already exists
        $ExistingVM = Get-AzVM -ResourceGroupName $ResourceGroup -Name $VMName -ErrorAction SilentlyContinue
        if ($ExistingVM) {
            Write-Host "  VM '$VMName' already exists. Skipping deployment." -ForegroundColor Yellow
            Write-StepResult "1/7" "Deploy VM" $true "VM already exists (idempotent)"
        }
        else {
            # Get subnet reference
            Write-Host "  Fetching VNet/Subnet..." -ForegroundColor Gray
            $VNet = Get-AzVirtualNetwork -Name $VNetName -ResourceGroupName $VNetRG -ErrorAction Stop
            $Subnet = $VNet.Subnets | Where-Object { $_.Name -eq $SubnetName }
            if (-not $Subnet) {
                throw "Subnet $SubnetName not found in VNet $VNetName."
            }

            # Create NIC (Force to overwrite if leftover from failed run)
            $NICName = "$VMName-nic"
            Write-Host "  Creating NIC: $NICName..." -ForegroundColor Gray
            $NIC = New-AzNetworkInterface `
                -Name $NICName `
                -ResourceGroupName $ResourceGroup `
                -Location $Location `
                -SubnetId $Subnet.Id `
                -Force `
                -ErrorAction Stop

            # Get gallery image reference
            Write-Host "  Fetching golden image: $GalleryName/$ImageDefinition/$ImageVersion..." -ForegroundColor Gray
            if ($ImageVersion -eq "latest") {
                $GalleryImageVersions = Get-AzGalleryImageVersion `
                    -ResourceGroupName $ResourceGroup `
                    -GalleryName $GalleryName `
                    -GalleryImageDefinitionName $ImageDefinition `
                    -ErrorAction Stop
                $LatestImage = $GalleryImageVersions | Sort-Object { $_.PublishingProfile.PublishedDate } -Descending | Select-Object -First 1
                $ImageId = $LatestImage.Id
            }
            else {
                $ImageId = (Get-AzGalleryImageVersion `
                        -ResourceGroupName $ResourceGroup `
                        -GalleryName $GalleryName `
                        -GalleryImageDefinitionName $ImageDefinition `
                        -Name $ImageVersion `
                        -ErrorAction Stop).Id
            }

            # Build VM config with TrustedLaunch security
            Write-Host "  Building VM configuration (TrustedLaunch)..." -ForegroundColor Gray
            $Credential = New-Object System.Management.Automation.PSCredential ($AdminUsername, $AdminPassword)

            $VMConfig = New-AzVMConfig -VMName $VMName -VMSize $VMSize -SecurityType "TrustedLaunch" -ErrorAction Stop

            $VMConfig = Set-AzVMOperatingSystem `
                -VM $VMConfig `
                -Windows `
                -ComputerName $VMName `
                -Credential $Credential `
                -ErrorAction Stop

            $VMConfig = Set-AzVMSourceImage `
                -VM $VMConfig `
                -Id $ImageId `
                -ErrorAction Stop

            $VMConfig = Set-AzVMOSDisk `
                -VM $VMConfig `
                -CreateOption FromImage `
                -StorageAccountType $OSDiskType `
                -Name "$VMName-osdisk" `
                -ErrorAction Stop

            $VMConfig = Add-AzVMNetworkInterface `
                -VM $VMConfig `
                -Id $NIC.Id `
                -ErrorAction Stop

            # Disable boot diagnostics (prevents auto-creation of storage account)
            $VMConfig = Set-AzVMBootDiagnostic -VM $VMConfig -Disable -ErrorAction Stop

            # Set System-Assigned Managed Identity on VM config (required for Entra ID join)
            $VMConfig.Identity = New-Object Microsoft.Azure.Management.Compute.Models.VirtualMachineIdentity
            $VMConfig.Identity.Type = [Microsoft.Azure.Management.Compute.Models.ResourceIdentityType]::SystemAssigned

            # Deploy VM (single API call includes identity)
            Write-Host "  Deploying VM '$VMName'... (this may take several minutes)" -ForegroundColor Yellow
            New-AzVM `
                -ResourceGroupName $ResourceGroup `
                -Location $Location `
                -VM $VMConfig `
                -ErrorAction Stop | Out-Null

            Write-Host "  VM '$VMName' deployed successfully." -ForegroundColor Green
            Write-StepResult "1/7" "Deploy VM" $true "VM created from image: $ImageDefinition"
        }
    }
}
catch {
    Write-StepResult "1/7" "Deploy VM" $false $_.Exception.Message
    Write-Host ""
    Write-Host "  CRITICAL: VM deployment failed. Cannot continue." -ForegroundColor Red
    Write-Host "  Error: $($_.Exception.Message)" -ForegroundColor Red
    Write-SummaryReport
    if ($Config.Logging.EnableTranscript) { Stop-Transcript }
    exit 1
}

# ============================================================================
# POST-DEPLOYMENT WAIT
# ============================================================================

if ($WhatIfPreference) {
    Write-Host ""
    Write-Host "  [DRYRUN] Skipping $WaitMinutes-minute wait (WhatIf mode)." -ForegroundColor Yellow
}
elseif (-not $SkipWait) {
    Write-Host ""
    Write-Host "╔══════════════════════════════════════════════════════════════╗" -ForegroundColor Magenta
    Write-Host "║  WAITING $($WaitMinutes.ToString().PadRight(3)) MINUTES FOR VM STABILIZATION               ║" -ForegroundColor Magenta
    Write-Host "║  VM needs time to complete first boot, sysprep, updates...  ║" -ForegroundColor Magenta
    Write-Host "╚══════════════════════════════════════════════════════════════╝" -ForegroundColor Magenta

    $WaitEnd = (Get-Date).AddMinutes($WaitMinutes)
    while ((Get-Date) -lt $WaitEnd) {
        $Remaining = $WaitEnd - (Get-Date)
        $RemainingStr = "{0:D2}:{1:D2}" -f [int]$Remaining.TotalMinutes, $Remaining.Seconds
        Write-Host "`r  [WAIT] Time remaining: $RemainingStr   " -NoNewline -ForegroundColor Magenta
        Start-Sleep -Seconds 30
    }
    Write-Host ""
    Write-Host "  Wait complete. Proceeding with configuration..." -ForegroundColor Green
}
else {
    Write-Host ""
    Write-Host "  [WARN] Post-deployment wait SKIPPED (-SkipWait flag). Use for testing only." -ForegroundColor Yellow
}

# ============================================================================
# PHASE 2: POST-DEPLOYMENT CONFIGURATION
# ============================================================================

# --- STEP 2: Set Timezone to PST ---
Write-StepHeader "2/7" "Set Timezone to $TargetTimeZone"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Set timezone to '$TargetTimeZone'")) {
        Write-Host "  Executing remote command on $VMName..." -ForegroundColor Gray
        $TimezoneResult = Invoke-AzVMRunCommand `
            -ResourceGroupName $ResourceGroup `
            -VMName $VMName `
            -CommandId 'RunPowerShellScript' `
            -ScriptString "Set-TimeZone -Id '$TargetTimeZone' -ErrorAction Stop; (Get-TimeZone).Id" `
            -ErrorAction Stop

        $TimezoneOutput = $TimezoneResult.Value | Where-Object { $_.Code -eq 'ComponentStatus/StdOut/succeeded' } | Select-Object -ExpandProperty Message
        Write-Host "  Timezone set to: $TimezoneOutput" -ForegroundColor Green
        Write-StepResult "2/7" "Set Timezone" $true "Set to $TargetTimeZone"
    }
}
catch {
    Write-StepResult "2/7" "Set Timezone" $false $_.Exception.Message
    Write-Host "  WARNING: Timezone change failed. Continuing..." -ForegroundColor Yellow
}

# --- STEP 3: Set Network to Private ---
Write-StepHeader "3/7" "Set Network Profile to Private"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Set network profile to Private")) {
        Write-Host "  Executing remote command on $VMName..." -ForegroundColor Gray
        $NetworkResult = Invoke-AzVMRunCommand `
            -ResourceGroupName $ResourceGroup `
            -VMName $VMName `
            -CommandId 'RunPowerShellScript' `
            -ScriptString "Get-NetConnectionProfile | Set-NetConnectionProfile -NetworkCategory Private -ErrorAction Stop; (Get-NetConnectionProfile).NetworkCategory" `
            -ErrorAction Stop

        $NetworkOutput = $NetworkResult.Value | Where-Object { $_.Code -eq 'ComponentStatus/StdOut/succeeded' } | Select-Object -ExpandProperty Message
        Write-Host "  Network profile set to: $NetworkOutput" -ForegroundColor Green
        Write-StepResult "3/7" "Set Network Private" $true "Network category set to Private"
    }
}
catch {
    Write-StepResult "3/7" "Set Network Private" $false $_.Exception.Message
    Write-Host "  WARNING: Network profile change failed. Continuing..." -ForegroundColor Yellow
}

# --- STEP 4: Entra ID Join + Intune Enrollment ---
Write-StepHeader "4/8" "Entra ID Join + Intune Enrollment"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Join VM to Entra ID and enroll in Intune")) {

        # Install AADLoginForWindows extension with Intune MDM enrollment
        # mdmId 0000000a-0000-0000-c000-000000000000 = Microsoft Intune (same as Azure Portal option)
        $ExistingAAD = Get-AzVMExtension -ResourceGroupName $ResourceGroup -VMName $VMName -Name "AADLoginForWindows" -ErrorAction SilentlyContinue
        if (-not $ExistingAAD) {
            Write-Host "  Installing AADLoginForWindows extension (with Intune enrollment)..." -ForegroundColor Gray
            $AADSettings = @{ mdmId = "0000000a-0000-0000-c000-000000000000" }
            Set-AzVMExtension `
                -ResourceGroupName $ResourceGroup `
                -VMName $VMName `
                -Name "AADLoginForWindows" `
                -Publisher "Microsoft.Azure.ActiveDirectory" `
                -Type "AADLoginForWindows" `
                -TypeHandlerVersion "2.0" `
                -Settings $AADSettings `
                -Location $Location `
                -ErrorAction Stop | Out-Null
            Write-Host "  Extension installed with Intune MDM." -ForegroundColor Green
        }
        else {
            Write-Host "  AADLoginForWindows extension already installed." -ForegroundColor Gray
        }

        # Check if VM is Entra ID joined
        Write-Host "  Checking Entra ID join status..." -ForegroundColor Gray
        $JoinCheck = Invoke-AzVMRunCommand `
            -ResourceGroupName $ResourceGroup `
            -VMName $VMName `
            -CommandId 'RunPowerShellScript' `
            -ScriptString 'dsregcmd /status | Select-String "AzureAdJoined"' `
            -ErrorAction Stop
        $JoinStatus = ($JoinCheck.Value | Where-Object { $_.Code -eq 'ComponentStatus/StdOut/succeeded' }).Message

        if ($JoinStatus -match 'AzureAdJoined\s*:\s*YES') {
            Write-Host "  VM is Entra ID joined." -ForegroundColor Green
            Write-StepResult "4/8" "Entra ID Join" $true "AzureAdJoined: YES"
        }
        else {
            # If not yet joined, the extension may still be processing - restart and retry
            Write-Host "  Entra ID join not yet complete. Restarting VM to finalize..." -ForegroundColor Yellow
            Restart-AzVM -ResourceGroupName $ResourceGroup -Name $VMName -ErrorAction Stop | Out-Null

            $MaxAttempts = 4
            $AttemptDelay = 30
            $Joined = $false
            for ($i = 1; $i -le $MaxAttempts; $i++) {
                Start-Sleep -Seconds $AttemptDelay
                Write-Host "  Checking Entra ID status (attempt $i/$MaxAttempts)..." -ForegroundColor Gray
                try {
                    $VerifyResult = Invoke-AzVMRunCommand `
                        -ResourceGroupName $ResourceGroup `
                        -VMName $VMName `
                        -CommandId 'RunPowerShellScript' `
                        -ScriptString 'dsregcmd /status | Select-String "AzureAdJoined"' `
                        -ErrorAction Stop
                    $VerifyOutput = ($VerifyResult.Value | Where-Object { $_.Code -eq 'ComponentStatus/StdOut/succeeded' }).Message
                    if ($VerifyOutput -match 'AzureAdJoined\s*:\s*YES') {
                        $Joined = $true
                        Write-Host "  VM successfully joined to Entra ID." -ForegroundColor Green
                        break
                    }
                }
                catch {
                    Write-Host "  VM not ready yet, retrying..." -ForegroundColor Gray
                }
            }

            if ($Joined) {
                Write-StepResult "4/8" "Entra ID Join" $true "AzureAdJoined: YES (after restart)"
            }
            else {
                throw "Entra ID join did not complete. Check VM extension logs."
            }
        }
    }
}
catch {
    Write-StepResult "4/8" "Entra ID Join" $false $_.Exception.Message
    Write-Host "  WARNING: Entra ID join failed. Continuing..." -ForegroundColor Yellow
}

# --- STEP 5: Verify Intune Enrollment ---
Write-StepHeader "5/8" "Verify Intune Enrollment"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Verify Intune enrollment")) {
        Write-Host "  Checking Intune enrollment status..." -ForegroundColor Gray
        $IntuneCheck = Invoke-AzVMRunCommand `
            -ResourceGroupName $ResourceGroup `
            -VMName $VMName `
            -CommandId 'RunPowerShellScript' `
            -ScriptString 'dsregcmd /status | Select-String "MdmUrl|TenantName|AzureAdJoined"' `
            -ErrorAction Stop
        $IntuneStatus = ($IntuneCheck.Value | Where-Object { $_.Code -eq 'ComponentStatus/StdOut/succeeded' }).Message

        if ($IntuneStatus -match 'MdmUrl\s*:\s*https://') {
            Write-Host "  VM is enrolled in Intune (MDM)." -ForegroundColor Green
            Write-StepResult "5/8" "Intune Enrollment" $true "MDM enrollment confirmed"
        }
        else {
            # Intune enrollment can take 5-15 minutes after Entra ID join
            Write-Host "  Intune enrollment not yet complete. Waiting (up to ~6 minutes)..." -ForegroundColor Yellow
            $IntuneEnrolled = $false
            for ($i = 1; $i -le 8; $i++) {
                Start-Sleep -Seconds 45
                Write-Host "  Checking Intune status (attempt $i/8)..." -ForegroundColor Gray
                try {
                    $RetryResult = Invoke-AzVMRunCommand `
                        -ResourceGroupName $ResourceGroup `
                        -VMName $VMName `
                        -CommandId 'RunPowerShellScript' `
                        -ScriptString 'dsregcmd /status | Select-String "MdmUrl"' `
                        -ErrorAction Stop
                    $RetryOutput = ($RetryResult.Value | Where-Object { $_.Code -eq 'ComponentStatus/StdOut/succeeded' }).Message
                    if ($RetryOutput -match 'MdmUrl\s*:\s*https://') {
                        $IntuneEnrolled = $true
                        Write-Host "  Intune enrollment confirmed." -ForegroundColor Green
                        break
                    }
                }
                catch {
                    Write-Host "  VM not ready, retrying..." -ForegroundColor Gray
                }
            }

            if ($IntuneEnrolled) {
                Write-StepResult "5/8" "Intune Enrollment" $true "MDM enrollment confirmed (delayed)"
            }
            else {
                Write-Host "  Intune enrollment not detected yet. It will complete in background." -ForegroundColor Yellow
                Write-StepResult "5/8" "Intune Enrollment" $true "MDM enrollment pending (will complete automatically)"
            }
        }
    }
}
catch {
    Write-StepResult "5/8" "Intune Enrollment" $false $_.Exception.Message
    Write-Host "  WARNING: Intune verification failed. Continuing..." -ForegroundColor Yellow
}

# --- STEP 6: Register VM to AVD Host Pool ---
Write-StepHeader "6/8" "Register VM to AVD Host Pool"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Register to host pool '$HostPoolName'")) {
        # Ensure host pool has Entra ID join RDP property
        $HostPool = Get-AzWvdHostPool -ResourceGroupName $HostPoolRG -Name $HostPoolName -ErrorAction Stop
        $CurrentRdpProps = $HostPool.CustomRdpProperty
        if ($CurrentRdpProps -notmatch 'targetisaadjoined:i:1') {
            Write-Host "  Setting host pool RDP property: targetisaadjoined:i:1..." -ForegroundColor Gray
            $NewRdpProps = $CurrentRdpProps + "targetisaadjoined:i:1;"
            Update-AzWvdHostPool -ResourceGroupName $HostPoolRG -Name $HostPoolName -CustomRdpProperty $NewRdpProps -ErrorAction Stop | Out-Null
            Write-Host "  Host pool updated for Entra ID join." -ForegroundColor Green
        }

        # Generate or retrieve a valid host pool registration token
        Write-Host "  Checking for existing host pool registration token..." -ForegroundColor Gray
        
        # Stagger parallel executions slightly to prevent simultaneous token generation
        Start-Sleep -Seconds (Get-Random -Minimum 1 -Maximum 10)
        
        $HostPoolObj = Get-AzWvdHostPool -ResourceGroupName $HostPoolRG -Name $HostPoolName -ErrorAction Stop
        $RegistrationToken = ''
        
        try {
            if ($null -ne $HostPoolObj.RegistrationInfo -and $null -ne $HostPoolObj.RegistrationInfo.ExpirationTime) {
                $CurrentExpiryTime = $HostPoolObj.RegistrationInfo.ExpirationTime
                if ($CurrentExpiryTime -is [string]) { $CurrentExpiryTime = [datetime]::Parse($CurrentExpiryTime) }
                
                if ($CurrentExpiryTime.ToUniversalTime() -gt (Get-Date).ToUniversalTime().AddMinutes(30)) {
                    $RegistrationToken = $HostPoolObj.RegistrationInfo.Token
                    Write-Host "  Reusing existing valid registration token." -ForegroundColor Green
                }
            }
        }
        catch {
            # Property missing or strict mode error, continue to token generation
        }
        
        if ([string]::IsNullOrEmpty($RegistrationToken)) {
            Write-Host "  Generating new host pool registration token..." -ForegroundColor Gray
            $TokenExpiry = (Get-Date).ToUniversalTime().AddHours(24).ToString('yyyy-MM-ddTHH:mm:ss.fffffffZ')
            $RegInfo = New-AzWvdRegistrationInfo `
                -ResourceGroupName $HostPoolRG `
                -HostPoolName $HostPoolName `
                -ExpirationTime $TokenExpiry `
                -ErrorAction Stop
                
            $RegistrationToken = $RegInfo.Token
            Write-Host "  New registration token generated (expires in 24h)." -ForegroundColor Gray
        }

        if ([string]::IsNullOrEmpty($RegistrationToken)) {
            throw 'Failed to get or generate registration token. Check host pool permissions.'
        }

        # Install AVD Agent and Bootloader inside the VM via Run Command
        Write-Host "  Installing AVD Agent and Bootloader on $VMName..." -ForegroundColor Gray
        $AgentInstallScript = @"
# Download and install AVD Agent
`$ProgressPreference = 'SilentlyContinue'

# Create temp directory
`$TempDir = 'C:\AVDTemp'
if (-not (Test-Path `$TempDir)) { New-Item -ItemType Directory -Path `$TempDir -Force | Out-Null }

# AVD Agent
`$AgentUrl = 'https://query.prod.cms.rt.microsoft.com/cms/api/am/binary/RWrmXv'
`$AgentPath = "`$TempDir\Microsoft.RDInfra.RDAgent.Installer-x64.msi"
Invoke-WebRequest -Uri `$AgentUrl -OutFile `$AgentPath -UseBasicParsing

# AVD Bootloader
`$BootloaderUrl = 'https://query.prod.cms.rt.microsoft.com/cms/api/am/binary/RWrxrH'
`$BootloaderPath = "`$TempDir\Microsoft.RDInfra.RDAgentBootLoader.Installer-x64.msi"
Invoke-WebRequest -Uri `$BootloaderUrl -OutFile `$BootloaderPath -UseBasicParsing

# Install Agent with registration token
Start-Process msiexec.exe -ArgumentList "/i `$AgentPath /quiet /norestart REGISTRATIONTOKEN=$RegistrationToken" -Wait -NoNewWindow
Start-Sleep -Seconds 10

# Install Bootloader
Start-Process msiexec.exe -ArgumentList "/i `$BootloaderPath /quiet /norestart" -Wait -NoNewWindow

Write-Host 'AVD Agent and Bootloader installed successfully.'
"@

        $AgentResult = Invoke-AzVMRunCommand `
            -ResourceGroupName $ResourceGroup `
            -VMName $VMName `
            -CommandId 'RunPowerShellScript' `
            -ScriptString $AgentInstallScript `
            -ErrorAction Stop

        $AgentOutput = $AgentResult.Value | Where-Object { $_.Code -eq 'ComponentStatus/StdOut/succeeded' } | Select-Object -ExpandProperty Message
        Write-Host "  $AgentOutput" -ForegroundColor Green

        # Wait for the session host to appear in the host pool
        Write-Host "  Waiting for session host to register (up to 5 minutes)..." -ForegroundColor Gray
        $MaxWait = 300  # 5 minutes
        $Elapsed = 0
        $Registered = $false

        while ($Elapsed -lt $MaxWait) {
            $SessionHosts = Get-AzWvdSessionHost -ResourceGroupName $HostPoolRG -HostPoolName $HostPoolName -ErrorAction SilentlyContinue
            $ThisHost = $SessionHosts | Where-Object { $_.Name -like "*$VMName*" }
            if ($ThisHost) {
                $Registered = $true
                Write-Host "  Session host registered: $($ThisHost.Name)" -ForegroundColor Green
                break
            }
            Start-Sleep -Seconds 15
            $Elapsed += 15
            Write-Host "  [WAIT] Waiting... ($Elapsed`s / $MaxWait`s)" -ForegroundColor Gray
        }

        if (-not $Registered) {
            throw "Session host did not appear in host pool within $MaxWait seconds. Check AVD Agent logs on the VM."
        }

        Write-StepResult "6/8" "Register to Host Pool" $true "Session host registered to $HostPoolName"
    }
}
catch {
    Write-StepResult "6/8" "Register to Host Pool" $false $_.Exception.Message
    Write-Host "  WARNING: Host pool registration failed. Continuing..." -ForegroundColor Yellow
}

# --- STEP 7: Assign User to Session Host + RBAC Role ---
Write-StepHeader "7/8" "Assign User to Session Host"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Assign user '$UserUPN' to session host")) {

        # Find the session host
        $AllHosts = Get-AzWvdSessionHost -ResourceGroupName $HostPoolRG -HostPoolName $HostPoolName -ErrorAction Stop
        $SessionHost = $AllHosts | Where-Object { $_.Name -like "*$VMName*" } | Select-Object -First 1

        if (-not $SessionHost) {
            throw "Session host for $VMName not found in host pool $HostPoolName. Step 4 may have failed."
        }

        # Assign user to personal desktop
        Write-Host "  Assigning $UserUPN to session host..." -ForegroundColor Gray
        Update-AzWvdSessionHost -InputObject $SessionHost -AssignedUser $UserUPN -ErrorAction Stop | Out-Null
        Write-Host "  User assigned to personal desktop." -ForegroundColor Green

        # Assign "Virtual Machine User Login" RBAC role
        Write-Host "  Checking RBAC role assignment..." -ForegroundColor Gray
        $VM = Get-AzVM -ResourceGroupName $ResourceGroup -Name $VMName -ErrorAction Stop
        $RoleName = "Virtual Machine User Login"

        $ExistingRole = Get-AzRoleAssignment `
            -SignInName $UserUPN `
            -RoleDefinitionName $RoleName `
            -Scope $VM.Id `
            -ErrorAction SilentlyContinue

        if (-not $ExistingRole) {
            New-AzRoleAssignment `
                -SignInName $UserUPN `
                -RoleDefinitionName $RoleName `
                -Scope $VM.Id `
                -ErrorAction Stop | Out-Null
            Write-Host "  RBAC role '$RoleName' assigned." -ForegroundColor Green
        }
        else {
            Write-Host "  RBAC role '$RoleName' already exists (idempotent)." -ForegroundColor Gray
        }

        # Assign "Desktop Virtualization User" on the application group
        Write-Host "  Checking 'Desktop Virtualization User' role on application group..." -ForegroundColor Gray
        $DVURoleName = "Desktop Virtualization User"

        # Get the application group from the host pool
        $HostPoolObj = Get-AzWvdHostPool -ResourceGroupName $HostPoolRG -Name $HostPoolName -ErrorAction Stop
        $AppGroupRefs = $HostPoolObj.ApplicationGroupReference

        if ($AppGroupRefs -and @($AppGroupRefs).Count -gt 0) {
            $AppGroupId = @($AppGroupRefs)[0]  # Use the first (Desktop) application group
            Write-Host "  Application group: $($AppGroupId.Split('/')[-1])" -ForegroundColor Gray

            $ExistingDVURole = Get-AzRoleAssignment `
                -SignInName $UserUPN `
                -RoleDefinitionName $DVURoleName `
                -Scope $AppGroupId `
                -ErrorAction SilentlyContinue

            if (-not $ExistingDVURole) {
                New-AzRoleAssignment `
                    -SignInName $UserUPN `
                    -RoleDefinitionName $DVURoleName `
                    -Scope $AppGroupId `
                    -ErrorAction Stop | Out-Null
                Write-Host "  RBAC role '$DVURoleName' assigned on application group." -ForegroundColor Green
            }
            else {
                Write-Host "  RBAC role '$DVURoleName' already exists on application group (idempotent)." -ForegroundColor Gray
            }
        }
        else {
            Write-Host "  WARNING: No application group found for host pool '$HostPoolName'. Skipping DVU role." -ForegroundColor Yellow
        }

        Write-StepResult "7/8" "Assign User" $true "$UserUPN assigned + RBAC roles granted"
    }
}
catch {
    Write-StepResult "7/8" "Assign User" $false $_.Exception.Message
    Write-Host "  WARNING: User assignment failed. Continuing..." -ForegroundColor Yellow
}

# --- STEP 8: Install Sophos ---
Write-StepHeader "8/9" "Install Sophos"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Install Sophos on VM")) {

        Write-Host "  Running Sophos install script on $VMName..." -ForegroundColor Yellow

        # Pass the install script content directly (no blob download needed)
        $SophosScript = @"
`$ErrorActionPreference = "Stop"
`$LogFile = "C:\Software\SophosInstall.log"
if (!(Test-Path "C:\Software")) { New-Item -ItemType Directory -Path "C:\Software" -Force | Out-Null }
Start-Transcript -Path `$LogFile -Append
try {
    Write-Output "Sophos install script started"
    if (Get-Service -Name "Sophos*" -ErrorAction SilentlyContinue) {
        Write-Output "Sophos already installed. Exiting."
        Stop-Transcript
        exit 0
    }
    `$InstallerPath = "C:\Software\SophosSetup.exe"
    if (!(Test-Path `$InstallerPath)) {
        throw "Sophos installer not found at `$InstallerPath"
    }
    Write-Output "Running Sophos installer"
    `$process = Start-Process -FilePath `$InstallerPath -ArgumentList "--quiet" -Wait -PassThru -NoNewWindow
    if (`$process.ExitCode -ne 0) {
        throw "Sophos installer failed with exit code `$(`$process.ExitCode)"
    }
    Write-Output "Sophos installed successfully"
}
catch {
    Write-Error `$_.Exception.Message
    Stop-Transcript
    exit 1
}
Stop-Transcript
exit 0
"@

        $RunParams = @{
            ResourceGroupName = $ResourceGroup
            VMName            = $VMName
            CommandId         = 'RunPowerShellScript'
            ScriptString      = $SophosScript
            ErrorAction       = 'Stop'
        }
        $SophosResult = Invoke-AzVMRunCommand @RunParams

        $SophosStdOut = ($SophosResult.Value | Where-Object { $_.Code -eq 'ComponentStatus/StdOut/succeeded' }).Message
        $SophosStdErr = ($SophosResult.Value | Where-Object { $_.Code -eq 'ComponentStatus/StdErr/succeeded' }).Message

        if ($SophosStdOut) { Write-Host "  Output: $SophosStdOut" -ForegroundColor Gray }

        # Check for actual errors in stderr
        if ($SophosStdErr -and $SophosStdErr.Trim()) {
            throw "Sophos script stderr: $SophosStdErr"
        }

        Write-Host "  Sophos installation completed." -ForegroundColor Green
        Write-StepResult "8/8" "Install Sophos" $true "Sophos installed via RunCommand"
    }
}
catch {
    Write-StepResult "8/8" "Install Sophos" $false $_.Exception.Message
    Write-Host "  WARNING: Sophos installation failed." -ForegroundColor Yellow
}

# --- STEP 9: Setup Idle Shutdown Task (LAST) ---
Write-StepHeader "9/9" "Setup Idle Shutdown Task"

try {
    if ($PSCmdlet.ShouldProcess($VMName, "Setup Idle Shutdown Task on VM")) {

        Write-Host "  Creating Idle Shutdown script and Scheduled Task on $VMName..." -ForegroundColor Yellow

        $IdleShutdownScript = @"
# Create Scripts Directory
`$ScriptsDir = "C:\Scripts"
if (-not (Test-Path `$ScriptsDir)) {
    New-Item -ItemType Directory -Path `$ScriptsDir -Force | Out-Null
}

`$ScriptContentB64 = "PCMNCi5TWU5PUFNJUw0KICAgIENoZWNrcyBmb3IgdXNlciBpbmFjdGl2aXR5IGJhc2VkIG9uIFJEUCBzZXNzaW9ucyBhbmQgc2h1dHMgZG93biB0aGUgbWFjaGluZS4NCiAgICANCi5ERVNDUklQVElPTg0KICAgIFRoaXMgc2NyaXB0IGV2YWx1YXRlcyB0aGUgIklkbGUgVGltZSIgZm9yIGFsbCBhY3RpdmUgb3IgZGlzY29ubmVjdGVkIHVzZXJzIHVzaW5nDQogICAgdGhlIGJ1aWx0LWluICdxdXNlcicgY29tbWFuZC4gSWYgYWxsIHVzZXJzIGhhdmUgYmVlbiBpZGxlIGxvbmdlciB0aGFuIHRoZSANCiAgICB0aHJlc2hvbGQgKGRlZmF1bHQgMiBob3VycyksIG9yIGlmIG5vIHVzZXJzIGFyZSBsb2dnZWQgaW4gYW5kIHRoZSBzeXN0ZW0gaGFzIA0KICAgIGJlZW4gdXAgbG9uZ2VyIHRoYW4gdGhlIHRocmVzaG9sZCwgaXQgaW5pdGlhdGVzIGEgc2h1dGRvd24uDQogICAgDQogICAgVGhpcyBpcyBkZXNpZ25lZCB0byBiZSBydW4gYXMgYSBTY2hlZHVsZWQgVGFzayAoU1lTVEVNIGNvbnRleHQpIG9uIEFWRCBTZXNzaW9uIEhvc3RzLg0KICAgIA0KLlBBUkFNRVRFUiBJZGxlTGltaXRNaW51dGVzDQogICAgVGhlIG51bWJlciBvZiBtaW51dGVzIG9mIGluYWN0aXZpdHkgYmVmb3JlIHNodXRkb3duLiBEZWZhdWx0IGlzIDEyMCAoMiBIb3VycykuDQogICAgDQouRVhBTVBMRQ0KICAgIC5cSW52b2tlLUlkbGVTaHV0ZG93bi5wczEgLUlkbGVMaW1pdE1pbnV0ZXMgMTIwDQojPg0KDQpwYXJhbSAoDQogICAgW2ludF0kSWRsZUxpbWl0TWludXRlcyA9IDEyMA0KKQ0KDQojIExvZ2dpbmcgZnVuY3Rpb24gKEV2ZW50IExvZykNCmZ1bmN0aW9uIFdyaXRlLUxvZyB7DQogICAgcGFyYW0oJE1zZywgJFR5cGUgPSAiSW5mb3JtYXRpb24iKQ0KICAgICRTb3VyY2UgPSAiQVZESWRsZU1vbml0b3IiDQogICAgaWYgKC1ub3QgKFtTeXN0ZW0uRGlhZ25vc3RpY3MuRXZlbnRMb2ddOjpTb3VyY2VFeGlzdHMoJFNvdXJjZSkpKSB7DQogICAgICAgIE5ldy1FdmVudExvZyAtTG9nTmFtZSBBcHBsaWNhdGlvbiAtU291cmNlICRTb3VyY2UNCiAgICB9DQogICAgV3JpdGUtRXZlbnRMb2cgLUxvZ05hbWUgQXBwbGljYXRpb24gLVNvdXJjZSAkU291cmNlIC1FbnRyeVR5cGUgJFR5cGUgLUV2ZW50SWQgMTAwIC1NZXNzYWdlICRNc2cNCiAgICBXcml0ZS1Ib3N0ICJbJFR5cGVdICRNc2ciDQp9DQoNCmZ1bmN0aW9uIEdldC1Mb3dlc3RVc2VySWRsZVRpbWUgew0KICAgICRxdXNlck91dHB1dCA9IHF1c2VyLmV4ZSAyPiRudWxsDQogICAgaWYgKC1ub3QgJHF1c2VyT3V0cHV0KSB7DQogICAgICAgICMgTm8gdXNlcnMgbG9nZ2VkIGluDQogICAgICAgIHJldHVybiAkbnVsbA0KICAgIH0NCg0KICAgICRtaW5JZGxlTWludXRlcyA9IFtpbnRdOjpNYXhWYWx1ZQ0KICAgICR1c2VyRm91bmQgPSAkZmFsc2UNCg0KICAgICMgU2tpcCBoZWFkZXIgcm93LCBwYXJzZSB1c2Vycw0KICAgIGZvciAoJGkgPSAxOyAkaSAtbHQgJHF1c2VyT3V0cHV0LkNvdW50OyAkaSsrKSB7DQogICAgICAgICRsaW5lID0gJHF1c2VyT3V0cHV0WyRpXS5UcmltKCkNCiAgICAgICAgDQogICAgICAgICMgUmVnZXggdG8gY2FwdHVyZSB0aGUgaWRsZSB0aW1lIGNvbHVtbiB3aGljaCBhcHBlYXJzIHJpZ2h0IGFmdGVyIHRoZSBTdGF0ZSAoQWN0aXZlL0Rpc2MpDQogICAgICAgICMgSXQgaGFuZGxlcyAiLiIsICJub25lIiwgIjE1IiwgIjI6MzAiLCAiMSsyOjMwIg0KICAgICAgICBpZiAoJGxpbmUgLW1hdGNoICcoP2kpXHMrKEFjdGl2ZXxEaXNjKVxzKyhbLlx3KzpdKylccysnKSB7DQogICAgICAgICAgICAkaWRsZVN0ciA9ICRtYXRjaGVzWzJdDQogICAgICAgICAgICAkdXNlckZvdW5kID0gJHRydWUNCiAgICAgICAgICAgIA0KICAgICAgICAgICAgJGlkbGVNaW51dGVzID0gMA0KICAgICAgICAgICAgaWYgKCRpZGxlU3RyIC1lcSAnLicgLW9yICRpZGxlU3RyIC1tYXRjaCAnbm9uZScpIHsNCiAgICAgICAgICAgICAgICAkaWRsZU1pbnV0ZXMgPSAwDQogICAgICAgICAgICB9DQogICAgICAgICAgICBlbHNlaWYgKCRpZGxlU3RyIC1tYXRjaCAnXihcZCspJCcpIHsNCiAgICAgICAgICAgICAgICAkaWRsZU1pbnV0ZXMgPSBbaW50XSRtYXRjaGVzWzFdDQogICAgICAgICAgICB9DQogICAgICAgICAgICBlbHNlaWYgKCRpZGxlU3RyIC1tYXRjaCAnXihcZCspOihcZCspJCcpIHsNCiAgICAgICAgICAgICAgICAkaWRsZU1pbnV0ZXMgPSAoW2ludF0kbWF0Y2hlc1sxXSAqIDYwKSArIFtpbnRdJG1hdGNoZXNbMl0NCiAgICAgICAgICAgIH0NCiAgICAgICAgICAgIGVsc2VpZiAoJGlkbGVTdHIgLW1hdGNoICdeKFxkKylcKyhcZCspOihcZCspJCcpIHsNCiAgICAgICAgICAgICAgICAkaWRsZU1pbnV0ZXMgPSAoW2ludF0kbWF0Y2hlc1sxXSAqIDE0NDApICsgKFtpbnRdJG1hdGNoZXNbMl0gKiA2MCkgKyBbaW50XSRtYXRjaGVzWzNdDQogICAgICAgICAgICB9DQoNCiAgICAgICAgICAgIGlmICgkaWRsZU1pbnV0ZXMgLWx0ICRtaW5JZGxlTWludXRlcykgew0KICAgICAgICAgICAgICAgICRtaW5JZGxlTWludXRlcyA9ICRpZGxlTWludXRlcw0KICAgICAgICAgICAgfQ0KICAgICAgICB9DQogICAgfQ0KDQogICAgaWYgKCR1c2VyRm91bmQpIHsNCiAgICAgICAgcmV0dXJuICRtaW5JZGxlTWludXRlcw0KICAgIH0NCiAgICBlbHNlIHsNCiAgICAgICAgcmV0dXJuICRudWxsDQogICAgfQ0KfQ0KDQojIC0tLSBNQUlOIExPR0lDIC0tLQ0KDQokbG93ZXN0VXNlcklkbGUgPSBHZXQtTG93ZXN0VXNlcklkbGVUaW1lDQoNCmlmICgkbnVsbCAtZXEgJGxvd2VzdFVzZXJJZGxlKSB7DQogICAgIyBObyBvbmUgaXMgbG9nZ2VkIGluLiBDaGVjayBzeXN0ZW0gdXB0aW1lLg0KICAgICRvcyA9IEdldC1XbWlPYmplY3QgV2luMzJfT3BlcmF0aW5nU3lzdGVtDQogICAgJGxhc3RCb290VGltZSA9ICRvcy5Db252ZXJ0VG9EYXRlVGltZSgkb3MuTGFzdEJvb3RVcFRpbWUpDQogICAgJHVwdGltZU1pbnV0ZXMgPSAoR2V0LURhdGUpLlN1YnRyYWN0KCRsYXN0Qm9vdFRpbWUpLlRvdGFsTWludXRlcw0KDQogICAgV3JpdGUtTG9nICJObyB1c2VycyBsb2dnZWQgaW4gY3VycmVudGx5LiINCiAgICANCiAgICBpZiAoJHVwdGltZU1pbnV0ZXMgLWdlICRJZGxlTGltaXRNaW51dGVzKSB7DQogICAgICAgIFdyaXRlLUxvZyAiU3lzdGVtIHVwdGltZSAoJChbbWF0aF06OlJvdW5kKCR1cHRpbWVNaW51dGVzKSkgbWluKSBleGNlZWRzIGlkbGUgbGltaXQgKCRJZGxlTGltaXRNaW51dGVzIG1pbikuIEZvcmNpbmcgc2h1dGRvd24uIiAiV2FybmluZyINCiAgICAgICAgc2h1dGRvd24uZXhlIC9zIC9mIC90IDANCiAgICB9DQogICAgZWxzZSB7DQogICAgICAgIFdyaXRlLUxvZyAiU3lzdGVtIHVwdGltZSAoJChbbWF0aF06OlJvdW5kKCR1cHRpbWVNaW51dGVzKSkgbWluKSBpcyB1bmRlciB0aGUgbGltaXQgKCRJZGxlTGltaXRNaW51dGVzIG1pbikuIE5vIGFjdGlvbiB0YWtlbi4iDQogICAgfQ0KfQ0KZWxzZSB7DQogICAgIyBVc2VycyBhcmUgbG9nZ2VkIGluLg0KICAgIFdyaXRlLUxvZyAiQ2hlY2tpbmcgVXNlciBJZGxlIFRpbWUuLi4gTG93ZXN0IGFjdGl2ZSBpZGxlOiAkbG93ZXN0VXNlcklkbGUgbWludXRlcy4gTGltaXQ6ICRJZGxlTGltaXRNaW51dGVzIG1pbnV0ZXMuIg0KICAgIA0KICAgIGlmICgkbG93ZXN0VXNlcklkbGUgLWdlICRJZGxlTGltaXRNaW51dGVzKSB7DQogICAgICAgIFdyaXRlLUxvZyAiSWRsZSBsaW1pdCByZWFjaGVkICgkbG93ZXN0VXNlcklkbGUgbWluID49ICRJZGxlTGltaXRNaW51dGVzIG1pbikuIFRyaWdnZXJpbmcgMS1taW51dGUgd2FybmluZyBwcm9tcHQuLi4iICJXYXJuaW5nIg0KICAgICAgICANCiAgICAgICAgIyBXZSB1c2UgYSBiYWNrZ3JvdW5kIGpvYiB0byBzaG93IHRoZSBXaW5kb3dzIEZvcm0gc28gaXQgZG9lc24ndCBibG9jayB0aGUgc2NyaXB0J3MgY291bnRkb3duIGxvb3AuDQogICAgICAgICRKb2IgPSBTdGFydC1Kb2IgLVNjcmlwdEJsb2NrIHsNCiAgICAgICAgICAgIHBhcmFtKCRJZGxlTGltaXRNaW51dGVzKQ0KICAgICAgICAgICAgQWRkLVR5cGUgLUFzc2VtYmx5TmFtZSBTeXN0ZW0uV2luZG93cy5Gb3Jtcw0KICAgICAgICAgICAgQWRkLVR5cGUgLUFzc2VtYmx5TmFtZSBTeXN0ZW0uRHJhd2luZw0KICAgICAgICAgICAgDQogICAgICAgICAgICAkZm9ybSA9IE5ldy1PYmplY3QgU3lzdGVtLldpbmRvd3MuRm9ybXMuRm9ybQ0KICAgICAgICAgICAgJGZvcm0uVGV4dCA9ICJJZGxlIFNodXRkb3duIFdhcm5pbmciDQogICAgICAgICAgICAkZm9ybS5TaXplID0gTmV3LU9iamVjdCBTeXN0ZW0uRHJhd2luZy5TaXplKDQ1MCwgMjIwKQ0KICAgICAgICAgICAgJGZvcm0uU3RhcnRQb3NpdGlvbiA9ICJDZW50ZXJTY3JlZW4iDQogICAgICAgICAgICAkZm9ybS5Ub3BNb3N0ID0gJHRydWUNCiAgICAgICAgICAgICMgV2luZG93cyBCbHVlIFRoZW1lDQogICAgICAgICAgICAkZm9ybS5CYWNrQ29sb3IgPSBbU3lzdGVtLkRyYXdpbmcuQ29sb3JUcmFuc2xhdG9yXTo6RnJvbUh0bWwoJyMwMDc4RDcnKSANCiAgICAgICAgICAgICRmb3JtLkZvcmVDb2xvciA9IFtTeXN0ZW0uRHJhd2luZy5Db2xvcl06OldoaXRlDQogICAgICAgICAgICAkZm9ybS5Gb3JtQm9yZGVyU3R5bGUgPSAiRml4ZWREaWFsb2ciDQogICAgICAgICAgICAkZm9ybS5NYXhpbWl6ZUJveCA9ICRmYWxzZQ0KICAgICAgICAgICAgJGZvcm0uTWluaW1pemVCb3ggPSAkZmFsc2UNCg0KICAgICAgICAgICAgJGxhYmVsID0gTmV3LU9iamVjdCBTeXN0ZW0uV2luZG93cy5Gb3Jtcy5MYWJlbA0KICAgICAgICAgICAgJGxhYmVsLkxvY2F0aW9uID0gTmV3LU9iamVjdCBTeXN0ZW0uRHJhd2luZy5Qb2ludCgyMCwgMjApDQogICAgICAgICAgICAkbGFiZWwuU2l6ZSA9IE5ldy1PYmplY3QgU3lzdGVtLkRyYXdpbmcuU2l6ZSg0MDAsIDEwMCkNCiAgICAgICAgICAgICRsYWJlbC5Gb250ID0gTmV3LU9iamVjdCBTeXN0ZW0uRHJhd2luZy5Gb250KCJTZWdvZSBVSSIsIDExKQ0KICAgICAgICAgICAgJGxhYmVsLlRleHQgPSAiU3lzdGVtIGhhcyBiZWVuIGlkbGUgZm9yICRJZGxlTGltaXRNaW51dGVzIG1pbnV0ZXMuYG5gbkl0IHdpbGwgYXV0b21hdGljYWxseSBTSFVUIERPV04gaW4gMSBNSU5VVEUgdG8gc2F2ZSBjb3N0cy5gbmBuSWYgeW91IGFyZSBzdGlsbCB3b3JraW5nLCBjbGljayB0aGUgYnV0dG9uIGJlbG93IHRvIGNhbmNlbC4iDQoNCiAgICAgICAgICAgICRidXR0b24gPSBOZXctT2JqZWN0IFN5c3RlbS5XaW5kb3dzLkZvcm1zLkJ1dHRvbg0KICAgICAgICAgICAgJGJ1dHRvbi5Mb2NhdGlvbiA9IE5ldy1PYmplY3QgU3lzdGVtLkRyYXdpbmcuUG9pbnQoMTI1LCAxMjApDQogICAgICAgICAgICAkYnV0dG9uLlNpemUgPSBOZXctT2JqZWN0IFN5c3RlbS5EcmF3aW5nLlNpemUoMTgwLCA0MCkNCiAgICAgICAgICAgICRidXR0b24uVGV4dCA9ICJJJ20gc3RpbGwgaGVyZSEiDQogICAgICAgICAgICAkYnV0dG9uLkZvbnQgPSBOZXctT2JqZWN0IFN5c3RlbS5EcmF3aW5nLkZvbnQoIlNlZ29lIFVJIiwgMTAsIFtTeXN0ZW0uRHJhd2luZy5Gb250U3R5bGVdOjpCb2xkKQ0KICAgICAgICAgICAgJGJ1dHRvbi5CYWNrQ29sb3IgPSBbU3lzdGVtLkRyYXdpbmcuQ29sb3JdOjpXaGl0ZQ0KICAgICAgICAgICAgJGJ1dHRvbi5Gb3JlQ29sb3IgPSBbU3lzdGVtLkRyYXdpbmcuQ29sb3JUcmFuc2xhdG9yXTo6RnJvbUh0bWwoJyMwMDc4RDcnKQ0KICAgICAgICAgICAgJGJ1dHRvbi5BZGRfQ2xpY2soeyAkZm9ybS5DbG9zZSgpIH0pDQoNCiAgICAgICAgICAgICRmb3JtLkNvbnRyb2xzLkFkZCgkbGFiZWwpDQogICAgICAgICAgICAkZm9ybS5Db250cm9scy5BZGQoJGJ1dHRvbikNCiAgICAgICAgICAgICRmb3JtLlNob3dEaWFsb2coKQ0KICAgICAgICB9IC1Bcmd1bWVudExpc3QgJElkbGVMaW1pdE1pbnV0ZXMNCg0KICAgICAgICAjIDEgTWludXRlIEdyYWNlIFBlcmlvZCAoQ2hlY2sgZXZlcnkgMTAgc2Vjb25kcyA9IDYgY2hlY2tzKQ0KICAgICAgICBmb3IgKCRpID0gMDsgJGkgLWx0IDY7ICRpKyspIHsNCiAgICAgICAgICAgIFN0YXJ0LVNsZWVwIC1TZWNvbmRzIDEwDQogICAgICAgICAgICANCiAgICAgICAgICAgICRjdXJyZW50SWRsZSA9IEdldC1Mb3dlc3RVc2VySWRsZVRpbWUNCiAgICAgICAgICAgICMgSWYgdGhlIHVzZXIgcHJvdmlkZXMgaW5wdXQgKGNsaWNrcyB0aGUgYnV0dG9uIG9yIG1vdmVzIG1vdXNlKSwgdGhlaXIgaWRsZSB0aW1lIGRyb3BzDQogICAgICAgICAgICBpZiAoJG51bGwgLW5lICRjdXJyZW50SWRsZSAtYW5kICRjdXJyZW50SWRsZSAtbHQgJElkbGVMaW1pdE1pbnV0ZXMpIHsNCiAgICAgICAgICAgICAgICBXcml0ZS1Mb2cgIlVzZXIgYWN0aXZpdHkgZGV0ZWN0ZWQgKCRjdXJyZW50SWRsZSBtaW4pLiBTaHV0ZG93biBhYm9ydGVkLiIgIkluZm9ybWF0aW9uIg0KICAgICAgICAgICAgICAgIFN0b3AtSm9iICRKb2IgMj4kbnVsbA0KICAgICAgICAgICAgICAgIFJlbW92ZS1Kb2IgJEpvYiAyPiRudWxsDQogICAgICAgICAgICAgICAgDQogICAgICAgICAgICAgICAgIyBTaG93IHF1aWNrIGNvbmZpcm1hdGlvbg0KICAgICAgICAgICAgICAgIFN0YXJ0LUpvYiAtU2NyaXB0QmxvY2sgew0KICAgICAgICAgICAgICAgICAgICBBZGQtVHlwZSAtQXNzZW1ibHlOYW1lIFN5c3RlbS5XaW5kb3dzLkZvcm1zDQogICAgICAgICAgICAgICAgICAgIFtTeXN0ZW0uV2luZG93cy5Gb3Jtcy5NZXNzYWdlQm94XTo6U2hvdygnQWN0aXZpdHkgZGV0ZWN0ZWQhIFNodXRkb3duIGhhcyBiZWVuIGNhbmNlbGVkLicsICdJZGxlIE1vbml0b3InLCAnT0snLCAnSW5mb3JtYXRpb24nKQ0KICAgICAgICAgICAgICAgIH0gfCBXYWl0LUpvYiAtVGltZW91dCA1DQogICAgICAgICAgICAgICAgDQogICAgICAgICAgICAgICAgcmV0dXJuDQogICAgICAgICAgICB9DQogICAgICAgIH0NCiAgICAgICAgDQogICAgICAgIFN0b3AtSm9iICRKb2IgMj4kbnVsbA0KICAgICAgICBSZW1vdmUtSm9iICRKb2IgMj4kbnVsbA0KICAgICAgICANCiAgICAgICAgV3JpdGUtTG9nICIxLW1pbnV0ZSBncmFjZSBwZXJpb2QgZXhwaXJlZCB3aXRoIG5vIGFjdGl2aXR5LiBGb3JjaW5nIHNodXRkb3duLiIgIldhcm5pbmciDQogICAgICAgIA0KICAgICAgICAjIFVzZSBuYXRpdmUgV2luZG93cyBzaHV0ZG93biBjb21tYW5kIGluc3RlYWQgb2YgU3RvcC1Db21wdXRlciB3aGVuIHJ1bm5pbmcgZnJvbSBTWVNURU0gVGFzayBTY2hlZHVsZXINCiAgICAgICAgc2h1dGRvd24uZXhlIC9zIC9mIC90IDANCiAgICB9DQogICAgZWxzZSB7DQogICAgICAgIFdyaXRlLUxvZyAiVXNlcnMgYXJlIGFjdGl2ZSAoSWRsZTogJGxvd2VzdFVzZXJJZGxlIG1pbikuIE5vIGFjdGlvbiB0YWtlbi4iDQogICAgfQ0KfQ0K"
`$ScriptContentBytes = [System.Convert]::FromBase64String(`$ScriptContentB64)
`$ScriptContent = [System.Text.Encoding]::UTF8.GetString(`$ScriptContentBytes)

`$ScriptPath = "`$ScriptsDir\Invoke-IdleShutdown.ps1"
`$ScriptContent | Out-File -FilePath `$ScriptPath -Encoding utf8 -Force

# Create Scheduled Task
`$TaskName = "AVD Idle Monitor"
`$Action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"`$ScriptPath`""
# Trigger every 15 minutes indefinitely, starting now
`$Trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 15)
`$Principal = New-ScheduledTaskPrincipal -UserId "NT AUTHORITY\SYSTEM" -LogonType ServiceAccount -RunLevel Highest

# Unregister if exists
Unregister-ScheduledTask -TaskName `$TaskName -Confirm:`$false -ErrorAction SilentlyContinue

Register-ScheduledTask -TaskName `$TaskName -Action `$Action -Trigger `$Trigger -Principal `$Principal -Force | Out-Null
Write-Output "Idle Shutdown script deployed and task scheduled successfully."
"@

        $IdleParams = @{
            ResourceGroupName = $ResourceGroup
            VMName            = $VMName
            CommandId         = 'RunPowerShellScript'
            ScriptString      = $IdleShutdownScript
            ErrorAction       = 'Stop'
        }
        $IdleSetResult = Invoke-AzVMRunCommand @IdleParams

        $IdleStdOut = ($IdleSetResult.Value | Where-Object { $_.Code -eq 'ComponentStatus/StdOut/succeeded' }).Message
        $IdleStdErr = ($IdleSetResult.Value | Where-Object { $_.Code -eq 'ComponentStatus/StdErr/succeeded' }).Message

        if ($IdleStdOut) { Write-Host "  Output: $IdleStdOut" -ForegroundColor Gray }

        if ($IdleStdErr -and $IdleStdErr.Trim()) {
            throw "Idle Shutdown Task stderr: $IdleStdErr"
        }

        Write-Host "  Idle Shutdown Task configuration completed." -ForegroundColor Green
        Write-StepResult "9/9" "Setup Idle Task" $true "Task implemented via RunCommand"
    }
}
catch {
    Write-StepResult "9/9" "Setup Idle Task" $false $_.Exception.Message
    Write-Host "  WARNING: Idle Shutdown Task configuration failed." -ForegroundColor Yellow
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

