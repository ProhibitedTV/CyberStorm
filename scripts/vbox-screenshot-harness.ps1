# Dependency-free Windows PowerShell regression harness; no VM is started.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'vbox-common.ps1')

function Ensure-VmReadyForCapture {
    param([string]$Name, [string]$Context)
}
function Start-Sleep {
    param([int]$Seconds, [int]$Milliseconds)
    $script:sleepCalls++
}

# Exercise the real process wrapper before replacing it with the capture mock.
# A child PowerShell process emits a retryable lock error and exits nonzero.
$vbox = Join-Path $PSHOME 'powershell.exe'
$arguments = @('-NoProfile', '-NonInteractive', '-Command', "Write-Output 'already locked for a session'; exit 1")
foreach ($noRetry in @($true, $false)) {
    $script:sleepCalls = 0
    $failed = $false
    try {
        Invoke-VBoxManage -Arguments $arguments -Attempt 4 -TimeoutSeconds 20 -NoRetry:$noRetry | Out-Null
    } catch {
        $failed = $true
        if ($_.Exception.Message -notmatch 'already locked for a session') { throw }
    }
    $expectedSleeps = if ($noRetry) { 0 } else { 1 }
    if (-not $failed -or $script:sleepCalls -ne $expectedSleeps) {
        throw "Process retry policy failed: NoRetry=$noRetry, sleeps=$script:sleepCalls"
    }
}
Write-Host 'PASS: process retry policy (single attempt and normal lock retry)'

function Invoke-VBoxManage {
    param([string[]]$Arguments, [int]$TimeoutSeconds, [switch]$NoRetry)
    if (-not $NoRetry) { throw 'Capture must disable internal retries' }
    if ($Arguments[2] -ne 'screenshotpng') { throw 'Unexpected VM command' }
    $script:attempts++
    $path = $Arguments[3]
    if ($script:candidates -contains $path) { throw 'Reused capture path' }
    $script:candidates += $path
    switch ($script:mode) {
        'success' { [IO.File]::WriteAllText($path, 'fresh'); return }
        'retry' {
            if ($script:attempts -eq 1) {
                [IO.File]::WriteAllText($path, 'failed attempt')
                throw 'simulated command failure after output'
            }
            [IO.File]::WriteAllText($path, 'fresh')
            return
        }
        'failure' {
            [IO.File]::WriteAllText($path, 'failed attempt')
            throw 'simulated command failure after output'
        }
        'empty' { [IO.File]::WriteAllBytes($path, [byte[]]@()); return }
        'missing' { return }
        default { throw 'Unknown test mode' }
    }
}
function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$directory = Join-Path ([IO.Path]::GetTempPath()) ('cyberstorm screenshot test ' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $directory | Out-Null
try {
    $destination = Join-Path $directory 'evidence.png'
    foreach ($case in @('success', 'retry', 'failure', 'empty', 'missing')) {
        $script:mode = $case
        $script:attempts = 0
        $script:candidates = @()
        [IO.File]::WriteAllText($destination, 'stale evidence')
        $failed = $false
        try {
            Invoke-VmScreenshot -Name 'mock' -OutputPath $destination -Context $case
        } catch {
            $failed = $true
            Assert-True ($_.Exception.Message -match 'VM screenshot was not created') 'Unexpected error'
        }

        if ($case -in @('success', 'retry')) {
            Assert-True (-not $failed) "$case should succeed"
            Assert-True ([IO.File]::ReadAllText($destination) -eq 'fresh') "$case published stale output"
            $expected = if ($case -eq 'success') { 1 } else { 2 }
            Assert-True ($script:attempts -eq $expected) "$case incorrect attempt count"
        } else {
            Assert-True $failed "$case should fail"
            Assert-True (-not (Test-Path -LiteralPath $destination)) "$case left false evidence"
            Assert-True ($script:attempts -eq 5) "$case should exhaust bounded retries"
        }
        Assert-True (@(Get-ChildItem -LiteralPath $directory -Force -Filter '.vbox-capture-*.png').Count -eq 0) "$case leaked temporary files"
        Assert-True (@($script:candidates | Select-Object -Unique).Count -eq $script:attempts) "$case reused a candidate path"
        Write-Host "PASS: $case"
    }
} finally {
    Remove-Item -LiteralPath $directory -Recurse -Force
}
Write-Host 'All 5 screenshot publication cases and process retry checks passed.'
