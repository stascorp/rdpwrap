#Requires -Version 5.1
[CmdletBinding()]
param(
    [uri] $SourceUri,
    [switch] $CheckOnly
)

$ErrorActionPreference = 'Stop'

function Get-TermSrvVersion([string] $Path) {
    $info = (Get-Item -LiteralPath $Path).VersionInfo
    # The display string can differ from the fixed version used by the wrapper.
    if (!$info.FileMajorPart) {
        throw "Could not read the file version of $Path."
    }
    return '{0}.{1}.{2}.{3}' -f $info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart, $info.FilePrivatePart
}

function Test-RDPWrapIni([string] $Content, [string] $Version, [string] $Architecture) {
    $sections = [hashtable]::new([StringComparer]::Ordinal)
    $needed = @('Main', 'PatchCodes', $Version, "$Version-SLInit")
    $section = $null
    foreach ($line in ($Content -split '\r\n|\n|\r')) {
        if ($line -cmatch '^\[([^\]]+)\]$') {
            $section = $null
            $name = $Matches[1]
            if ($name -cin $needed -and !$sections.ContainsKey($name)) {
                $section = [hashtable]::new([StringComparer]::Ordinal)
                $sections.Add($name, $section)
            }
            continue
        }
        if ($null -ne $section -and $line -match '^([^;=][^=]*)=(.*)$') {
            $key = $Matches[1].Trim()
            if (!$section.ContainsKey($key)) {
                $section.Add($key, $Matches[2].Trim())
            }
        }
    }

    $build = $sections[$Version]
    if (!$sections.ContainsKey('Main') -or !$build) { return $false }

    $patchFeatures = @('LocalOnly', 'SingleUser', 'DefPolicy')
    $flags = @('LocalOnlyPatch', 'SingleUserPatch', 'DefPolicyPatch', 'SLPolicyInternal', 'SLInitHook')
    foreach ($flag in $flags) {
        $key = "$flag.$Architecture"
        if ($build.ContainsKey($key) -and $build[$key] -notin @('0', '1')) { return $false }
    }

    $hasSettings = $false
    $nonZeroHex = '^(?=[0-9A-Fa-f]{1,8}$)0*[1-9A-Fa-f][0-9A-Fa-f]*$'
    foreach ($feature in $patchFeatures) {
        if ($build["${feature}Patch.$Architecture"] -ne '1') { continue }
        $patchCodes = $sections['PatchCodes']
        $name = $build["${feature}Code.$Architecture"]
        if ($build["${feature}Offset.$Architecture"] -notmatch $nonZeroHex -or !$name -or !$patchCodes -or
            $patchCodes[$name] -cnotmatch '^(?:[0-9A-F]{2}){1,16}$') {
            return $false
        }
        $hasSettings = $true
    }

    if ($build["SLPolicyInternal.$Architecture"] -eq '1') {
        if ($build["SLPolicyOffset.$Architecture"] -notmatch $nonZeroHex) { return $false }
        $hasSettings = $true
    }
    if ($build["SLInitHook.$Architecture"] -eq '1') {
        $init = $sections["$Version-SLInit"]
        if (!$init -or $build["SLInitOffset.$Architecture"] -notmatch $nonZeroHex) { return $false }
        foreach ($key in @('bServerSku', 'bRemoteConnAllowed', 'bFUSEnabled', 'bAppServerAllowed',
                'bMultimonAllowed', 'lMaxUserSessions', 'ulMaxDebugSessions', 'bInitialized')) {
            if ($init["$key.$Architecture"] -notmatch $nonZeroHex) { return $false }
        }
        $hasSettings = $true
    }

    return $hasSettings
}

function Get-ActiveDependentServiceNames($Service) {
    foreach ($dependent in $Service.DependentServices) {
        if ($dependent.Status -ne 'Stopped') {
            $dependent.Name
            Get-ActiveDependentServiceNames $dependent
        }
    }
}

function Stop-TermService($Service) {
    $Service.Refresh()
    if ($Service.Status -notin @('Stopped', 'StopPending')) {
        Stop-Service -InputObject $Service -Force -NoWait
    }
    $Service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
}

