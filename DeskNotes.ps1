# DeskNotes one-command loader (DLL build, external read-only).
#
# Publish in the repository root (branch main):
#   DeskNotes.ps1
#   DeskNotes.dll
#
# Before uploading: set $Owner and $Repository below to your GitHub account/repo
# (or pass -Owner / -Repository on the command line).
#
# Then run from Windows (PowerShell):
#   powershell -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $u='https://raw.githubusercontent.com/majok998/rust/refs/heads/main/DeskNotes.ps1'; $p=Join-Path $env:TEMP ('DeskNotes-' + [guid]::NewGuid().ToString('N') + '.ps1'); try { iwr -UseBasicParsing $u -OutFile $p; & $p -ScriptUrl $u } finally { Remove-Item $p -Force -ErrorAction SilentlyContinue }"
#
# -ScriptUrl lets the loader take owner/repo/branch from the URL you ran, so
# DeskNotes.ps1 and DeskNotes.dll can be uploaded to any public repo unchanged.
#
# No admin rights, no driver, no injection: DeskNotes.dll is our external
# read-only overlay compiled as a managed DLL. The loader downloads it, starts
# a hidden PowerShell host that loads the DLL from memory and calls
# DeskNotes.Program.Run(), then removes the temp copy.
#
# Local use (before GitHub):
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\DeskNotes.ps1 -DllPath .\DeskNotes.dll

