# AVD One-Click Provisioning & Deprovisioning

Production-grade PowerShell automation for the full lifecycle of Azure Virtual Desktop (AVD) machines — from single-machine provisioning to bulk parallel operations with integrated Entra ID, Intune, and Sophos management.

---

## 📁 Repository Structure

| File | Purpose |
|------|---------|
| `Config.json` | Central environment configuration (subscription, resource group, host pool, VM settings, logging) |
| `machines.csv` | Input file listing VMs and users for bulk operations |
| `Provision-AVDMachine.ps1` | **Single-machine** provisioning: Deploy VM → Configure → Register → Assign User → Install Sophos |
| `Deprovision-AVDMachine.ps1` | **Single-machine** deprovisioning: Remove from Entra ID → Intune → RBAC → Host Pool → Delete VM |
| `Bulk-Provision.ps1` | **Bulk** provisioner — reads `machines.csv` and provisions all VMs in parallel |
| `Bulk-Deprovision.ps1` | **Bulk** deprovisioner — reads `machines.csv` and deprovisions all VMs in parallel |
| `Logs/` | Auto-created directory; all script run transcripts are written here |

---

## ⚙️ Prerequisites

### PowerShell Modules

```powershell
# Azure modules
Install-Module Az.Compute, Az.Network, Az.DesktopVirtualization, Az.Resources, Az.Storage -Scope CurrentUser

# Microsoft Graph modules (pinned version — required for Entra ID & Intune steps)
Install-Module Microsoft.Graph.Authentication, Microsoft.Graph.Identity.DirectoryManagement, Microsoft.Graph.DeviceManagement -RequiredVersion 2.23.0 -Scope CurrentUser
```

> **Note:** The scripts auto-detect missing or version-mismatched Graph modules and will reinstall them automatically. Pin to version `2.23.0` to avoid `GetTokenAsync` errors from mixed module versions.

### Required Azure Permissions

| Permission | Scope |
|---|---|
| `Contributor` | Resource Group |
| `User Access Administrator` | Resource Group |
| `Desktop Virtualization Host Pool Contributor` | Host Pool |
| `Intune Administrator` or `Cloud Device Administrator` | Azure AD (for Intune/Entra steps) |

### Azure Login

```powershell
Connect-AzAccount
Set-AzContext -SubscriptionId "<YOUR-SUBSCRIPTION-ID>"
```

---

## 🔧 Configuration

Edit `Config.json` before running any script:

```json
{
  "Azure": {
    "SubscriptionId": "<YOUR-SUBSCRIPTION-ID>",
    "TenantId": "<YOUR-TENANT-ID>"
  },
  "ResourceGroup": {
    "Name": "TLSVDI",
    "Location": "westus2"
  },
  "HostPool": {
    "Name": "mozaiq-tlsvdi-hp-wus-01",
    "ResourceGroup": "TLSVDI"
  },
  "VM": {
    "Size": "Standard_B2ls_v2",
    "VNetName": "TLSVDI-USWest2",
    "VNetResourceGroup": "TLSVDI",
    "SubnetName": "TLSVDI-WestUS2",
    "GalleryName": "mozaiq_tlsvdi_image",
    "ImageDefinition": "window11",
    "ImageVersion": "latest",
    "OSDiskType": "Standard_LRS",
    "AdminUsername": "avdadmin"
  },
  "Provisioning": {
    "PostDeployWaitMinutes": 30,
    "TargetTimeZone": "Pacific Standard Time"
  },
  "Logging": {
    "LogDirectory": "./Logs",
    "EnableTranscript": true
  }
}
```

**Key fields to configure:**
- `Azure.SubscriptionId` and `Azure.TenantId`
- `VM.VNetName`, `VM.SubnetName`, `VM.VNetResourceGroup`
- `VM.GalleryName`, `VM.ImageDefinition` — your golden image in Azure Compute Gallery
- `HostPool.Name` and `HostPool.ResourceGroup`

---

## 📄 CSV Format (`machines.csv`)

Used by both bulk scripts. All three columns are required for provisioning; only `VMName` is used for deprovisioning.

```csv
VMName,UserUPN,Password
MQTLSCUS-90,john.doe@company.com,P@ssw0rd!
MQTLSCUS-91,jane.doe@company.com,P@ssw0rd!
```

| Column | Required | Description |
|--------|----------|-------------|
| `VMName` | ✅ Always | Name of the Azure VM |
| `UserUPN` | ✅ Provisioning | UPN of the user to assign to the VM |
| `Password` | ✅ Provisioning | Local admin password for the VM |

---

## 🚀 Usage

### Single Machine — Provisioning

```powershell
# Standard provisioning
.\Provision-AVDMachine.ps1 -VMName "MQTLSCUS-90" -UserUPN "john.doe@company.com"

# Dry-run (shows what would happen, no changes made)
.\Provision-AVDMachine.ps1 -VMName "MQTLSCUS-90" -UserUPN "john.doe@company.com" -WhatIf

# Skip the 30-minute post-deploy wait (for testing only)
.\Provision-AVDMachine.ps1 -VMName "MQTLSCUS-90" -UserUPN "john.doe@company.com" -SkipWait
```