function Start-RDPService($Service) {
    $Service.Refresh()
    if ($Service.Status -eq 'StopPending') {
        $Service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
    }
    if ($Service.Status -eq 'Stopped') { $Service.Start() }
    $Service.WaitForStatus('Running', [TimeSpan]::FromSeconds(30))
}

function Write-RDPWrapIni([string] $StagedPath, [string] $IniPath, [string] $BackupPath) {
    if (![IO.File]::Exists($IniPath)) {
        [IO.File]::Move($StagedPath, $IniPath)
        return
    }
    if (!$BackupPath) { $BackupPath = [NullString]::Value }
    for ($attempt = 0; ; $attempt++) {
        try {
            [IO.File]::Replace($StagedPath, $IniPath, $BackupPath)
            return
        } catch {
            $sharingViolation = ($_.Exception.GetBaseException().HResult -band 0xffff) -eq 32
            if (!$sharingViolation -or $attempt -ge 8) { throw }
            # The service host may release its INI handle shortly after reporting Stopped.
            Start-Sleep -Milliseconds 250
        }
    }
}

function Show-TermSrvIssue([string] $Version) {
    $query = [uri]::EscapeDataString("is:issue is:open in:title `"$Version`"")
    $repository = [uri]::EscapeDataString('repo:stascorp/rdpwrap ')
    try {
        $result = Invoke-RestMethod -Uri "https://api.github.com/search/issues?q=$repository$query&sort=created&order=asc&per_page=1" -TimeoutSec 5
        if ($result.total_count -gt 0) {
            Write-Host "Matching upstream issue: $($result.items[0].html_url)"
            return
        }
    } catch {
        Write-Verbose "Issue search failed: $_"
    }
    Write-Host "Search upstream issues: https://github.com/stascorp/rdpwrap/issues?q=$query"
}

if (!$SourceUri -and $env:RDPWRAP_INI_URL) {
    $SourceUri = $env:RDPWRAP_INI_URL
}
if ($SourceUri -and (!$SourceUri.IsAbsoluteUri -or $SourceUri.Scheme -ne 'https' -or $SourceUri.UserInfo)) {
    throw 'Specify a direct HTTPS URL for a trusted rdpwrap.ini source.'
}

$nativeArchitecture = $env:PROCESSOR_ARCHITEW6432
if (!$nativeArchitecture) { $nativeArchitecture = $env:PROCESSOR_ARCHITECTURE }
switch ($nativeArchitecture) {
    AMD64 { $architecture = 'x64' }
    x86   { $architecture = 'x86' }
    default { throw "This wrapper does not support native architecture $nativeArchitecture." }
}

$system32 = Join-Path $env:SystemRoot 'System32'
$nativeSystem = $system32
$isWow64 = [Environment]::Is64BitOperatingSystem -and ![Environment]::Is64BitProcess
if ($isWow64) { $nativeSystem = Join-Path $env:SystemRoot 'Sysnative' }
$termsrv = Join-Path $nativeSystem 'termsrv.dll'
$version = Get-TermSrvVersion $termsrv
Write-Host "Terminal Services version: $version ($architecture)"

$key = Get-Item -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\TermService\Parameters'
$serviceDll = $key.GetValue('ServiceDll', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
if ($isWow64) { $serviceDll = $serviceDll -replace '(?i)%ProgramFiles%', '%ProgramW6432%' }
$serviceDll = [Environment]::ExpandEnvironmentVariables($serviceDll)
if ([IO.Path]::GetFileName($serviceDll) -ine 'rdpwrap.dll') {
    throw 'RDP Wrapper is not registered as the Terminal Services library.'
}
if ($isWow64 -and $serviceDll.StartsWith("$system32\", [StringComparison]::OrdinalIgnoreCase)) {
    $serviceDll = $nativeSystem + $serviceDll.Substring($system32.Length)
}
$iniPath = Join-Path (Split-Path -LiteralPath $serviceDll) 'rdpwrap.ini'

if ([IO.File]::Exists($iniPath) -and (Test-RDPWrapIni ([IO.File]::ReadAllText($iniPath)) $version $architecture)) {
    Write-Host "The installed INI already has a matching configuration: $iniPath"
    exit 0
}

$sources = if ($SourceUri) { $SourceUri } else {
    'https://raw.githubusercontent.com/stascorp/rdpwrap/master/res/rdpwrap.ini'
    'https://raw.githubusercontent.com/saurav-biswas/eloigne/master/eloigne.ini'
    'https://raw.githubusercontent.com/sebaxakerhtc/rdpwrap.ini/master/rdpwrap.ini'
}
$matchingSource = $null
$failedDownload = $false
foreach ($source in $sources) {
    Write-Host "Checking $source"
    try {
        $download = Invoke-WebRequest -Uri $source -UseBasicParsing -MaximumRedirection 0 -TimeoutSec 20
        $reader = [IO.StreamReader]::new($download.RawContentStream)
        try { $content = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } catch {
        if ($SourceUri) { throw }
        Write-Warning "Could not check $source. $($_.Exception.Message)"
        $failedDownload = $true
        continue
    }
    if (Test-RDPWrapIni $content $version $architecture) {
        $matchingSource = $source
        break
    }
}
if (!$matchingSource) {
    Write-Host "No usable configuration was found for $version ($architecture)."
    Show-TermSrvIssue $version
    if ($failedDownload) { exit 1 }
    exit 2
}

Write-Host "Found a matching configuration for $version ($architecture) at $matchingSource"
if ($CheckOnly) { exit 0 }

# Stage the file next to the destination for an atomic replacement.
$updateId = [Guid]::NewGuid().ToString('N')
$tempPath = "$iniPath.$updateId.tmp"
$backupPath = "$iniPath.$([DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ')).$updateId.bak"
$mutex = [Threading.Mutex]::new($false, 'Global\RDPWrapIniUpdate')
$hasLock = $false
try {
    try { $hasLock = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $hasLock = $true }
    if (!$hasLock) { throw 'Another RDP Wrapper update is applying a configuration.' }

    $content = ($content -replace '\r\n|\n|\r', "`r`n").TrimEnd("`r", "`n") + "`r`n"
    [IO.File]::WriteAllText($tempPath, $content)
    if ((Get-TermSrvVersion $termsrv) -ne $version) {
        throw 'Terminal Services was updated while downloading. Run the updater again.'
    }
    $hadIni = [IO.File]::Exists($iniPath)
    if ($hadIni -and (Test-RDPWrapIni ([IO.File]::ReadAllText($iniPath)) $version $architecture)) {
        Write-Host "The installed INI already has a matching configuration: $iniPath"
        exit 0
    }

    $service = Get-Service -Name 'TermService'
    $wasActive = $service.Status -ne 'Stopped'
    $dependentNames = @(Get-ActiveDependentServiceNames $service | Select-Object -Unique)
    $iniInstalled = $false
    $failedDependents = @()

    try {
        Write-Host 'Restarting Remote Desktop Services to load the update. Active RDP sessions may disconnect.'
        Stop-TermService $service
        if ((Get-TermSrvVersion $termsrv) -ne $version) {
            throw 'Terminal Services changed during the update. Run the updater again.'
        }
        Write-RDPWrapIni $tempPath $iniPath $backupPath
        $iniInstalled = $true
        Start-RDPService $service
    } catch {
        $updateError = $_
        if ($iniInstalled) {
            try {
                Stop-TermService $service
                if ($hadIni) {
                    [IO.File]::Copy($backupPath, $tempPath)
                    Write-RDPWrapIni $tempPath $iniPath
                    Write-Warning 'The previous INI was restored.'
                } else {
                    [IO.File]::Delete($iniPath)
                }
            } catch {
                Write-Warning "Could not roll back the INI update: $_"
            }
        }
        if ($wasActive) {
            try { Start-RDPService $service } catch { Write-Warning "Could not restore TermService: $_" }
        }
        throw $updateError
    } finally {
        foreach ($name in $dependentNames) {
            try { Start-RDPService (Get-Service -Name $name) } catch {
                Write-Warning "Could not restore service ${name}: $_"
                $failedDependents += $name
            }
        }
    }
    if ($hadIni) {
        Write-Host "Previous INI backed up to $backupPath"
    }
    Write-Host "Updated $iniPath and started Remote Desktop Services."
    if ($failedDependents) { throw "Could not restore dependent services: $($failedDependents -join ', ')" }
} finally {
    try { [IO.File]::Delete($tempPath) } finally {
        if ($hasLock) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}