[CmdletBinding()]
param(
    # Explicit DLL URL. Overrides the repository below.
    [string]$DllUrl = '',
    # Local DLL path, for example: -DllPath .\DeskNotes.dll
    [string]$DllPath = '',
    # DLL name in the repository (DeskNotes.dll).
    [string]$DllName = 'DeskNotes.dll',
    # GitHub repository that hosts DeskNotes.dll.
    [string]$Owner = 'majok998',
    [string]$Repository = 'rust',
    [string]$Branch = 'main',
    # Raw URL of this loader script; owner/repo/branch are taken from it when
    # $DefaultOwner/$DefaultRepository are not edited.
    [string]$ScriptUrl = '',
    [switch]$KeepConsole,
    # Download and validate the DLL, then exit without launching the overlay.
    [switch]$VerifyOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ==== EDIT THESE TWO LINES BEFORE UPLOADING TO GITHUB ====
$DefaultOwner = 'YOUR_GITHUB_USERNAME'
$DefaultRepository = 'DeskNotes'
# ========================================================

if (-not $Owner) { $Owner = $DefaultOwner }
if (-not $Repository) { $Repository = $DefaultRepository }
if (-not $DllName) { $DllName = 'DeskNotes.dll' }

$TempDllPrefix = 'DeskNotes-'
$MinDllBytes = 20000
$HostLog = Join-Path $env:TEMP 'DeskNotes-host.log'

function Assert-DeskNotesDll {
    param([string]$Path)

    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($file.Length -lt $MinDllBytes) {
        throw ('file is too small: ' + $file.Length + ' bytes')
    }

    $stream = [IO.File]::OpenRead($Path)
    try {
        $magic = New-Object byte[] 2
        if ($stream.Read($magic, 0, 2) -ne 2 -or
            $magic[0] -ne 0x4D -or $magic[1] -ne 0x5A) {
            throw 'file is not a DLL (missing MZ header)'
        }
    } finally {
        $stream.Dispose()
    }
}

function Test-RepoConfigured {
    return ($Owner -and $Repository -and
        $Owner -notmatch '^YOUR_' -and $Repository -notmatch '^YOUR_')
}

function Get-GitHubApiDll {
    param([string]$Destination)

    $headers = @{
        'User-Agent' = 'DeskNotes'
        'Accept' = 'application/vnd.github+json'
        'Cache-Control' = 'no-cache'
    }
    $metaUri = 'https://api.github.com/repos/' + $Owner + '/' + $Repository +
        '/contents/' + $DllName + '?ref=' + [Uri]::EscapeDataString($Branch)
    $meta = Invoke-RestMethod -Uri $metaUri -Headers $headers -TimeoutSec 90 -ErrorAction Stop
    if (-not $meta.sha) { throw 'GitHub API did not return file sha' }

    $blobUri = 'https://api.github.com/repos/' + $Owner + '/' + $Repository +
        '/git/blobs/' + $meta.sha
    $blob = Invoke-RestMethod -Uri $blobUri -Headers $headers -TimeoutSec 90 -ErrorAction Stop
    if ($blob.encoding -ne 'base64' -or -not $blob.content) {
        throw 'GitHub API returned an empty file'
    }

    $bytes = [Convert]::FromBase64String(($blob.content -replace '\s', ''))
    if ($bytes.Length -lt $MinDllBytes) {
        throw ('file is too small: ' + $bytes.Length + ' bytes')
    }
    [IO.File]::WriteAllBytes($Destination, $bytes)
    Assert-DeskNotesDll -Path $Destination
}

function Get-RemoteDll {
    param([string]$Destination)

    $errors = New-Object 'System.Collections.Generic.List[string]'
    $sources = New-Object 'System.Collections.Generic.List[string]'

    if ($DllUrl) {
        $sources.Add($DllUrl)
        if ($DllUrl -match '^https://github\.com/([^/]+)/([^/]+)/blob/(.+)$') {
            $raw = 'https://raw.githubusercontent.com/' + $Matches[1] + '/' +
                $Matches[2] + '/' + $Matches[3]
            $sources.Insert(0, $raw)
        } elseif ($DllUrl -match '^https://github\.com/([^/]+)/([^/]+)/raw/(.+)$') {
            $raw = 'https://raw.githubusercontent.com/' + $Matches[1] + '/' +
                $Matches[2] + '/' + $Matches[3]
            $sources.Insert(0, $raw)
        }
    } else {
        if (-not (Test-RepoConfigured)) {
            throw ('GitHub repository is not configured. Edit $DefaultOwner / $DefaultRepository in DeskNotes.ps1 ' +
                'or pass -Owner <login> -Repository <repo>.')
        }
        $sources.Add('https://raw.githubusercontent.com/' + $Owner + '/' +
            $Repository + '/refs/heads/' + $Branch + '/' + $DllName)
        $sources.Add('https://github.com/' + $Owner + '/' + $Repository +
            '/raw/refs/heads/' + $Branch + '/' + $DllName)
        $sources.Add('https://cdn.jsdelivr.net/gh/' + $Owner + '/' +
            $Repository + '@' + $Branch + '/' + $DllName)
    }

    foreach ($source in $sources) {
        for ($attempt = 1; $attempt -le 2; ++$attempt) {
            Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
            try {
                Invoke-WebRequest -UseBasicParsing -Uri $source -OutFile $Destination `
                    -Headers @{ 'User-Agent' = 'DeskNotes'; 'Cache-Control' = 'no-cache' } `
                    -TimeoutSec 90 -ErrorAction Stop
                Assert-DeskNotesDll -Path $Destination
                return $source
            } catch {
                $errors.Add($source + ' [' + $attempt + '/2]: ' + $_.Exception.Message)
                Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
                if ($attempt -lt 2) { Start-Sleep -Seconds 1 }
            }
        }
    }

    if (-not $DllUrl -and (Test-RepoConfigured)) {
        try {
            Get-GitHubApiDll -Destination $Destination
            return 'GitHub API'
        } catch {
            $errors.Add('GitHub API: ' + $_.Exception.Message)
        }
    }

    throw (($errors | Select-Object -Last 5) -join [Environment]::NewLine)
}

function Remove-StaleLoaderFiles {
    $tempRoot = [IO.Path]::GetTempPath()
    Get-ChildItem -LiteralPath $tempRoot -Filter ($TempDllPrefix + '*.dll') -File -ErrorAction SilentlyContinue |
        ForEach-Object {
            try {
                Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop
            } catch {
            }
        }
}

function Fail {
    param([string]$Message)
    Write-Host $Message -ForegroundColor Red
    if ($KeepConsole) { Read-Host 'Press Enter to exit' }
    exit 1
}

if ((-not (Test-RepoConfigured)) -and $ScriptUrl) {
    if ($ScriptUrl -match '^https://raw\.githubusercontent\.com/([^/]+)/([^/]+)/(?:refs/heads/)?([^/]+)/') {
        $Owner = $Matches[1]
        $Repository = $Matches[2]
        $Branch = $Matches[3]
    }
}

Remove-StaleLoaderFiles

$tempDll = Join-Path $env:TEMP ($TempDllPrefix + [Guid]::NewGuid().ToString('N') + '.dll')
$source = ''

if ($DllPath) {
    if (-not (Test-Path -LiteralPath $DllPath -PathType Leaf)) {
        Fail ('DLL not found: ' + $DllPath)
    }
    Copy-Item -LiteralPath $DllPath -Destination $tempDll -Force
    $source = 'DllPath: ' + $DllPath
} else {
    $localDll = ''
    if (-not $DllUrl -and $PSScriptRoot) {
        $candidate = Join-Path $PSScriptRoot $DllName
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $localDll = $candidate }
    }
    if ($localDll) {
        Copy-Item -LiteralPath $localDll -Destination $tempDll -Force
        $source = 'local: ' + $localDll
    } else {
        try {
            Write-Host ('Downloading ' + $DllName + '...') -ForegroundColor DarkGray
            $source = 'URL: ' + (Get-RemoteDll -Destination $tempDll)
        } catch {
            Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
            Fail (('Failed to download ' + $DllName + ':' + [Environment]::NewLine + $_.Exception.Message))
        }
    }
}

