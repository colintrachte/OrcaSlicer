$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'diagnostics.ps1')

function Assert-HasFinding {
    param([object[]] $Findings, [string] $Code)
    if (-not ($Findings | Where-Object { $_.Code -eq $Code })) {
        throw "Expected diagnostic finding $Code. Found: $($Findings.Code -join ', ')"
    }
}

$matchingTools = @{
    Compiler    = '14.51.36260.0'
    CompilerPdb = '14.51.36260.0'
    IdePdb      = '14.51.36260.0'
}
$fakePaths = [pscustomobject]@{
    Installation = 'C:\VisualStudio'
    Compiler      = 'C:\VisualStudio\cl.exe'
    CompilerPdb   = 'C:\VisualStudio\compiler-mspdbsrv.exe'
    IdePdb        = 'C:\VisualStudio\ide-mspdbsrv.exe'
    Installer     = 'C:\VisualStudio\setup.exe'
}

$healthyContext = @{
    VisualStudioPaths = $fakePaths
    ToolVersions      = $matchingTools
    PendingRestart    = $false
    Path              = 'C:\Program Files\CMake\bin;C:\Strawberry\c\bin;C:\Windows'
    DiagnosticText    = ''
    FreeSpaceBytes    = 30GB
    LongPathsEnabled  = $true
    RunningProcesses  = @()
}

$ready = @(Get-OrcaDiagnostics -RepoRoot $PSScriptRoot -Context $healthyContext)
Assert-HasFinding $ready 'SYSTEM-READY'

$toolMismatch = @(Get-OrcaDiagnostics -RepoRoot $PSScriptRoot -Context @{
    VisualStudioPaths = $fakePaths
    ToolVersions      = @{ Compiler = '14.51.2'; CompilerPdb = '14.51.2'; IdePdb = '14.51.1' }
    PendingRestart    = $true
    Path              = 'C:\Strawberry\c\bin;C:\Program Files\CMake\bin'
    DiagnosticText    = 'error C1902: Program database manager mismatch'
})
foreach ($code in @('VS-PDB-MISMATCH', 'RESTART-PENDING', 'PATH-CMAKE-ORDER', 'BUILD-C1902')) {
    Assert-HasFinding $toolMismatch $code
}

$launchFailure = @(Get-OrcaDiagnostics -RepoRoot $PSScriptRoot -Context @{
    VisualStudioPaths = $fakePaths
    ToolVersions      = $matchingTools
    PendingRestart    = $false
    Path              = 'C:\Program Files\CMake\bin;C:\Strawberry\c\bin'
    DiagnosticText    = @'
Exception Code :c0000005 ACCESS_VIOLATION
PresetComboBox::get_bmp
invalid version in config bad.json
Preset already present, not loading
'@
})
Assert-HasFinding $launchFailure 'LAUNCH-PRESET-SELECTION'
Assert-HasFinding $launchFailure 'PROFILE-INVALID'

$oversized = @(Get-OrcaDiagnostics -RepoRoot $PSScriptRoot -Context @{
    VisualStudioPaths = $fakePaths
    ToolVersions      = $matchingTools
    PendingRestart    = $false
    Path              = 'C:\Program Files\CMake\bin'
    DiagnosticText    = 'fatal error LNK1248: image size (1010D6C06) exceeds maximum allowable size (FFFFFFFF)'
})
Assert-HasFinding $oversized 'BUILD-LNK1248'

$anticipatedFailures = @(Get-OrcaDiagnostics -RepoRoot ('C:\' + ('nested\' * 20) + 'OrcaSlicer') -Context @{
    VisualStudioPaths = $fakePaths
    ToolVersions      = $matchingTools
    PendingRestart    = $false
    Path              = 'C:\Program Files\CMake\bin'
    FreeSpaceBytes    = 4GB
    LongPathsEnabled  = $false
    RunningProcesses  = @(101, 202)
    DiagnosticText    = @'
fatal error C1060: compiler is out of heap space
There is not enough space on the disk. 0x80070070
LINK : fatal error LNK1104: cannot open file 'OrcaSlicer.dll'
Error: generator does not match the generator used previously
OpenVDB could not be found
Could not resolve host: example.invalid
Did you initialize submodules?
OpenGL failed to create GL context: graphics driver unsupported
WebView2Loader failed: WebView2 runtime not found
'@
})
foreach ($code in @('SYSTEM-LOW-DISK', 'SYSTEM-LONG-PATHS', 'SYSTEM-OUTPUT-IN-USE',
        'BUILD-MEMORY', 'BUILD-DISK-FULL', 'BUILD-OUTPUT-LOCKED', 'BUILD-STALE-CMAKE',
        'BUILD-DEPENDENCIES', 'BUILD-NETWORK', 'BUILD-SUBMODULES', 'LAUNCH-GRAPHICS', 'LAUNCH-WEBVIEW2')) {
    Assert-HasFinding $anticipatedFailures $code
}

$incomplete = @(Get-OrcaDiagnostics -RepoRoot $PSScriptRoot -Context @{
    VisualStudioPaths = $fakePaths
    ToolVersions      = $matchingTools
    PendingRestart    = $false
    Path              = 'C:\Program Files\CMake\bin'
    DiagnosticText    = ''
    LaunchTargets     = @('C:\missing-output\orca-slicer.exe')
})
Assert-HasFinding $incomplete 'LAUNCH-INCOMPLETE-OUTPUT'

$originalPath = $env:Path
try {
    $env:Path = 'C:\Windows;C:\Strawberry\c\bin;C:\Program Files\CMake\bin'
    if (-not (Repair-OrcaProcessPath)) { throw 'Unsafe PATH was not repaired' }
    $order = Get-OrcaPathOrder
    if ($order.IsUnsafe -or $order.CMakeIndex -gt $order.StrawberryIndex) { throw 'CMake still follows Strawberry Perl' }
}
finally {
    $env:Path = $originalPath
}

$report = Format-OrcaDiagnosticReport $toolMismatch
if ($report -notmatch 'VS-PDB-MISMATCH' -or $report -notmatch 'Next step:') {
    throw 'Diagnostic report omitted actionable details'
}

'PASS: diagnostics detect toolchain, resource, cache, dependency, network, launch, and profile failures.'
