<#
.SYNOPSIS
Intune platform-script wrapper that downloads DebloatWindows.zip, verifies it and runs DebloatWindows.ps1 as SYSTEM.

.NOTES
Security revision (2026-12-03):
  - C:\ProgramData\Debloat is hardened before use (junctions removed, owner and ACL reset to SYSTEM and
    Administrators by SID), so a standard user cannot pre-create it and swap the script before it runs.
  - The downloaded DebloatWindows.zip must match $ExpectedZipSha256. If anyone changes the zip on GitHub
    (including a compromised account or token), devices refuse to run it instead of running it as SYSTEM.
  - DebloatWindows.ps1 is started with the call operator and named parameters instead of Invoke-Expression.

Release process: after committing a new DebloatWindows.zip, run
  (Get-FileHash .\DebloatWindows.zip -Algorithm SHA256).Hash
put the value in $ExpectedZipSha256 below and re-upload this script to Intune.
#>
param ()

$ErrorActionPreference = 'Stop'

# ---- Settings ------------------------------------------------------------------------------------
# Apps to keep (comma-separated), apps to add to the bloat list (comma-separated), scheduled tasks to remove.
$WhitelistApps  = ''
$BloatApps      = ''
$TasksToRemove  = @()
$StartMenuReset = 'true'

$ZipUrl            = 'https://github.com/TiQHUB/Debloat-Windows/raw/main/DebloatWindows.zip'
$ExpectedZipSha256 = '2EFB246DD7A88D71CDED6E1EB59139A71C478A0AC3D4B9D4A3B8B77BCC0963CE'

$DebloatFolder = Join-Path -Path $env:ProgramData -ChildPath 'Debloat'
$SidSystem     = '*S-1-5-18'
$SidAdmins     = '*S-1-5-32-544'

function Invoke-Icacls {
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string[]]$Arguments)
    $Output = & "$env:SystemRoot\System32\icacls.exe" @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "icacls $($Arguments -join ' ') failed ($LASTEXITCODE): $Output" }
}

function Remove-ReparsePoint {
    <# Deletes junctions/symlinks anywhere under $Path without following them. #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Path)
    foreach ($Directory in [System.IO.Directory]::GetDirectories($Path)) {
        if ([System.IO.File]::GetAttributes($Directory) -band [System.IO.FileAttributes]::ReparsePoint) {
            [System.IO.Directory]::Delete($Directory, $false)
        }
        else {
            Remove-ReparsePoint -Path $Directory
        }
    }
    foreach ($File in [System.IO.Directory]::GetFiles($Path)) {
        if ([System.IO.File]::GetAttributes($File) -band [System.IO.FileAttributes]::ReparsePoint) {
            [System.IO.File]::Delete($File)
        }
    }
}

function Initialize-SecureFolder {
    <# Creates $Path, or takes back an existing one, so that only SYSTEM and Administrators can write to it. #>
    [CmdletBinding()]
    param ([Parameter(Mandatory)][string]$Path)

    if (Test-Path -LiteralPath $Path) {
        $Item = Get-Item -LiteralPath $Path -Force
        if (-not $Item.PSIsContainer) {
            Remove-Item -LiteralPath $Path -Force
        }
        elseif ($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            # Directory.Delete(path, $false) removes the junction/symlink itself, never the target's contents.
            [System.IO.Directory]::Delete($Path, $false)
        }
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -Path $Path -ItemType Directory -Force | Out-Null
    }
    Remove-ReparsePoint -Path $Path

    # /L acts on links themselves instead of following them.
    Invoke-Icacls -Arguments @($Path, '/setowner', $SidAdmins, '/T', '/C', '/L', '/Q')
    Invoke-Icacls -Arguments @($Path, '/inheritance:r', '/grant:r', "${SidSystem}:(OI)(CI)F", "${SidAdmins}:(OI)(CI)F", '/Q')
    if (Get-ChildItem -LiteralPath $Path -Force) {
        Invoke-Icacls -Arguments @("$Path\*", '/reset', '/T', '/C', '/L', '/Q')
    }

    # Verify: nobody other than SYSTEM/Administrators may hold write-type rights.
    $Allowed = @('S-1-5-18', 'S-1-5-32-544')
    $Acl = Get-Acl -LiteralPath $Path
    $WriteRights = [System.Security.AccessControl.FileSystemRights]'Write, Modify, FullControl, ChangePermissions, TakeOwnership, Delete'
    foreach ($Rule in $Acl.Access) {
        $Sid = $Rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
        if ($Rule.AccessControlType -eq 'Allow' -and ($Rule.FileSystemRights -band $WriteRights) -and $Sid -notin $Allowed) {
            throw "Unexpected write access for $($Rule.IdentityReference) on $Path after hardening."
        }
    }
}

try {
    if ($ExpectedZipSha256 -notmatch '^[A-Fa-f0-9]{64}$') {
        throw 'ExpectedZipSha256 is not set. Set it to the SHA-256 of the released DebloatWindows.zip before deploying.'
    }

    Initialize-SecureFolder -Path $DebloatFolder

    $ZipPath    = Join-Path -Path $DebloatFolder -ChildPath 'DebloatWindows.zip'
    $ScriptPath = Join-Path -Path $DebloatFolder -ChildPath 'DebloatWindows.ps1'
    foreach ($Stale in @($ZipPath, $ScriptPath)) {
        if (Test-Path -LiteralPath $Stale) { Remove-Item -LiteralPath $Stale -Force }
    }

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri $ZipUrl -OutFile $ZipPath -UseBasicParsing

    $ActualHash = (Get-FileHash -LiteralPath $ZipPath -Algorithm SHA256).Hash
    if ($ActualHash -ne $ExpectedZipSha256.ToUpperInvariant()) {
        Remove-Item -LiteralPath $ZipPath -Force
        throw "DebloatWindows.zip hash mismatch (expected $ExpectedZipSha256, got $ActualHash). Not running it."
    }

    Expand-Archive -LiteralPath $ZipPath -DestinationPath $DebloatFolder -Force
    if (-not (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) { throw 'DebloatWindows.ps1 is missing from the verified zip.' }

    $DebloatParameters = @{ AllowStartMenuReset = $StartMenuReset }
    if ($WhitelistApps) { $DebloatParameters['customwhitelist'] = $WhitelistApps }
    if ($BloatApps)     { $DebloatParameters['custombloatlist'] = $BloatApps }
    if ($TasksToRemove) { $DebloatParameters['TasksToRemove']   = $TasksToRemove }

    & $ScriptPath @DebloatParameters
}
catch {
    Write-Error "De-Bloat failed: $_" -ErrorAction Continue
    exit 1
}
exit 0