$downloaded = Get-Item -LiteralPath $tempDll -ErrorAction SilentlyContinue
if (-not $downloaded) {
    Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
    Fail ('File ' + $DllName + ' was not found after copy/download.')
}

try {
    Assert-DeskNotesDll -Path $tempDll
} catch {
    Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
    Fail ('Downloaded file is not ' + $DllName + ': ' + $_.Exception.Message)
}

if ($VerifyOnly) {
    $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $tempDll).Hash
    Write-Host ('OK: ' + $source)
    Write-Host ('DLL: ' + $tempDll)
    Write-Host ('Size: ' + $downloaded.Length)
    Write-Host ('SHA256: ' + $hash)
    Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
    exit 0
}

# Hidden PowerShell host: reads the DLL into memory, deletes the temp copy and
# calls DeskNotes.Program.Run(). WinForms needs an STA thread; powershell.exe
# is started with -STA and -WindowStyle Hidden.
$runner = @'
$ErrorActionPreference = 'Stop'
$dll = $env:DESKNOTES_DLL
$log = $env:DESKNOTES_LOG
try {
    if (-not $dll -or -not (Test-Path -LiteralPath $dll)) { throw 'DLL path is missing' }
    $bytes = [IO.File]::ReadAllBytes($dll)
    Remove-Item -LiteralPath $dll -Force -ErrorAction SilentlyContinue
    $asm = [Reflection.Assembly]::Load($bytes)
    $type = $asm.GetType('DeskNotes.Program', $true)
    $method = $type.GetMethod('Run')
    if (-not $method) { throw 'DeskNotes.Program.Run not found' }
    $started = $method.Invoke($null, @())
    if ($started -eq $false) {
        [IO.File]::WriteAllText($log, 'already-running')
    }
} catch {
    try { [IO.File]::WriteAllText($log, [string]$_.Exception.ToString()) } catch { }
    exit 1
}
'@

$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $psExe)) { $psExe = 'powershell.exe' }
Remove-Item -LiteralPath $HostLog -Force -ErrorAction SilentlyContinue

$env:DESKNOTES_DLL = $tempDll
$env:DESKNOTES_LOG = $HostLog
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($runner))
try {
    $hostProc = Start-Process -FilePath $psExe -ArgumentList @(
        '-NoProfile', '-NonInteractive', '-STA', '-WindowStyle', 'Hidden',
        '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded
    ) -WindowStyle Hidden -PassThru
} catch {
    Remove-Item Env:\DESKNOTES_DLL -ErrorAction SilentlyContinue
    Remove-Item Env:\DESKNOTES_LOG -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
    Fail ('Failed to start hidden PowerShell host: ' + $_.Exception.Message)
}
Remove-Item Env:\DESKNOTES_DLL -ErrorAction SilentlyContinue
Remove-Item Env:\DESKNOTES_LOG -ErrorAction SilentlyContinue

# Wait a moment: either the hidden host is still alive (overlay is running) or
# it exited immediately with an error (or because another instance is active).
Start-Sleep -Milliseconds 2000
$hostProc.Refresh()
if ($hostProc.HasExited) {
    $logText = ''
    if (Test-Path -LiteralPath $HostLog) {
        $logText = (Get-Content -LiteralPath $HostLog -Raw -ErrorAction SilentlyContinue)
    }
    if ($logText -and ($logText.Trim() -eq 'already-running')) {
        Remove-Item -LiteralPath $HostLog -Force -ErrorAction SilentlyContinue
        Write-Host 'DeskNotes is already running.' -ForegroundColor Yellow
        if ($KeepConsole) { Read-Host 'Press Enter to exit' }
        exit 1
    }
    $detail = ''
    if ($logText) { $detail = [Environment]::NewLine + $logText }
    Fail ('DeskNotes failed to start.' + $detail)
}

Remove-Item -LiteralPath $HostLog -Force -ErrorAction SilentlyContinue
Write-Host ('DeskNotes started (host PID ' + $hostProc.Id + ').') -ForegroundColor Green
Write-Host 'Insert - menu, F7 - ESP, F8 - aim, F9 - quit, F10 - Streamer mode.'
if ($KeepConsole) { Read-Host 'Press Enter to exit' }
exit 0
