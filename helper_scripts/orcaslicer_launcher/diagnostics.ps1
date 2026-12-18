function New-OrcaDiagnosticFinding {
    param(
        [Parameter(Mandatory = $true)][string] $Code,
        [Parameter(Mandatory = $true)][ValidateSet('Info', 'Warning', 'Error')][string] $Severity,
        [Parameter(Mandatory = $true)][string] $Title,
        [Parameter(Mandatory = $true)][string] $Evidence,
        [Parameter(Mandatory = $true)][string] $Recommendation,
        [string] $Repair,
        [bool] $RequiresConfirmation = $false,
        [bool] $RequiresRestart = $false
    )

    [pscustomobject]@{
        Code                 = $Code
        Severity             = $Severity
        Title                = $Title
        Evidence             = $Evidence
        Recommendation       = $Recommendation
        Repair               = $Repair
        RequiresConfirmation = $RequiresConfirmation
        RequiresRestart      = $RequiresRestart
    }
}

function Get-OrcaExecutableVersion {
    param([string] $Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        $item = Get-Item -LiteralPath $Path
        return $(if ($item.Name -ieq 'cl.exe') { $item.VersionInfo.ProductVersion } else { $item.VersionInfo.FileVersion })
    }
    catch { return $null }
}

function Get-OrcaVisualStudioPaths {
    param([hashtable] $Context)
    if ($Context -and $Context.ContainsKey('VisualStudioPaths')) { return $Context.VisualStudioPaths }

    $candidates = @()
    if (${env:ProgramFiles(x86)}) {
        $candidates += Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    }
    if ($env:ProgramFiles) {
        $candidates += Join-Path $env:ProgramFiles 'Microsoft Visual Studio\Installer\vswhere.exe'
    }
    $vswhere = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $vswhere) { return $null }

    $installation = ((@(& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath) -join '').Trim())
    if (-not $installation) { return $null }
    $toolsVersionFile = Join-Path $installation 'VC\Auxiliary\Build\Microsoft.VCToolsVersion.default.txt'
    if (-not (Test-Path -LiteralPath $toolsVersionFile)) { return $null }
    $toolsVersion = (Get-Content -LiteralPath $toolsVersionFile -Raw).Trim()
    $compilerRoot = Join-Path $installation "VC\Tools\MSVC\$toolsVersion\bin\Hostx64\x64"
    [pscustomobject]@{
        Installation = $installation
        Compiler      = Join-Path $compilerRoot 'cl.exe'
        CompilerPdb   = Join-Path $compilerRoot 'mspdbsrv.exe'
        IdePdb        = Join-Path $installation 'Common7\IDE\mspdbsrv.exe'
        Installer     = Join-Path (Split-Path -Parent $vswhere) 'setup.exe'
    }
}

