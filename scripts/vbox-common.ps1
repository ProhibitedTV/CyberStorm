function Test-VBoxBootstrapFailureMessage {
    param(
        [AllowNull()]
        [string]$Message
    )

    if ([string]::IsNullOrWhiteSpace($Message)) {
        return $false
    }

    return ($Message -match 'CO_E_SERVER_EXEC_FAILURE|Failed to create the VirtualBox object|RPC server is unavailable|VBoxManage timed out')
}

function Test-VBoxTransientLockMessage {
    param(
        [AllowNull()]
        [string]$Message
    )

    if ([string]::IsNullOrWhiteSpace($Message)) {
        return $false
    }

    return ($Message -match 'already locked for a session|being unlocked|VBOX_E_INVALID_OBJECT_STATE')
}

function Test-VBoxEnvironmentFailureMessage {
    param(
        [AllowNull()]
        [string]$Message
    )

    if ([string]::IsNullOrWhiteSpace($Message)) {
        return $false
    }

    return ($Message -match 'CO_E_SERVER_EXEC_FAILURE|Failed to create the VirtualBox object|RPC server is unavailable|VBoxManage timed out|VBoxManage\.exe was not found|VM ''.+'' never reached a capture-ready running state|VM screenshot was not created|VBox log was not found after|Deploy script failed for VM|Could not find a registered machine named|VBOX_E_OBJECT_NOT_FOUND|already locked for a session|being unlocked|VBOX_E_INVALID_OBJECT_STATE')
}

function Get-VBoxFailureKind {
    param(
        [AllowNull()]
        [string]$Message
    )

    if (Test-VBoxEnvironmentFailureMessage -Message $Message) {
        return 'ENVIRONMENT'
    }

    return 'CONTENT'
}

function Restart-VBoxBootstrapServices {
    $previousErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & taskkill /F /IM VBoxSVC.exe /IM VBoxHeadless.exe /IM VirtualBoxVM.exe *>$null
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
}

function ConvertTo-VBoxArgumentString {
    param([string[]]$Arguments)

    $escapedArguments = foreach ($argument in @($Arguments)) {
        if ($null -eq $argument -or $argument.Length -eq 0) {
            '""'
            continue
        }

        if ($argument -notmatch '[\s"]') {
            $argument
            continue
        }

        $escaped = $argument -replace '(\\*)"', '$1$1\"'
        $escaped = $escaped -replace '(\\+)$', '$1$1'
        '"' + $escaped + '"'
    }

    return [string]::Join(' ', $escapedArguments)
}

function Invoke-VBoxManage {
    param(
        [string[]]$Arguments,
        [int]$Attempt = 0,
        [int]$TimeoutSeconds = 30,
        [switch]$NoRetry
    )

    $capturedLines = New-Object 'System.Collections.Generic.List[string]'
    $process = $null
    $stdoutTask = $null
    $stderrTask = $null
    $timedOut = $false
    $exitCode = $null

    try {
        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = $vbox
        $startInfo.Arguments = ConvertTo-VBoxArgumentString -Arguments $Arguments
        $startInfo.UseShellExecute = $false
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.CreateNoWindow = $true

        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $startInfo
        $null = $process.Start()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()

        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            $timedOut = $true
            try {
                $process.Kill()
            } catch {
            }
            $process.WaitForExit()
        }

        $stdoutText = $stdoutTask.GetAwaiter().GetResult()
        $stderrText = $stderrTask.GetAwaiter().GetResult()
        foreach ($line in @($stdoutText -split "\r?\n")) {
            if (-not [string]::IsNullOrWhiteSpace($line)) {
                $capturedLines.Add($line)
            }
        }
        foreach ($line in @($stderrText -split "\r?\n")) {
            if (-not [string]::IsNullOrWhiteSpace($line)) {
                $capturedLines.Add($line)
            }
        }
        $exitCode = $process.ExitCode
    } finally {
        if ($process) {
            $process.Dispose()
        }
    }

    if ($timedOut) {
        $capturedLines.Insert(0, ("VBoxManage timed out after {0}s: {1}" -f $TimeoutSeconds, ($Arguments -join ' ')))
    } elseif ($null -ne $exitCode -and $exitCode -eq 0) {
        return $capturedLines.ToArray()
    }

    $message = $capturedLines -join [Environment]::NewLine
    if (-not $NoRetry -and $Attempt -lt 5 -and (Test-VBoxTransientLockMessage -Message $message)) {
        Start-Sleep -Seconds (1 + $Attempt)
        return Invoke-VBoxManage -Arguments $Arguments -Attempt ($Attempt + 1) -TimeoutSeconds $TimeoutSeconds
    }

    if (-not $NoRetry -and $Attempt -lt 3 -and (Test-VBoxBootstrapFailureMessage -Message $message)) {
        Restart-VBoxBootstrapServices
        Start-Sleep -Seconds (2 + ($Attempt * 3))
        return Invoke-VBoxManage -Arguments $Arguments -Attempt ($Attempt + 1) -TimeoutSeconds $TimeoutSeconds
    }

    throw ("VBoxManage failed: {0}`n{1}" -f ($Arguments -join ' '), $message)
}

