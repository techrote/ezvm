Add-EzVmTest -Name 'SSH: expected generation refuses a stale start before tooling, key or seed side effects' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'ready generation guard'
    try {
        $intent = New-EzVmPortabilityIdentityTestIntent
        $runtimePaths = Get-EzVmInstanceRuntimePaths -Root $root -InstanceName $intent.name
        [void][IO.Directory]::CreateDirectory($runtimePaths.Directory)
        $sshPaths = Get-EzVmSshPaths -Root $root -InstanceName $intent.name
        & (Get-Module EzVm) {
            param($path, $value)
            Write-EzVmJson -Path $path -Value $value -SchemaVersion 2
        } $runtimePaths.Intent $intent
        $preimage = [IO.File]::ReadAllText($runtimePaths.Intent)
        $blockedTools = [pscustomobject]@{ Valid = $false; Reason = 'fixture tool boundary' }
        foreach ($generation in @(('c' * 32), '', $null)) {
            Assert-EzVmThrows {
                Start-EzVmReadyInstance -Root $root -InstanceName $intent.name -ExpectedIdentityGeneration $generation -Tooling $blockedTools
            } 'identity generation changed' | Out-Null
        }
        Assert-EzVmEqual -Actual ([IO.File]::ReadAllText($runtimePaths.Intent)) -Expected $preimage
        Assert-EzVmTrue -Condition (-not [IO.File]::Exists($runtimePaths.Runtime))
        Assert-EzVmTrue -Condition (-not [IO.File]::Exists($sshPaths.AccessState))
        Assert-EzVmTrue -Condition (-not [IO.Directory]::Exists($sshPaths.KeysDirectory))
        Assert-EzVmTrue -Condition (-not [IO.Directory]::Exists($runtimePaths.Logs))
        # A matching optional guard must continue to the ordinary prerequisite
        # boundary. This deliberately unavailable tooling prevents a real launch.
        Assert-EzVmThrows {
            Start-EzVmReadyInstance -Root $root -InstanceName $intent.name -ExpectedIdentityGeneration $intent.identityGeneration -Tooling $blockedTools
        } 'fixture tool boundary' | Out-Null
        Assert-EzVmThrows {
            Start-EzVmReadyInstance -Root $root -InstanceName $intent.name -Tooling $blockedTools
        } 'fixture tool boundary' | Out-Null
    }
    finally { Remove-EzVmTestDirectory -Path $root }
}

Add-EzVmTest -Name 'SSH: expected generation cannot authorize a legacy intent without a generation' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'ready legacy generation'
    try {
        $intent = New-EzVmSshTestIntent
        $runtimePaths = Get-EzVmInstanceRuntimePaths -Root $root -InstanceName $intent.name
        [void][IO.Directory]::CreateDirectory($runtimePaths.Directory)
        & (Get-Module EzVm) {
            param($path, $value)
            Write-EzVmJson -Path $path -Value $value -SchemaVersion 1
        } $runtimePaths.Intent $intent
        $preimage = [IO.File]::ReadAllText($runtimePaths.Intent)
        Assert-EzVmThrows {
            Start-EzVmReadyInstance -Root $root -InstanceName $intent.name -ExpectedIdentityGeneration ('b' * 32) -Tooling ([pscustomobject]@{ Valid = $false; Reason = 'fixture tool boundary' })
        } 'identity generation changed' | Out-Null
        Assert-EzVmEqual -Actual ([IO.File]::ReadAllText($runtimePaths.Intent)) -Expected $preimage
        Assert-EzVmTrue -Condition (-not [IO.File]::Exists($runtimePaths.Runtime))
    }
    finally { Remove-EzVmTestDirectory -Path $root }
}