**Provisioning Execution Flow:**
```
Deploy VM → Wait 30 min → Set Timezone (PST) → Set Network (Private) → Register to Host Pool → Assign User + RBAC → Intune Enrollment → Install Sophos
```

---

### Single Machine — Deprovisioning

```powershell
# Standard deprovisioning (prompts for confirmation)
.\Deprovision-AVDMachine.ps1 -VMName "MQTLSCUS-90"

# Skip confirmation prompt
.\Deprovision-AVDMachine.ps1 -VMName "MQTLSCUS-90" -Force

# Dry-run
.\Deprovision-AVDMachine.ps1 -VMName "MQTLSCUS-90" -WhatIf
```

**Deprovisioning Execution Flow:**
```
Delete from Entra ID → Remove from Intune → Remove RBAC Role → Remove from Host Pool → Delete VM + NIC + OS Disk
```

| Step | Action | Behavior on Failure |
|------|--------|---------------------|
| 1/5 | Delete device from Entra ID (via Microsoft Graph) | Logs warning, continues |
| 2/5 | Remove managed device from Intune (via Microsoft Graph) | Logs warning, continues |
| 3/5 | Remove `Virtual Machine User Login` RBAC role | Logs warning, continues |
| 4/5 | Deregister session host from AVD Host Pool | Logs warning, continues |
| 5/5 | Delete VM, NIC, and OS Disk | Terminates on failure |

---

### Bulk Provisioning

Provisions all VMs listed in `machines.csv` in parallel using PowerShell background jobs.

```powershell
# Provision all machines from machines.csv (default)
.\Bulk-Provision.ps1

# Use a custom CSV file
.\Bulk-Provision.ps1 -CsvPath ".\my-machines.csv"

# Limit concurrency (default is 5 parallel jobs)
.\Bulk-Provision.ps1 -MaxParallel 3

# Skip the 30-minute wait (testing only)
.\Bulk-Provision.ps1 -SkipWait
```

**How it works:**
1. Validates the CSV and Azure login
2. Pre-generates a shared Host Pool registration token
3. Saves the Azure context for use in background jobs
4. Prompts for confirmation before proceeding
5. Launches up to `MaxParallel` parallel jobs, throttling as needed
6. Streams live output per VM and prints a summary report on completion

---

### Bulk Deprovisioning

Deprovisions all VMs listed in `machines.csv` in parallel.

```powershell
# Deprovision all machines from machines.csv (default)
.\Bulk-Deprovision.ps1

# Use a custom CSV file
.\Bulk-Deprovision.ps1 -CsvPath ".\my-machines.csv"

# Limit concurrency
.\Bulk-Deprovision.ps1 -MaxParallel 3
```

> ⚠️ **Irreversible Action:** Bulk deprovisioning deletes VMs, NICs, and OS Disks permanently. A confirmation prompt is shown before execution.

---

## 📋 Logs

All operations are logged to timestamped files in the `./Logs` directory (auto-created):

| Script | Log File Pattern |
|--------|-----------------|
| `Provision-AVDMachine.ps1` | `Provision_<VMName>_<yyyyMMdd_HHmmss>.log` |
| `Deprovision-AVDMachine.ps1` | `Deprovision_<VMName>_<yyyyMMdd_HHmmss>.log` |
| `Bulk-Provision.ps1` | `BulkProvision_Master_<yyyyMMdd_HHmmss>.log` |

> The `Logs/` folder is excluded from version control via `.gitignore`.

---

## ⚠️ Troubleshooting

| Issue | Solution |
|-------|----------|
| `VM deployment failed` | Check the golden image exists in the Compute Gallery and VM quota in the target region |
| `Session host not registering` | Confirm host pool type is **Personal** and the registration token is valid |
| `RBAC assignment failed` | Ensure your account has the **User Access Administrator** role on the resource group |
| `Sophos extension failed` | Verify the storage account key and Sophos installer script file path in `Config.json` |
| `Timezone not changing` | VM may need a restart; run `Invoke-AzVMRunCommand` manually to re-apply |
| `GetTokenAsync errors` | Mixed Microsoft.Graph module versions — let the script auto-reinstall, or manually pin to version `2.23.0` |
| `Entra/Intune step fails` | Ensure Intune Administrator or Cloud Device Administrator role is assigned to the running account |
| `Bulk job crashes silently` | Review the per-VM log in `./Logs/` and the crash reason printed in the summary report |

---

## 🔐 Security Notes

- `Config.json` contains your **Subscription ID** and **Tenant ID** — treat it as sensitive.
- `machines.csv` contains **user passwords in plain text** — do not commit it to source control. It is excluded by `.gitignore`.
- The scripts temporarily save the Azure context to `$env:TEMP` for parallel jobs and clean it up on completion.