function Invoke-VBoxPreflight {
    param(
        [string]$Context = 'vbox preflight'
    )

    try {
        Invoke-VBoxManage -Arguments @('list', 'vms') -TimeoutSeconds 20 | Out-Null
    } catch {
        throw ("VBox preflight failed ({0})`n{1}" -f $Context, $_.Exception.Message)
    }
}

function Get-VBoxMachineInfoLines {
    param(
        [string]$Name,
        [string]$Context = 'showvminfo'
    )

    try {
        return (Invoke-VBoxManage -Arguments @('showvminfo', $Name, '--machinereadable') -TimeoutSeconds 20)
    } catch {
        throw ("VBox substep failed ({0})`n{1}" -f $Context, $_.Exception.Message)
    }
}

function Get-VmState {
    param(
        [string]$Name,
        [string]$Context = 'vm state probe'
    )

    $infoLines = Get-VBoxMachineInfoLines -Name $Name -Context $Context
    $stateLine = $infoLines | Where-Object { $_ -match '^VMState=' } | Select-Object -First 1
    if ($stateLine -and $stateLine -match '^VMState="?([^"]+)"?$') {
        return $Matches[1]
    }

    return 'unknown'
}

function Ensure-VmReadyForCapture {
    param(
        [string]$Name,
        [string]$Context = 'capture-ready probe'
    )

    for ($attempt = 0; $attempt -lt 10; $attempt++) {
        $state = Get-VmState -Name $Name -Context ("{0} (attempt {1})" -f $Context, ($attempt + 1))
        if ($state -eq 'running') {
            return
        }

        if ($state -eq 'paused') {
            Invoke-VBoxManage -Arguments @('controlvm', $Name, 'resume') -TimeoutSeconds 20 | Out-Null
        }

        Start-Sleep -Milliseconds 500
    }

    throw ("VM '{0}' never reached a capture-ready running state." -f $Name)
}

