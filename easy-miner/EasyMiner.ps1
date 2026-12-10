# Coin Series Easy Miner v0.1 - experimental Windows GUI
# Windows PowerShell 5.1. No execution-policy or antivirus bypass.
param([switch]$SelfTest)
$ErrorActionPreference = 'Stop'
$coins = @('half','quarter','dime','nickel','cent')
$expected = '8f7cde745da88c341f22c60ffd0a1e4c7e6bebaa25ef09f3babcc09d3c4bf8b2'
$beacon = '00000000000000000000604cc2a86a91a1cb07c387f57f70efbc4a861a74dd23'
$zipUrl = 'https://github.com/sentodaimon/coin-series/releases/download/v1.0/coin-series-windows-kit-v1.0.zip'
$snapshotUrl = 'https://lopp.net/download/utxo-snapshot-height-840000.dat'
function Test-KitHash([string]$Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -eq $expected
}
function Get-DefaultThreads([int]$Count) {
    [Math]::Max(1,[int][Math]::Floor($Count / 2))
}
if ($SelfTest) {
    if ((Get-DefaultThreads 1) -ne 1 -or (Get-DefaultThreads 8) -ne 4) { throw 'Thread test failed' }
    if ($expected.Length -ne 64 -or $beacon.Length -ne 64) { throw 'Hash format test failed' }
    Write-Output 'Basic self-test passed (no network or mining).'
    return
}
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
# Separate workspace: never reuse an existing mainnet directory automatically.
$root = 'C:\CoinSeriesEasy'
$data = Join-Path $root 'mainnet'
$zip = Join-Path $root 'official-v1.0.zip'
$snapshot = Join-Path $root 'utxo-840000.dat'
$script:kit = $null
$script:miner = $null
$script:nodes = @()
$script:worker = $null
$script:busy = $false
$script:started = $false
$form = New-Object Windows.Forms.Form
$form.Text = 'Coin Series Easy Miner - experimental v0.1'
$form.Size = New-Object Drawing.Size(780,570)
$form.StartPosition = 'CenterScreen'
$form.MaximizeBox = $false
$label = New-Object Windows.Forms.Label
$label.SetBounds(20,15,720,48)
$label.Text = "Mine five coins with your CPU. Experimental software; no promised value. Your PC uses electricity and produces heat. Workspace: $root"
$form.Controls.Add($label)
$threads = New-Object Windows.Forms.NumericUpDown
$threads.SetBounds(160,75,80,28)
$threads.Minimum = 1
$threads.Maximum = [Environment]::ProcessorCount
$threads.Value = Get-DefaultThreads ([Environment]::ProcessorCount)
$form.Controls.Add($threads)
$tl = New-Object Windows.Forms.Label
$tl.SetBounds(20,78,140,25)
$tl.Text = 'CPU mining threads'
$form.Controls.Add($tl)
$consent = New-Object Windows.Forms.CheckBox
$consent.SetBounds(20,110,720,35)
$consent.Text = 'I agree to download ~10 GB and run unsigned official v1.0 software; mining uses electricity.'
$form.Controls.Add($consent)
$log = New-Object Windows.Forms.TextBox
$log.SetBounds(20,210,720,280)
$log.Multiline = $true
$log.ReadOnly = $true
$log.ScrollBars = 'Vertical'
$form.Controls.Add($log)
function Log([string]$Message) {
    $log.AppendText("$(Get-Date -Format HH:mm:ss) $Message" + [Environment]::NewLine)
}
function Button([string]$Text,[int]$X) {
    $b = New-Object Windows.Forms.Button
    $b.Text = $Text
    $b.SetBounds($X,155,170,42)
    $form.Controls.Add($b)
    return $b
}
$start = Button 'Prepare and mine' 20
$stop = Button 'Stop safely' 205
$status = Button 'Refresh status' 390
$backup = Button 'Open data folder' 575
function Assert-NoOtherNodes {
    if (Get-Process -Name bitcoind,cs-miner -ErrorAction SilentlyContinue) {
        throw 'Existing Bitcoin/Coin Series processes detected. Stop them yourself before starting this isolated workspace.'
    }
}
function Invoke-Cli([string]$Coin,[string[]]$Arguments) {
    $cli = Join-Path $script:kit 'bitcoin-cli.exe'
    $raw = & $cli "-datadir=$data" '-chain=main' "-coin=$Coin" '-rpcclienttimeout=5' @Arguments 2>$null
    if ($LASTEXITCODE -ne 0) { throw "RPC failed: $Coin $($Arguments[0])" }
    return ($raw -join [Environment]::NewLine)
}
function Stop-Owned {
    if ($script:miner -and -not $script:miner.HasExited) {
        # Only the process launched by this GUI, never all miners on the PC.
        $script:miner.Kill()
        if (-not $script:miner.WaitForExit(5000)) { throw 'Miner did not stop' }
    }
    foreach ($entry in @($script:nodes)) {
        if (-not $entry.Process.HasExited) {
            try { Invoke-Cli $entry.Coin @('stop') | Out-Null }
            catch { Log "Could not stop $($entry.Coin) via RPC; retry after node initialization." }
        }
    }
    $remaining = @($script:nodes | Where-Object { -not $_.Process.HasExited })
    $script:nodes = $remaining
    $script:started = $remaining.Count -gt 0
    Log 'Stop requested; refresh status before closing.'
}
# Long downloads and synchronization run in a separate PowerShell job.
$prepare = {
    param($root,$data,$zip,$snapshot,$zipUrl,$snapshotUrl,$expected,$beacon,$count)
    $ErrorActionPreference = 'Stop'
    Import-Module BitsTransfer
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    if ((Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize -lt 4194304) { throw 'At least 4 GiB RAM required (8 GiB recommended).' }
    if (-not [Environment]::Is64BitOperatingSystem) { throw '64-bit Windows required.' }
    if ((Get-PSDrive C).Free -lt 25GB -and -not (Test-Path $snapshot)) { throw 'At least 25 GB free on C: required.' }
    if ((Get-PSDrive C).Free -lt 5GB) { throw 'Insufficient remaining disk space.' }
    New-Item -ItemType Directory -Force -Path $root,$data | Out-Null
    function Download($url,$target) {
        if (Test-Path -LiteralPath $target) { return }
        $name = 'CoinSeriesEasy-' + [IO.Path]::GetFileName($target)
        $job = Get-BitsTransfer -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -eq $name } | Select-Object -First 1
        if (-not $job) { $job = Start-BitsTransfer -Source $url -Destination $target -DisplayName $name -Asynchronous }
        if ($job.JobState -in @('Suspended','TransientError')) { Resume-BitsTransfer -BitsJob $job -Asynchronous | Out-Null }
        while ($true) {
            $job = Get-BitsTransfer -Id $job.JobId
            if ($job.JobState -eq 'Transferred') { Complete-BitsTransfer -BitsJob $job; break }
            if ($job.JobState -in @('Error','Cancelled')) { throw "Download failed: $($job.ErrorDescription)" }
            if ($job.BytesTotal -gt 0) { Write-Output ("Download {0}: {1:N1}%" -f $name, (100*$job.BytesTransferred/$job.BytesTotal)) }
            Start-Sleep 3
        }
    }
    Download $zipUrl $zip
    if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $expected) { throw 'Official ZIP SHA256 mismatch. Do not execute. Inspect or remove the ZIP manually.' }
    Write-Output 'Official ZIP SHA256 matched pinned release digest.'
    $extract = Join-Path $root ('verified-' + [Guid]::NewGuid().ToString('N'))
    Expand-Archive -LiteralPath $zip -DestinationPath $extract
    $exe = @(Get-ChildItem -LiteralPath $extract -Recurse -File -Filter bitcoind.exe)
    if ($exe.Count -ne 1) { throw 'Unexpected official ZIP layout' }
    $kit = $exe[0].Directory.FullName
    foreach ($f in @('bitcoin-cli.exe','cs-miner.exe')) {
        if (-not (Test-Path -LiteralPath (Join-Path $kit $f))) { throw "Missing $f" }
    }
    Download $snapshotUrl $snapshot
    if ((Get-Item -LiteralPath $snapshot).Length -ne 9772098907) { throw 'Snapshot size mismatch; node must also verify the UTXO hash.' }
    $header = (Invoke-RestMethod "https://mempool.space/api/block/$beacon/header" -TimeoutSec 30).ToString().Trim()
    if ($header -notmatch '^[0-9a-fA-F]{160}$') { throw 'Invalid beacon header' }
    $bytes = [byte[]]::new(80)
    for ($i=0;$i -lt 80;$i++) { $bytes[$i] = [Convert]::ToByte($header.Substring(2*$i,2),16) }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $digest = $sha.ComputeHash($sha.ComputeHash($bytes)) } finally { $sha.Dispose() }
    [Array]::Reverse($digest)
    if ((-join ($digest | ForEach-Object {$_.ToString('x2')})) -ne $beacon) { throw 'Beacon hash mismatch' }
    [pscustomobject]@{ Kind='Prepared'; Kit=$kit; Header=$header; Threads=$count }
}
# Each stage remains responsive via a UI timer. No mining before all chains are synced.
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 1000
$script:phase = 'idle'
$script:deadline = [DateTime]::MinValue
$script:addresses = @{}
$script:threadCount = 1
$script:index = 0
function Fail([string]$Message) {
    Log "ERROR: $Message"
    $script:phase = 'idle'
    $script:busy = $false
    $start.Enabled = -not $script:started
    $threads.Enabled = $true
}
$start.Add_Click({
    try {
        if (-not $consent.Checked) { throw 'Explicit consent required.' }
        if ($script:busy -or $script:started) { throw 'Already running or preparing.' }
        Assert-NoOtherNodes
        $script:busy = $true
        $start.Enabled = $false
        $threads.Enabled = $false
        $script:phase = 'prepare'
        $script:worker = Start-Job -ScriptBlock $prepare -ArgumentList $root,$data,$zip,$snapshot,$zipUrl,$snapshotUrl,$expected,$beacon,([int]$threads.Value)
        Log 'Preparing official files. BITS supports resuming interrupted downloads.'
    } catch { Fail $_.Exception.Message }
})
$timer.Add_Tick({
    if (-not $script:busy) { return }
    try {
        if ($script:phase -eq 'prepare') {
            $items = @(Receive-Job -Job $script:worker -ErrorAction Stop)
            foreach ($item in $items) {
                if ($item.Kind -eq 'Prepared') {
                    Assert-NoOtherNodes
                    $script:kit = $item.Kit
                    $script:threadCount = $item.Threads
                    $script:addresses = @{}
                    $script:started = $true
                    foreach ($c in $coins) {
                        $p = Start-Process -FilePath (Join-Path $script:kit 'bitcoind.exe') -WorkingDirectory $script:kit -ArgumentList @("-datadir=$data",'-chain=main',"-coin=$c","-beaconheader=$($item.Header)","-claimsnapshot=$snapshot",'-addnode=coinseries.duckdns.org') -PassThru -WindowStyle Minimized
                        $script:nodes += [pscustomobject]@{Coin=$c;Process=$p}
                    }
                    $script:phase = 'sync'
                    $script:deadline = [DateTime]::UtcNow.AddHours(2)
                    $script:index = 0
                    Log 'Nodes started. Waiting for verified snapshot and synchronization.'
                } else { Log ([string]$item) }
            }
            if ($script:worker.State -eq 'Failed') { throw $script:worker.ChildJobs[0].JobStateInfo.Reason }
            if ($script:worker.State -eq 'Completed') {
                Remove-Job $script:worker
                $script:worker = $null
                if ($script:phase -eq 'prepare') { throw 'Preparation returned no result' }
            }
        } elseif ($script:phase -eq 'sync') {
            if ([DateTime]::UtcNow -gt $script:deadline) { throw 'Synchronization timeout; mining NOT started.' }
            if (@($script:nodes | Where-Object {$_.Process.HasExited}).Count -gt 0) { throw 'A node exited; mining NOT started.' }
            $c = $coins[$script:index]
            try {
                $info = Invoke-Cli $c @('getblockchaininfo') | ConvertFrom-Json
                $peers = [int](Invoke-Cli $c @('getconnectioncount'))
                if ($peers -lt 1 -or $info.blocks -lt 1 -or $info.blocks -lt $info.headers -or $info.initialblockdownload -eq $true) { return }
                $loaded = @(Invoke-Cli $c @('listwallets') | ConvertFrom-Json)
                if ($loaded -notcontains 'w') {
                    try { Invoke-Cli $c @('loadwallet','w') | Out-Null }
                    catch { Invoke-Cli $c @('createwallet','w') | Out-Null }
                }
                $address = Invoke-Cli $c @('-rpcwallet=w','getnewaddress')
                if ($address -notmatch '^(hf|qt|dm|nk|ct)1[a-z0-9]+$') { throw 'Unexpected reward address' }
                $script:addresses[$c] = $address
                Log "$c ready at height $($info.blocks)"
                $script:index++
            } catch { return }
            if ($script:index -eq $coins.Count) {
                # Recheck all five chains immediately before mining.
                foreach ($chain in $coins) {
                    $info = Invoke-Cli $chain @('getblockchaininfo') | ConvertFrom-Json
                    if ($info.blocks -lt 1 -or $info.blocks -lt $info.headers -or $info.initialblockdownload -eq $true -or [int](Invoke-Cli $chain @('getconnectioncount')) -lt 1) {
                        $script:index = 0; return
                    }
                }
                $args = @('--chain','main','--datadir',$data,'--threads',$script:threadCount)
                foreach ($chain in $coins) { $args += @('--coin',"$chain=$($script:addresses[$chain])") }
                $script:miner = Start-Process -FilePath (Join-Path $script:kit 'cs-miner.exe') -WorkingDirectory $script:kit -ArgumentList $args -PassThru -WindowStyle Minimized -RedirectStandardOutput (Join-Path $data 'easy-miner-out.log') -RedirectStandardError (Join-Path $data 'easy-miner-err.log')
                try { $script:miner.PriorityClass = 'BelowNormal' } catch { Log 'Could not set miner priority.' }
                $script:phase = 'mining'
                $script:busy = $false
                Log 'Miner process launched. Use Refresh status to check operation.'
            }
        }
    } catch { Fail $_.Exception.Message }
})
$stop.Add_Click({
    try {
        $script:busy = $false
        $script:phase = 'idle'
        if ($script:worker) { Stop-Job $script:worker; Remove-Job $script:worker -Force; $script:worker = $null }
        Stop-Owned
        $start.Enabled = -not $script:started
        $threads.Enabled = $true
        Log 'Download jobs may remain in BITS for resume.'
    } catch { Fail $_.Exception.Message }
})
$status.Add_Click({
    try {
        if ($script:busy) { Log 'Preparation/synchronization in progress.'; return }
        if ($script:miner) { Log "Miner process alive: $(-not $script:miner.HasExited)" }
        foreach ($entry in $script:nodes) {
            if ($entry.Process.HasExited) { continue }
            $c = $entry.Coin
            try {
                $height = Invoke-Cli $c @('getblockcount')
                $balance = Invoke-Cli $c @('-rpcwallet=w','getbalances') | ConvertFrom-Json
                Log "$c height=$height spendable=$($balance.mine.trusted) immature=$($balance.mine.immature)"
            } catch { Log "$c RPC unavailable" }
        }
        $script:nodes = @($script:nodes | Where-Object {-not $_.Process.HasExited})
        if ($script:nodes.Count -eq 0 -and (-not $script:miner -or $script:miner.HasExited)) { $script:started=$false; $start.Enabled=$true }
    } catch { Log $_.Exception.Message }
})
$backup.Add_Click({
    if (Test-Path $data) { Start-Process explorer.exe $data }
    Log 'For wallet encryption and consistent wallet backups use the official wallet guide. Do not copy live wallet files.'
})
$form.Add_FormClosing({
    param($sender,$e)
    if ($script:busy -or @($script:nodes | Where-Object {-not $_.Process.HasExited}).Count -gt 0 -or ($script:miner -and -not $script:miner.HasExited)) {
        $e.Cancel = $true
        Log 'Stop safely and wait for all nodes to exit before closing.'
    }
})
$timer.Start()
try { [void]$form.ShowDialog() } finally { $timer.Stop(); $timer.Dispose(); $form.Dispose() }
