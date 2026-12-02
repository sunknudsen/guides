# Install or remove Firefox enterprise policies on Windows.
#
# Usage:
#   .\firefox-policies.ps1 Install [-Exclude policy1,policy2] [-PolicyFile path] [-FirefoxDirectory path] [-WhatIf]
#   .\firefox-policies.ps1 Uninstall [-FirefoxDirectory path] [-WhatIf]
#
# Policies default to firefox-policies.json next to this script. Close Firefox
# before making changes… it reads distribution\policies.json at startup.
# The first install backs up any existing file and uninstall restores it.

#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('Install', 'Uninstall')]
    [string]$Action,

    [string]$FirefoxDirectory,

    [string]$PolicyFile,

    [string[]]$Exclude
)

$ErrorActionPreference = 'Stop'

if ($Action -eq 'Uninstall' -and ($PSBoundParameters.ContainsKey('PolicyFile') -or $PSBoundParameters.ContainsKey('Exclude'))) {
    throw '-PolicyFile and -Exclude are only for Install.'
}

if (-not $PSBoundParameters.ContainsKey('FirefoxDirectory')) {
    $programFiles = @($env:ProgramW6432, $env:ProgramFiles, ${env:ProgramFiles(x86)}) |
        Where-Object { $_ } | Select-Object -Unique
    $installations = @($programFiles | ForEach-Object {
        $directory = Join-Path $_ 'Mozilla Firefox'
        if (Test-Path -LiteralPath (Join-Path $directory 'firefox.exe') -PathType Leaf) {
            $directory
        }
    })
    if ($installations.Count -ne 1) {
        throw 'Could not identify one Firefox installation. Pass its folder with -FirefoxDirectory.'
    }
    $FirefoxDirectory = $installations[0]
}

$installation = Get-Item -LiteralPath $FirefoxDirectory
if ($installation -isnot [IO.DirectoryInfo] -or
    -not (Test-Path -LiteralPath (Join-Path $installation.FullName 'firefox.exe') -PathType Leaf)) {
    throw '-FirefoxDirectory must be the folder containing firefox.exe.'
}

$distribution = Join-Path $installation.FullName 'distribution'
$destination = Join-Path $distribution 'policies.json'
$backup = Join-Path $distribution 'policies.json.pre-guide'
$marker = 'sunknudsen-guides-firefox-policies'

function Replace-PolicyFile($sourcePath, $backupPath, [switch]$KeepBackup) {
    # Windows can move the old file aside even when replacement fails
    try {
        [IO.File]::Replace($sourcePath, $destination, $backupPath)
    } catch {
        if (-not [IO.File]::Exists($destination) -and [IO.File]::Exists($backupPath)) {
            try {
                [IO.File]::Move($backupPath, $destination)
            } catch {
                throw "Replacement and rollback failed. Restore $backupPath to $destination before retrying. $($_.Exception.Message)"
            }
        }
        throw
    }
    if (-not $KeepBackup) {
        [IO.File]::Delete($backupPath)
    }
}

if ($Action -eq 'Install') {
    if (-not $PSBoundParameters.ContainsKey('PolicyFile')) {
        $PolicyFile = Join-Path $PSScriptRoot 'firefox-policies.json'
    }
    $source = Get-Content -LiteralPath $PolicyFile -Raw -Encoding UTF8
    if ($source -notmatch '^\s*\{') {
        throw 'Policy file must contain a flat JSON object.'
    }
    $policies = ConvertFrom-Json -InputObject $source
    if ('policies' -cin $policies.PSObject.Properties.Name) {
        throw 'Pass the flat policy file without a top-level policies wrapper.'
    }
    foreach ($name in $Exclude) {
        if ($name -cnotin $policies.PSObject.Properties.Name) {
            throw "Unknown policy: $name"
        }
        $policies.PSObject.Properties.Remove($name)
    }
    # Firefox reads only the policies property… the marker identifies files this script may update or remove
    $json = [ordered]@{ managedBy = $marker; policies = $policies } | ConvertTo-Json -Depth 100
}