function Invoke-VmScreenshot {
    param(
        [string]$Name,
        [string]$OutputPath,
        [string]$Context = 'vm screenshot'
    )

    # Never publish evidence from a failed capture or an earlier invocation.
    # Each attempt uses a private PNG in the destination directory.
    $destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
    $directory = [IO.Path]::GetDirectoryName($destination)
    if (Test-Path -LiteralPath $destination) {
        Remove-Item -LiteralPath $destination -Force -ErrorAction Stop
    }

    $lastFailure = 'No screenshot was produced.'
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        $candidate = Join-Path $directory ('.vbox-capture-{0}.png' -f [Guid]::NewGuid().ToString('N'))
        try {
            Ensure-VmReadyForCapture -Name $Name -Context ("{0} capture-ready probe" -f $Context)
            # Only the outer loop may retry captures: internal retries would reuse
            # the candidate and could accept bytes written by a failed command.
            Invoke-VBoxManage -Arguments @('controlvm', $Name, 'screenshotpng', $candidate) -TimeoutSeconds 45 -NoRetry | Out-Null

            # Only inspect output after VBoxManage returns successfully.
            for ($fileAttempt = 0; $fileAttempt -lt 20; $fileAttempt++) {
                if ((Test-Path -LiteralPath $candidate -PathType Leaf) -and
                    (Get-Item -LiteralPath $candidate).Length -gt 0) {
                    [IO.File]::Move($candidate, $destination)
                    return
                }
                Start-Sleep -Milliseconds 250
            }
            $lastFailure = 'VBoxManage returned successfully but produced no nonempty screenshot.'
        } catch {
            $lastFailure = $_.Exception.Message
        } finally {
            if (Test-Path -LiteralPath $candidate) {
                Remove-Item -LiteralPath $candidate -Force -ErrorAction Stop
            }
        }

        if ($attempt -lt 4) {
            Start-Sleep -Seconds 1
        }
    }

    throw ("VM screenshot was not created: {0} ({1}): {2}" -f $OutputPath, $Context, $lastFailure)
}

function Stop-VmIfRunning {
    param([string]$Name)

    try {
        $state = Get-VmState -Name $Name -Context ("poweroff probe ({0})" -f $Name)
    } catch {
        return
    }

    if ($state -ne 'running' -and $state -ne 'paused' -and $state -ne 'stuck') {
        return
    }

    try {
        Invoke-VBoxManage -Arguments @('controlvm', $Name, 'poweroff') | Out-Null
    } catch {
    }

    for ($attempt = 0; $attempt -lt 10; $attempt++) {
        Start-Sleep -Seconds 1
        try {
            $state = Get-VmState -Name $Name -Context ("poweroff wait ({0})" -f $Name)
        } catch {
            return
        }

        if ($state -ne 'running' -and $state -ne 'paused' -and $state -ne 'stuck') {
            return
        }
    }

    Restart-VBoxBootstrapServices
    Start-Sleep -Seconds 2
}

function Start-HeadlessVm {
    param(
        [string]$Name,
        [string]$Context = 'startvm'
    )

    try {
        Invoke-VBoxManage -Arguments @('startvm', $Name, '--type', 'headless') | Out-Null
    } catch {
        throw ("VBox substep failed ({0})`n{1}" -f $Context, $_.Exception.Message)
    }
    Start-Sleep -Seconds 2
}

function Invoke-DeployVm {
    param([string]$Name)

    & powershell -ExecutionPolicy Bypass -File $DeployScriptPath -VmName $Name | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw ("Deploy script failed for VM '{0}'." -f $Name)
    }
}

function Test-VmNeedsEnhancedRedeploy {
    param(
        [string]$Name,
        [string]$Context = 'redeploy probe'
    )

    $infoLines = Get-VBoxMachineInfoLines -Name $Name -Context $Context
    $infoText = $infoLines -join [Environment]::NewLine

    if ($infoText -match 'boot1="floppy"') {
        return $true
    }

    if ($infoText -match 'cyberstorm\.vfd') {
        return $true
    }

    if ($infoText -notmatch 'cyberstorm\.(img|vdi)') {
        return $true
    }

    return $false
}

function Ensure-VmRegistered {
    param(
        [string]$Name,
        [string]$Context = 'vm registration'
    )

    Invoke-VBoxPreflight -Context $Context

    try {
        Get-VBoxMachineInfoLines -Name $Name -Context ("{0} showvminfo" -f $Context) | Out-Null
    } catch {
        if ($_.Exception.Message -match 'Could not find a registered machine named|VBOX_E_OBJECT_NOT_FOUND') {
            Invoke-DeployVm -Name $Name
            return
        }

        throw
    }

    if (Test-VmNeedsEnhancedRedeploy -Name $Name -Context ("{0} redeploy probe" -f $Context)) {
        Invoke-DeployVm -Name $Name
    }
}
