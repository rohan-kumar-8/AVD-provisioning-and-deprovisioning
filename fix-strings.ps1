$path = ".\Provision-AVDMachine.ps1"
$content = [System.IO.File]::ReadAllText($path)
# Standardize line endings
$content = $content -replace "`r`n|`n|`r", "`r`n"
# Remove any trailing spaces after here-string markers
$content = $content -replace "(?m)^[ \t]*'@\s*$", "'@"
$content = $content -replace "(?m)^\s*\$([a-zA-Z0-9_]+)\s*=\s*@'\s*$", "`$$1 = @'"
[System.IO.File]::WriteAllText($path, $content, [System.Text.Encoding]::UTF8)
Write-Host "File cleaned!"