# Serialize installs and uninstalls so they cannot race over the same backup
$lock = [Threading.Mutex]::new($false, 'Global\SunknudsenGuidesFirefoxPolicies')
$locked = $false
try {
    try {
        $locked = $lock.WaitOne(0)
    } catch [Threading.AbandonedMutexException] {
        $locked = $true
    }
    if (-not $locked) {
        throw 'Another copy of this script is running. Try again after it finishes.'
    }

    for ($parent = $installation; $null -ne $parent; $parent = $parent.Parent) {
        if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Cannot use a symlink or junction: $($parent.FullName)"
        }
    }
    foreach ($path in @($distribution, $destination, $backup)) {
        if (Test-Path -LiteralPath $path) {
            $item = Get-Item -LiteralPath $path -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Cannot use a symlink or junction: $path"
            }
        }
    }
    if ((Test-Path -LiteralPath $distribution -PathType Leaf) -or
        (Test-Path -LiteralPath $destination -PathType Container) -or
        (Test-Path -LiteralPath $backup -PathType Container)) {
        throw 'Unexpected file or folder in distribution. Check the policy and backup paths.'
    }
    $hasPolicy = Test-Path -LiteralPath $destination -PathType Leaf
    $hasBackup = Test-Path -LiteralPath $backup -PathType Leaf
    $managed = $false
    if ($hasPolicy) {
        $current = Get-Content -LiteralPath $destination -Raw -Encoding UTF8
        if ($current -match '^\s*\{') {
            try {
                $managed = $marker -ceq (ConvertFrom-Json -InputObject $current).managedBy
            } catch {
                # An invalid policy file still belongs to whoever put it there
            }
        }
    }
    if ($hasPolicy -and $hasBackup -and -not $managed) {
        throw "Both an unmanaged policy file and a prior backup exist. Review $destination and $backup before retrying."
    }
    if ($Action -eq 'Install' -and $hasBackup -and -not $hasPolicy) {
        throw 'Found a prior backup without an active policy file. Run Uninstall to restore it before installing.'
    }

    if ($Action -eq 'Uninstall' -and -not ($managed -or $hasBackup)) {
        Write-Output 'No guide policies to remove.'
        return
    }
    $operation = if ($Action -eq 'Install') {
        if ($hasPolicy -and -not $managed) { "Back up to $backup and install" } else { 'Install' }
    } elseif ($hasBackup) {
        "Restore from $backup"
    } else {
        'Remove'
    }
    if (-not $PSCmdlet.ShouldProcess($destination, $operation)) {
        return
    }
    if (Get-Process -Name firefox -ErrorAction SilentlyContinue) {
        throw 'Quit Firefox and try again.'
    }
    if ($Action -eq 'Uninstall' -and -not $hasPolicy -and
        -not $PSCmdlet.ShouldContinue("Restore $backup without an active policy file?", 'Firefox policy backup')) {
        return
    }

    $rollback = Join-Path $distribution ([guid]::NewGuid().ToString() + '.rollback')
    if ($Action -eq 'Install') {
        [void][IO.Directory]::CreateDirectory($distribution)
        $temporary = Join-Path $distribution ([guid]::NewGuid().ToString() + '.tmp')
        try {
            [IO.File]::WriteAllText($temporary, $json + "`n", [Text.UTF8Encoding]::new($false))
            if ($managed) {
                Replace-PolicyFile $temporary $rollback
            } elseif ($hasPolicy) {
                Replace-PolicyFile $temporary $backup -KeepBackup
            } else {
                [IO.File]::Move($temporary, $destination)
            }
        } finally {
            [IO.File]::Delete($temporary)
        }
        Write-Output "Installed $destination. Open Firefox and check about:policies."
    } elseif ($hasBackup) {
        if ($hasPolicy) {
            Replace-PolicyFile $backup $rollback
        } else {
            [IO.File]::Move($backup, $destination)
        }
        Write-Output "Restored $destination. Open Firefox and check about:policies."
    } else {
        [IO.File]::Delete($destination)
        Write-Output "Removed $destination. Open Firefox and check about:policies."
    }
} finally {
    if ($locked) {
        $lock.ReleaseMutex()
    }
    $lock.Dispose()
}
