Add-EzVmTest -Name 'Readiness pacing: slow pending probes yield guest time while NoCloud continues to answer' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'readiness pacing'
    $server = $null
    $client = $null
    try {
        $intent = New-EzVmPortabilityIdentityTestIntent
        $access = New-EzVmSshTestAccess -Root $root -Intent $intent
        $launch = New-EzVmSshTestLaunch -Root $root -Intent $intent -Access $access
        $proof = New-EzVmSshTestProbe -IdentityBase64 (ConvertTo-EzVmSshTestBase64 (New-EzVmSshTestIdentityJson -Intent $intent))
        $server = Start-EzVmSeedServer -UserData 'paced seed fixture' -MetaData 'fixture' -TimeoutSeconds 15
        $client = New-Object Net.Sockets.TcpClient
        $client.Connect('127.0.0.1', $server.Port)
        $stream = $client.GetStream()
        $module = Get-Module EzVm
        $observed = & $module {
            param($r, $i, $a, $output, $processProvider, $seed, $socket)
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $state = [pscustomobject]@{ Calls = 0; FirstEnd = 0.0; QuietMilliseconds = 0.0; SeedBeforeRetry = $false; Access = $null }
            $pending = 'EZVM_GUEST_IDENTITY_PENDING=' + (Get-EzVmGuestCloudInstanceId -Intent $i)
            $runner = {
                param($exe, $arguments, $timeout)
                $state.Calls++
                if ($state.Calls -eq 1) {
                    $request = [Text.Encoding]::ASCII.GetBytes("GET /user-data HTTP/1.1`r`nHost: seed.local`r`n`r`n")
                    $socket.Write($request, 0, $request.Length)
                    $socket.Flush()
                    Start-Sleep -Milliseconds 300
                    $state.FirstEnd = $clock.Elapsed.TotalMilliseconds
                    return [pscustomobject]@{ ExitCode = 75; StdOut = $pending; StdErr = '' }
                }
                $state.QuietMilliseconds = $clock.Elapsed.TotalMilliseconds - $state.FirstEnd
                $state.SeedBeforeRetry = $seed.RequestCount -eq 1 -and $socket.DataAvailable
                return [pscustomobject]@{ ExitCode = 0; StdOut = $output; StdErr = '' }
            }.GetNewClosure()
            $state.Access = Wait-EzVmSshReady -Root $r -InstanceName $i.name -Intent $i -Access $a -Identity ([pscustomobject]@{ PrivateKey = 'fixture' }) -Tooling ([pscustomobject]@{ Ssh = 'fixture' }) -SeedServer $seed -TimeoutSeconds 8 -PortProbe { $true } -HostKeyScanner { '[127.0.0.1]:22001 ssh-ed25519 BBBB' } -SshRunner $runner -ProcessProvider $processProvider
            $clock.Stop()
            return $state
        } $root $intent $access $proof $launch.ProcessProvider $server $stream
        Assert-EzVmEqual -Actual $observed.Calls -Expected 2
        Assert-EzVmTrue -Condition ($observed.QuietMilliseconds -ge 550) -Message 'A slow pending SSH attempt must yield guest CPU time before another attempt.'
        Assert-EzVmTrue -Condition $observed.SeedBeforeRetry -Message 'Quiet SSH intervals must continue to service the live NoCloud connection.'
        Assert-EzVmEqual -Actual $observed.Access.state -Expected 'READY'
        $response = Read-EzVmSeedHttpFixtureResponse -Stream $stream
        Assert-EzVmTrue -Condition ($response.EndsWith('paced seed fixture', [StringComparison]::Ordinal))
    }
    finally {
        if ($null -ne $client) { $client.Dispose() }
        if ($null -ne $server) { Stop-EzVmSeedServer -Server $server }
        Remove-EzVmTestDirectory -Path $root
    }
}

Add-EzVmTest -Name 'Readiness pacing: a quiet interval cannot renew the parent deadline or promote stale trust' -ScriptBlock {
    $root = New-EzVmCheckoutFixture -Prefix 'readiness paced deadline'
    try {
        $intent = New-EzVmPortabilityIdentityTestIntent
        $access = New-EzVmSshTestAccess -Root $root -Intent $intent
        $launch = New-EzVmSshTestLaunch -Root $root -Intent $intent -Access $access
        $proof = New-EzVmSshTestProbe -IdentityBase64 (ConvertTo-EzVmSshTestBase64 (New-EzVmSshTestIdentityJson -Intent $intent))
        $paths = Get-EzVmSshPaths -Root $root -InstanceName $intent.name
        [void][IO.Directory]::CreateDirectory($paths.KnownHostsDirectory)
        $oldTrust = "[127.0.0.1]:22001 ssh-ed25519 AAAA`n"
        [IO.File]::WriteAllText($paths.InstanceKnownHosts, $oldTrust)
        $module = Get-Module EzVm
        $observed = & $module {
            param($r, $i, $a, $output, $processProvider)
            $state = [pscustomobject]@{ Calls = 0; Error = ''; Ready = $null; ElapsedSeconds = 0.0 }
            $pending = 'EZVM_GUEST_IDENTITY_PENDING=' + (Get-EzVmGuestCloudInstanceId -Intent $i)
            $runner = {
                param($exe, $arguments, $timeout)
                $state.Calls++
                if ($state.Calls -eq 1) {
                    Start-Sleep -Milliseconds 600
                    return [pscustomobject]@{ ExitCode = 75; StdOut = $pending; StdErr = '' }
                }
                return [pscustomobject]@{ ExitCode = 0; StdOut = $output; StdErr = '' }
            }.GetNewClosure()
            $clock = [Diagnostics.Stopwatch]::StartNew()
            try {
                $state.Ready = Wait-EzVmSshReady -Root $r -InstanceName $i.name -Intent $i -Access $a -Identity ([pscustomobject]@{ PrivateKey = 'fixture' }) -Tooling ([pscustomobject]@{ Ssh = 'fixture' }) -TimeoutSeconds 30 -DeadlineUtc ([DateTime]::UtcNow.AddSeconds(2)) -PortProbe { $true } -HostKeyScanner { '[127.0.0.1]:22001 ssh-ed25519 BBBB' } -SshRunner $runner -ProcessProvider $processProvider
            }
            catch { $state.Error = $_.Exception.Message }
            $state.ElapsedSeconds = $clock.Elapsed.TotalSeconds
            $clock.Stop()
            return $state
        } $root $intent $access $proof $launch.ProcessProvider
        Assert-EzVmEqual -Actual $observed.Calls -Expected 1
        Assert-EzVmEqual -Actual $observed.Ready -Expected $null
        Assert-EzVmTrue -Condition ($observed.Error -match 'did not reach authenticated SSH READY')
        Assert-EzVmTrue -Condition ($observed.ElapsedSeconds -lt 5) -Message 'Quiet intervals remain subordinate to the two-second parent deadline.'
        Assert-EzVmEqual -Actual (Read-EzVmJson -Path $paths.AccessState -SchemaVersion 2).state -Expected 'PROVISIONING'
        Assert-EzVmEqual -Actual ([IO.File]::ReadAllText($paths.InstanceKnownHosts)) -Expected $oldTrust
        Assert-EzVmEqual -Actual @(Get-ChildItem -LiteralPath $paths.KnownHostsDirectory -Filter '*.candidate' -File -Force).Count -Expected 0
    }
    finally { Remove-EzVmTestDirectory -Path $root }
}