function Get-OrcaPathOrder {
    param([hashtable] $Context)
    $pathValue = if ($Context -and $Context.ContainsKey('Path')) { [string]$Context.Path } else { [string]$env:Path }
    $entries = @($pathValue -split ';' | Where-Object { $_ })
    $cmakeIndex = -1
    $strawberryIndex = -1
    for ($index = 0; $index -lt $entries.Count; $index++) {
        $normalized = $entries[$index].TrimEnd('\', '/').Replace('/', '\')
        if ($cmakeIndex -lt 0 -and $normalized -ieq 'C:\Program Files\CMake\bin') { $cmakeIndex = $index }
        if ($strawberryIndex -lt 0 -and $normalized -ieq 'C:\Strawberry\c\bin') { $strawberryIndex = $index }
    }
    [pscustomobject]@{
        Entries         = $entries
        CMakeIndex      = $cmakeIndex
        StrawberryIndex = $strawberryIndex
        IsUnsafe        = $cmakeIndex -ge 0 -and $strawberryIndex -ge 0 -and $strawberryIndex -lt $cmakeIndex
    }
}

function Repair-OrcaProcessPath {
    $order = Get-OrcaPathOrder
    if (-not $order.IsUnsafe) { return $false }
    $cmake = $order.Entries[$order.CMakeIndex]
    $remaining = @($order.Entries | Where-Object { $_ -ine $cmake })
    $env:Path = (@($cmake) + $remaining) -join ';'
    return $true
}

function Get-OrcaPendingRestartState {
    param([hashtable] $Context)
    if ($Context -and $Context.ContainsKey('PendingRestart')) { return [bool]$Context.PendingRestart }
    $pendingRename = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' `
        -Name PendingFileRenameOperations -ErrorAction SilentlyContinue
    return (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
        (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or
        [bool]$pendingRename
}

function Get-OrcaFreeSpaceBytes {
    param([string] $RepoRoot, [hashtable] $Context)
    if ($Context -and $Context.ContainsKey('FreeSpaceBytes')) { return [int64]$Context.FreeSpaceBytes }
    try {
        $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($RepoRoot))
        return [IO.DriveInfo]::new($root).AvailableFreeSpace
    }
    catch { return $null }
}

function Get-OrcaLongPathsEnabled {
    param([hashtable] $Context)
    if ($Context -and $Context.ContainsKey('LongPathsEnabled')) { return [bool]$Context.LongPathsEnabled }
    try {
        return (Get-ItemPropertyValue 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' `
            -Name LongPathsEnabled -ErrorAction Stop) -eq 1
    }
    catch { return $false }
}

function Get-OrcaRunningProcesses {
    param([hashtable] $Context)
    if ($Context -and $Context.ContainsKey('RunningProcesses')) { return @($Context.RunningProcesses) }
    return @(Get-Process -Name 'orca-slicer' -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
}

function Get-OrcaDiagnosticText {
    param([string] $RepoRoot, [hashtable] $Context)
    if ($Context -and $Context.ContainsKey('DiagnosticText')) { return [string]$Context.DiagnosticText }

    $files = [Collections.Generic.List[IO.FileInfo]]::new()
    $repoLogs = Join-Path $RepoRoot 'logs'
    if (Test-Path -LiteralPath $repoLogs) {
        Get-ChildItem -LiteralPath $repoLogs -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in @('.log', '.json') } |
            Sort-Object LastWriteTime -Descending | Select-Object -First 8 |
            ForEach-Object { $files.Add($_) }
    }
    if ($env:APPDATA) {
        $orcaData = Join-Path $env:APPDATA 'OrcaSlicer'
        if (Test-Path -LiteralPath $orcaData) {
            Get-ChildItem -LiteralPath $orcaData -Recurse -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -like 'crash_*.log' -or $_.Name -like 'debug_*.log*' } |
                Sort-Object LastWriteTime -Descending | Select-Object -First 4 |
                ForEach-Object { $files.Add($_) }
        }
    }
    return ($files | ForEach-Object {
        try { Get-Content -LiteralPath $_.FullName -Raw -ErrorAction Stop }
        catch { '' }
    }) -join "`n"
}

function Get-OrcaDiagnostics {
    param(
        [Parameter(Mandatory = $true)][string] $RepoRoot,
        [hashtable] $Context
    )
    $findings = [Collections.Generic.List[object]]::new()

    $vs = Get-OrcaVisualStudioPaths -Context $Context
    if (-not $vs) {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'VS-MISSING' -Severity Error `
            -Title 'Visual Studio C++ tools were not found' -Evidence 'vswhere could not locate an installation with the MSVC x64 tools.' `
            -Recommendation 'Install Visual Studio 2026 with Desktop development with C++ and CMake.'))
    }
    else {
        $versions = if ($Context -and $Context.ContainsKey('ToolVersions')) { $Context.ToolVersions } else { $null }
        $compilerVersion = if ($versions) { $versions.Compiler } else { Get-OrcaExecutableVersion $vs.Compiler }
        $compilerPdbVersion = if ($versions) { $versions.CompilerPdb } else { Get-OrcaExecutableVersion $vs.CompilerPdb }
        $idePdbVersion = if ($versions) { $versions.IdePdb } else { Get-OrcaExecutableVersion $vs.IdePdb }
        if (-not $compilerVersion -or -not $compilerPdbVersion -or -not $idePdbVersion) {
            $findings.Add((New-OrcaDiagnosticFinding -Code 'VS-INCOMPLETE' -Severity Error `
                -Title 'Visual Studio C++ installation is incomplete' `
                -Evidence "Compiler: $compilerVersion; compiler PDB server: $compilerPdbVersion; IDE PDB server: $idePdbVersion." `
                -Recommendation 'Use Visual Studio Installer to repair the Desktop development with C++ workload.'))
        }
        elseif ($compilerVersion -ne $compilerPdbVersion -or $compilerPdbVersion -ne $idePdbVersion) {
            $findings.Add((New-OrcaDiagnosticFinding -Code 'VS-PDB-MISMATCH' -Severity Error `
                -Title 'Visual Studio compiler and PDB tools do not match' `
                -Evidence "cl.exe $compilerVersion; compiler mspdbsrv.exe $compilerPdbVersion; IDE mspdbsrv.exe $idePdbVersion." `
                -Recommendation 'Update or repair Visual Studio, then restart Windows before rebuilding.' `
                -Repair 'OpenVisualStudioInstaller' -RequiresConfirmation $true -RequiresRestart $true))
        }
    }

    if (Get-OrcaPendingRestartState -Context $Context) {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'RESTART-PENDING' -Severity Warning `
            -Title 'Windows has pending file replacements' `
            -Evidence 'Windows reports a pending restart or pending file rename operation.' `
            -Recommendation 'Restart Windows before rebuilding native C++ targets.' -RequiresRestart $true))
    }

    $freeSpace = Get-OrcaFreeSpaceBytes -RepoRoot $RepoRoot -Context $Context
    if ($null -ne $freeSpace -and $freeSpace -lt 15GB) {
        $severity = if ($freeSpace -lt 5GB) { 'Error' } else { 'Warning' }
        $findings.Add((New-OrcaDiagnosticFinding -Code 'SYSTEM-LOW-DISK' -Severity $severity `
            -Title 'The build drive is low on free space' `
            -Evidence ("The drive containing the repository has {0:N1} GB free." -f ($freeSpace / 1GB)) `
            -Recommendation 'Free at least 15 GB on the build drive, then retry. C++ object, PDB, and staging files can require substantial temporary space.'))
    }

    if ($RepoRoot.Length -ge 120 -and -not (Get-OrcaLongPathsEnabled -Context $Context)) {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'SYSTEM-LONG-PATHS' -Severity Warning `
            -Title 'This repository may exceed the Windows path limit' `
            -Evidence "Long-path support is disabled and the repository path is $($RepoRoot.Length) characters long." `
            -Recommendation 'Enable Win32 long paths through Windows policy, or move the repository closer to the drive root.'))
    }

    $runningProcesses = @(Get-OrcaRunningProcesses -Context $Context)
    if ($runningProcesses.Count) {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'SYSTEM-OUTPUT-IN-USE' -Severity Warning `
            -Title 'OrcaSlicer is running while build outputs may be replaced' `
            -Evidence "Running orca-slicer process IDs: $($runningProcesses -join ', ')." `
            -Recommendation 'Close those OrcaSlicer windows before rebuilding or deleting an output.'))
    }

    $pathOrder = Get-OrcaPathOrder -Context $Context
    if ($pathOrder.IsUnsafe) {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'PATH-CMAKE-ORDER' -Severity Error `
            -Title 'Strawberry Perl shadows the supported CMake' `
            -Evidence 'C:\Strawberry\c\bin appears before C:\Program Files\CMake\bin in PATH.' `
            -Recommendation 'Let the launcher reorder PATH for this build process.' -Repair 'NormalizeProcessPath'))
    }

    $launchTargets = if ($Context -and $Context.ContainsKey('LaunchTargets')) {
        @($Context.LaunchTargets)
    }
    else {
        @(Get-ChildItem -LiteralPath $RepoRoot -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^build(?:-|$)' } |
            ForEach-Object {
                foreach ($configuration in @('Release', 'RelWithDebInfo', 'Debug')) {
                    $candidate = Join-Path $_.FullName "src\$configuration\orca-slicer.exe"
                    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $candidate }
                }
            })
    }
    foreach ($target in $launchTargets) {
        $outputDirectory = Split-Path -Parent $target
        $missing = @()
        if (-not (Test-Path -LiteralPath (Join-Path $outputDirectory 'OrcaSlicer.dll') -PathType Leaf)) {
            $missing += 'OrcaSlicer.dll'
        }
        if (-not (Test-Path -LiteralPath (Join-Path $outputDirectory 'resources') -PathType Container)) {
            $missing += 'resources directory'
        }
        if ($missing.Count) {
            $findings.Add((New-OrcaDiagnosticFinding -Code 'LAUNCH-INCOMPLETE-OUTPUT' -Severity Error `
                -Title 'A local OrcaSlicer output is incomplete' `
                -Evidence "$target is missing: $($missing -join ', ')." `
                -Recommendation 'Run an application install build to stage runtime libraries and resources beside the executable.'))
        }
    }

    $text = Get-OrcaDiagnosticText -RepoRoot $RepoRoot -Context $Context
    if ($text -match '(?i)error C1902: Program database manager mismatch') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'BUILD-C1902' -Severity Error `
            -Title 'MSVC program database tools rejected the build' `
            -Evidence 'The newest build logs contain C1902: Program database manager mismatch.' `
            -Recommendation 'Restart after updating Visual Studio. If versions match and C1902 remains, rebuild generated outputs after confirmation.' `
            -Repair 'CleanGeneratedBuild' -RequiresConfirmation $true -RequiresRestart (Get-OrcaPendingRestartState -Context $Context)))
    }
    if ($text -match '(?i)LNK1248: image size .* exceeds maximum allowable size') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'BUILD-LNK1248' -Severity Error `
            -Title 'A generated library exceeded the MSVC size limit' `
            -Evidence 'The newest build logs contain LNK1248.' `
            -Recommendation 'Remove temporary /Z7 overrides and rebuild the affected generated target with normal /Zi settings.'))
    }
    if ($text -match '(?i)(C1060|C1076|out of heap space|out of memory|not enough memory|insufficient system resources)') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'BUILD-MEMORY' -Severity Error `
            -Title 'The build exhausted available memory' `
            -Evidence 'Recent build output reports compiler memory exhaustion or insufficient system resources.' `
            -Recommendation 'Close memory-heavy applications, reduce the build worker count, and retry the failed target.'))
    }
    if ($text -match '(?i)(not enough space on the disk|no space left on device|disk full|0x80070070)') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'BUILD-DISK-FULL' -Severity Error `
            -Title 'The build ran out of disk space' `
            -Evidence 'Recent build output reports a full disk or Windows error 0x80070070.' `
            -Recommendation 'Free space on both the repository drive and the Windows temporary-file drive, then rebuild.'))
    }
    if ($text -match '(?i)(LNK1104: cannot open file|MSB3021|MSB3027|access is denied|permission denied|cannot open .* for writing)') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'BUILD-OUTPUT-LOCKED' -Severity Error `
            -Title 'A build output is locked or not writable' `
            -Evidence 'Recent build output reports access denied, a copy retry, or a file that cannot be opened for writing.' `
            -Recommendation 'Close OrcaSlicer and Visual Studio instances using this build, then retry. If it persists, review antivirus quarantine or controlled-folder-access history.'))
    }
    if ($text -match '(?i)(does not match the generator used previously|NoConfigure build tree uses (generator|platform)|generator.*is different from the generator used previously)') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'BUILD-STALE-CMAKE' -Severity Error `
            -Title 'The build folder was configured for a different toolchain' `
            -Evidence 'CMake reports that the cached generator or platform does not match the requested build.' `
            -Recommendation 'Use the matching Visual Studio toolchain, or recreate only that generated build folder after confirmation.'))
    }
    if ($text -match '(?i)(Dependencies not found|OpenVDB could not be found|OCCT DLLs missing|pybind11 headers not found|bundled Python (executable|headers|library) not found|Gettext helper was not found)') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'BUILD-DEPENDENCIES' -Severity Error `
            -Title 'Required OrcaSlicer dependencies are missing' `
            -Evidence 'Recent configure or staging output names a required dependency asset that was not found.' `
            -Recommendation 'Build the dependency project for the same architecture and configuration, then rerun the application configure/build.'))
    }
    if ($text -match '(?i)(could not resolve host|failed to connect|SSL certificate problem|schannel.*failed|download failed|HTTP[^\r\n]*(403|404|429|5\d\d))') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'BUILD-NETWORK' -Severity Error `
            -Title 'A dependency download failed' `
            -Evidence 'Recent build output reports DNS, TLS, connection, or HTTP download failure.' `
            -Recommendation 'Check connectivity, proxy/VPN settings, and the named URL. Retry before deleting any successfully built dependencies.'))
    }
    if ($text -match '(?i)(Did you initialize submodules|No url found for submodule|submodule path .* not initialized)') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'BUILD-SUBMODULES' -Severity Error `
            -Title 'Git submodules are missing or uninitialized' `
            -Evidence 'Recent build output reports missing submodule content.' `
            -Recommendation 'Initialize and update the repository submodules, then retry configuration.'))
    }
    if ($text -match '(?i)(module could not be found|missing.*\.dll|0xc0000135)') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'LAUNCH-MISSING-DLL' -Severity Error `
            -Title 'OrcaSlicer is missing a runtime library' `
            -Evidence 'Recent logs report a missing DLL or Windows status 0xc0000135.' `
            -Recommendation 'Run an application install build so runtime libraries are copied beside orca-slicer.exe.'))
    }
    if ($text -match '(?i)(OpenGL[^\r\n]*(failed|not supported)|failed to create[^\r\n]*(OpenGL|GL) context|graphics driver[^\r\n]*(failed|unsupported))') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'LAUNCH-GRAPHICS' -Severity Error `
            -Title 'OrcaSlicer could not initialize graphics' `
            -Evidence 'Recent startup output reports an OpenGL context or graphics-driver failure.' `
            -Recommendation 'Install the current driver from the GPU manufacturer, restart Windows, and retry. Remote desktop and virtual machines may require hardware-acceleration support.'))
    }
    if ($text -match '(?i)(WebView2[^\r\n]*(not found|missing|failed)|WebView2Loader[^\r\n]*(failed|missing))') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'LAUNCH-WEBVIEW2' -Severity Error `
            -Title 'The Microsoft WebView2 runtime is unavailable' `
            -Evidence 'Recent startup output reports a missing or failed WebView2 runtime.' `
            -Recommendation 'Repair or install the Microsoft Edge WebView2 Runtime, then restart OrcaSlicer.'))
    }
    if ($text -match '(?i)ACCESS_VIOLATION' -and $text -match 'PresetComboBox::get_bmp') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'LAUNCH-PRESET-SELECTION' -Severity Error `
            -Title 'OrcaSlicer crashed while constructing the preset selector' `
            -Evidence 'The newest crash log contains ACCESS_VIOLATION in PresetComboBox::get_bmp.' `
            -Recommendation 'Rebuild with the preset-selection guard. Back up profiles before quarantining any malformed preset.'))
    }
    if ($text -match '(?i)(invalid version .* in config|can not find parent .* for config|Preset already present, not loading)') {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'PROFILE-INVALID' -Severity Warning `
            -Title 'User profiles contain invalid or conflicting presets' `
            -Evidence 'Recent OrcaSlicer logs report invalid versions, missing parents, or duplicate preset names.' `
            -Recommendation 'Back up the versioned OrcaSlicer data directory, then quarantine only the named preset files.' `
            -Repair 'BackupAndReviewProfiles' -RequiresConfirmation $true))
    }

    if ($findings.Count -eq 0) {
        $findings.Add((New-OrcaDiagnosticFinding -Code 'SYSTEM-READY' -Severity Info `
            -Title 'No known launcher or toolchain issue was detected' `
            -Evidence 'Prerequisites, PATH ordering, recent logs, and restart state passed the current checks.' `
            -Recommendation 'Build or launch OrcaSlicer. Run this check again if either operation fails.'))
    }
    return $findings.ToArray()
}

function Format-OrcaDiagnosticReport {
    param([Parameter(Mandatory = $true)][object[]] $Findings)
    return ($Findings | ForEach-Object {
        "[$($_.Severity)] $($_.Code): $($_.Title)`r`nEvidence: $($_.Evidence)`r`nNext step: $($_.Recommendation)"
    }) -join "`r`n`r`n"
}
