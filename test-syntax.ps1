try {
    $code = Get-Content -Path .\Provision-AVDMachine.ps1 -Raw
    $null = [ScriptBlock]::Create($code)
}
catch {
    $err = $_.Exception
    if ($err.InnerException -is [System.Management.Automation.ParseException]) {
        $msgs = @()
        foreach ($e in $err.InnerException.Errors) {
            $msgs += "ERROR: Line $($e.Extent.StartLineNumber) Char $($e.Extent.StartColumnNumber): $($e.Message)"
        }
        $msgs | Out-File -FilePath .\parser-error.log -Encoding utf8
    }
}
