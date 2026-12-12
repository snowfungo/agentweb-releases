#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('stable','beta')][string]$Channel,
    [ValidatePattern('^\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?$')][string]$Version,
    [string]$Mirror,
    [ValidateRange(1,65535)][int]$Port,
    [string]$Offline,
    [switch]$Lite,
    [switch]$NoService,
    [switch]$MigrateSource,
    [switch]$Rollback
)
$ErrorActionPreference = 'Stop'
$publicKey = @'
-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAnULdK1yX5g9fWs5caOr5mQ996XlUGcwO3WMChdENIWQ=
-----END PUBLIC KEY-----
'@
$pages = 'https://snowfungo.github.io/agentweb-releases'
$releases = 'https://github.com/snowfungo/agentweb-releases'
$root = Join-Path $env:LOCALAPPDATA 'agentweb\binary'
$current = Join-Path $root 'current'
$exe = Join-Path $current 'agentweb.exe'
$record = Join-Path $root 'install.json'
$backup = Join-Path $root 'previous'
$work = Join-Path $root ([guid]::NewGuid().ToString())
$names = 'agentweb','agentweb-host'
$user = [Security.Principal.WindowsIdentity]::GetCurrent()
$powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$utf8 = [Text.UTF8Encoding]::new($false)

function Read-JsonFile($path) {
    [IO.File]::ReadAllText($path) | ConvertFrom-Json
}

function Get-ReleaseFile($url, $file, [long]$limit) {
    $dest = Join-Path $work $file
    if ($limit -lt 1 -or $limit -gt 512MB) { throw "Invalid asset size for $file" }
    if ($Offline) {
        $local = Get-Item -LiteralPath (Join-Path $Offline $file)
        if ($local.Length -gt $limit) { throw "Oversized offline file $file" }
        [IO.File]::Copy($local.FullName, $dest)
    } else {
        Write-Host "Downloading $url"
        & curl.exe -q --proto '=https' --proto-redir '=https' -fsSL --connect-timeout 20 --max-time 1200 --max-filesize $limit --output $dest $url
        if ($LASTEXITCODE -ne 0) { throw "Failed to download $file" }
    }
    if ((Get-Item -LiteralPath $dest).Length -gt $limit) { throw "Oversized file $file" }
}

function Get-Manifest {
    $url = if ($Mirror) {
        if ($Version) { "$Mirror/versions/$Version.json" } else { "$Mirror/channels/$Channel.json" }
    } elseif ($Version) {
        "$releases/releases/download/v$Version/manifest.json"
    } elseif ($Channel -eq 'beta') {
        "$pages/channels/beta.json"
    } else {
        "$releases/releases/latest/download/manifest.json"
    }
    Get-ReleaseFile $url 'manifest.json' 1MB
    $envelope = Read-JsonFile "$work\manifest.json"
    $data = [Convert]::FromBase64String($envelope.payload)
    $signature = [Convert]::FromBase64String($envelope.signature)
    if ($signature.Length -ne 64) { throw 'Invalid signature length' }
    [IO.File]::WriteAllBytes("$work\payload", $data)
    [IO.File]::WriteAllBytes("$work\signature", $signature)
    [IO.File]::WriteAllText("$work\key.pem", $publicKey + "`n", $utf8)
    $openssl = (Get-Command openssl.exe -ErrorAction SilentlyContinue).Source
    $verifier = $null
    foreach ($path in @($openssl, "$env:ProgramFiles\Git\usr\bin\openssl.exe", "$env:ProgramFiles\Git\mingw64\bin\openssl.exe", "$env:LOCALAPPDATA\Programs\Git\usr\bin\openssl.exe")) {
        if ($path -and (Test-Path -LiteralPath $path) -and ((& $path version) -match '^OpenSSL 3\.')) {
            $verifier = $path
            break
        }
    }
    if ($verifier) {
        & $verifier pkeyutl -verify -pubin -inkey "$work\key.pem" -rawin -in "$work\payload" -sigfile "$work\signature" | Out-Null
    } elseif (Get-Command node.exe -ErrorAction SilentlyContinue) {
        # An existing source installation already has a Node runtime.
        & node.exe -e "const fs=require('node:fs'), [d,k,s]=process.argv.slice(1).map(f=>fs.readFileSync(f));process.exit(require('node:crypto').verify(null,d,k,s)?0:1)" "$work\payload" "$work\key.pem" "$work\signature"
    } else {
        throw 'Ed25519 verification requires OpenSSL 3 (included in Git for Windows) or Node.js.'
    }
    if ($LASTEXITCODE -ne 0) { throw 'Ed25519 manifest verification failed' }
    $manifest = $utf8.GetString($data) | ConvertFrom-Json
    if ($manifest.version -cnotmatch '^\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?$' -or $manifest.channel -cne $Channel -or ($Version -and $manifest.version -cne $Version)) {
        throw 'The signed version or channel does not match the request'
    }
    return $manifest
}

function Assert-Asset($file, $asset) {
    if ((Get-Item -LiteralPath $file).Length -ne $asset.size -or (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $asset.sha256) {
        throw "Signed size or SHA-256 mismatch for $file"
    }
}

function Get-Candidate {
    $manifest = Get-Manifest
    $archive = if ($Lite) { 'agentweb-windows-x64-lite.zip' } else { 'agentweb-windows-x64.zip' }
    $runner = 'ompweb-omp-windows-x64.exe'
    $files = @($archive)
    if ($Lite) { $files += $runner }
    foreach ($file in $files) {
        $asset = $manifest.assets.$file
        Get-ReleaseFile "$releases/releases/download/v$($manifest.version)/$file" $file $asset.size
        Assert-Asset "$work\$file" $asset
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory("$work\$archive", $work)
    $candidate = "$work\agentweb-windows-x64"
    $omp = "$candidate\ompweb-omp.exe"
    if ($Lite) { [IO.File]::Move("$work\$runner", $omp) } else { Assert-Asset $omp $manifest.assets.$runner }
    if (!(Test-Path -LiteralPath "$candidate\dist\index.html" -PathType Leaf)) { throw 'Incomplete release' }
    $env:PI_CODING_AGENT_DIR = "$work\scratch"
    $env:AGENTWEB_OMP_BIN = $omp
    $actual = & "$candidate\agentweb.exe" --version
    if ($LASTEXITCODE -ne 0 -or $actual -cne $manifest.version) { throw 'Wrong Agentweb version' }
    $info = & $omp --runner-info | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or $info.protocol -ne $manifest.omp.protocol -or "v$($info.omp)" -cne $manifest.omp.tag) { throw 'Wrong OMP runner' }
    $output = & "$candidate\agentweb.exe" preflight
    if ($LASTEXITCODE -ne 0 -or !($output -match 'preflight ok:')) { throw 'Agentweb preflight failed' }
    $env:AGENTWEB_OMP_BIN = $null
    return @{dir=$candidate; version=$manifest.version}
}

function Get-AgentTasks {
    Get-ScheduledTask | Where-Object { $_.TaskPath -eq '\' -and $_.TaskName -in $names }
}

function Get-TaskArguments($name) {
    $role = if ($name -eq 'agentweb-host') { 'host' } else { 'web' }
    return "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$root\$name.ps1`" `"$exe`" $role"
}

function Assert-Tasks($state) {
    $tasks = @(Get-AgentTasks)
    if (!$state) {
        if ($tasks.Count) { throw 'Existing task detected. See the migration guide for -MigrateSource.' }
        return
    }
    if ($tasks.Count -ne 2) { throw 'Expected both original Agentweb tasks' }
    foreach ($task in $tasks) {
        $name = $task.TaskName
        $action = $task.Actions[0]
        if ($task.Actions.Count -ne 1 -or $task.Principal.UserId -notin @($user.Name, $user.User.Value, $env:USERNAME) -or $task.State -ne 'Running') {
            throw "Task ownership or status changed for $name"
        }
        if ($state.source) {
            $envName = if ($name -eq 'agentweb-host') { 'host.env' } else { 'web.env' }
            $expected = '--env-file="' + (Join-Path $state.sourceRoot $envName) + '" "' + $state.source + '"'
            if ($name -eq 'agentweb-host') { $expected += ' host' }
            if ([IO.Path]::GetFileName($action.Execute) -ne 'node.exe' -or $action.Arguments -ne $expected) { throw "Unexpected source task $name" }
        } elseif ($action.Execute -ne $powershell -or $action.Arguments -ne (Get-TaskArguments $name)) {
            throw "Refusing to change another installation's task $name"
        }
    }
}

function Stop-AgentTasks {
    foreach ($task in @(Get-AgentTasks)) {
        if ($task.State -in 'Running','Queued') { Stop-ScheduledTask -InputObject $task }
    }
    for ($i = 0; $i -lt 30; $i++) {
        if (!(Get-AgentTasks | Where-Object { $_.State -in 'Running','Queued' })) { return }
        Start-Sleep -Seconds 1
    }
    throw 'Scheduled tasks did not stop'
}

function Set-AgentTasks($state) {
    if (!$state) {
        Get-AgentTasks | Unregister-ScheduledTask -Confirm:$false
        return
    }
    if ($state.source) {
        foreach ($name in $names) {
            Register-ScheduledTask -TaskPath '\' -TaskName $name -Xml $state.tasks.$name -Force | Out-Null
        }
    } else {
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user.Name
        $principal = New-ScheduledTaskPrincipal -UserId $user.Name -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
        # Distinct script paths let the detached upgrade worker identify each task.
        $scriptText = @'
param([string]$Program, [string]$Role)
$ErrorActionPreference = 'Stop'
$config = [IO.File]::ReadAllText([IO.Path]::ChangeExtension($PSCommandPath, 'json')) | ConvertFrom-Json
foreach ($key in 'AGENTWEB_SERVICE_ROOT','AGENTWEB_PACKAGE_DIR','AGENTWEB_OMP_BIN','AGENTWEB_PASSWORD','AGENTWEB_PASSWORD_HASH','AGENTWEB_TRUSTED_HEADER_SHA256','AGENTWEB_UPDATE_MIRROR','AGENTWEB_DISABLE_AUTOUPDATE') {
    [Environment]::SetEnvironmentVariable($key, $null)
}
foreach ($item in $config.PSObject.Properties) { [Environment]::SetEnvironmentVariable($item.Name, $item.Value) }
if ($Role -eq 'web') { $Role = '--no-open' }
& $Program $Role
exit $LASTEXITCODE
'@
        foreach ($name in $names) {
            $config = if ($name -eq 'agentweb') { $state.web } else { $state.daemon }
            [IO.File]::WriteAllText("$root\$name.json", ($config | ConvertTo-Json), $utf8)
            [IO.File]::WriteAllText("$root\$name.ps1", $scriptText, $utf8)
            $action = New-ScheduledTaskAction -Execute $powershell -Argument (Get-TaskArguments $name) -WorkingDirectory $env:USERPROFILE
            Register-ScheduledTask -TaskPath '\' -TaskName $name -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
        }
    }
    Start-ScheduledTask -TaskPath '\' -TaskName 'agentweb'
    # Web creates the local link on first boot. A Host started too soon would exit.
    $link = Join-Path $state.daemon.PI_CODING_AGENT_DIR 'agentweb\host.json'
    for ($i = 0; $i -lt 30 -and !(Test-Path -LiteralPath $link); $i++) { Start-Sleep -Seconds 1 }
    Start-ScheduledTask -TaskPath '\' -TaskName 'agentweb-host'
}

function Invoke-HostControl($binary, $state, $action='status') {
    $env:PI_CODING_AGENT_DIR = $state.daemon.PI_CODING_AGENT_DIR
    $ErrorActionPreference = 'Continue'
    $reply = & $binary host $action 2>&1
    $ErrorActionPreference = 'Stop'
    if ($LASTEXITCODE -eq 0) { return ($reply | ConvertFrom-Json) }
    if ($action -eq 'status' -and ($reply -match 'No host daemon is running|ENOENT|ECONNREFUSED')) { return $null }
    throw "Host $action failed. $reply"
}

function Test-HostOwner($status, $state) {
    if (!$status) { return $false }
    if ($state.source) { return $status.entrypoint -eq $state.source }
    return $status.executable -eq $exe
}

function Suspend-AgentHost($binary, $state) {
    $status = Invoke-HostControl $binary $state
    if (!(Test-HostOwner $status $state) -or $status.drained -or $status.draining) { throw 'Host unavailable, in maintenance or managed elsewhere' }
    $after = Invoke-HostControl $binary $state 'drain'
    if (!$after.drained -or $after.pid -ne $status.pid) { throw 'Host changed during drain' }
}

function Wait-AgentWeb($binary, $state, $expectedVersion) {
    for ($i = 0; $i -lt 75; $i++) {
        try {
            $status = Invoke-HostControl $binary $state
            if ((Test-HostOwner $status $state) -and $status.ompVersion -and !$status.drained -and $state.url -in $status.linkedServers -and (!$expectedVersion -or $status.version -eq $expectedVersion)) {
                $response = Invoke-WebRequest -Uri "$($state.url)/login" -UseBasicParsing -TimeoutSec 2
                if ($response.StatusCode -eq 200) { Assert-Tasks $state; return }
            }
        } catch { $lastError = $_.Exception.Message }
        Start-Sleep -Seconds 1
    }
    throw "Web or Host did not become healthy. $lastError"
}

function Get-ServiceConfig($old) {
    $daemon = @{AGENTWEB_UPDATE_CHANNEL=$Channel}
    $web = @{}
    if ($old) {
        if ($old.daemon.AGENTWEB_OMP_BIN) { throw 'Remove the custom runner override before migration' }
        if ($Port -and $old.web.PORT -ne "$Port") { throw 'Existing service port must be retained' }
        foreach ($key in 'PI_CODING_AGENT_DIR','PI_CONFIG_DIR','AGENTWEB_DISABLE_AUTOUPDATE') {
            if ($old.daemon.$key) { $daemon[$key] = $old.daemon.$key }
        }
        foreach ($key in 'AGENTWEB_HOSTNAME','PORT','AGENTWEB_PASSWORD_HASH','AGENTWEB_TRUSTED_HEADER_SHA256') {
            if ($old.web.$key) { $web[$key] = $old.web.$key }
        }
        $url = $old.url
    } else {
        if ($original.AGENTWEB_PASSWORD) { throw 'Use AGENTWEB_PASSWORD_HASH instead of a plaintext password' }
        $listen = if ($Port) { $Port } elseif ($env:PORT) { [int]$env:PORT } else { 30277 }
        if ($listen -lt 1 -or $listen -gt 65535) { throw 'Invalid port' }
        $web.PORT = "$listen"
        $web.AGENTWEB_HOSTNAME = '127.0.0.1'
        if ($original.AGENTWEB_PASSWORD_HASH) { $web.AGENTWEB_PASSWORD_HASH = $original.AGENTWEB_PASSWORD_HASH }
        if ($env:AGENTWEB_TRUSTED_HEADER_SHA256) { $web.AGENTWEB_TRUSTED_HEADER_SHA256 = $env:AGENTWEB_TRUSTED_HEADER_SHA256 }
        $url = "http://127.0.0.1:$listen"
        $configDir = if ($env:PI_CONFIG_DIR) { $env:PI_CONFIG_DIR } else { '.omp' }
        if ($env:PI_CONFIG_DIR) { $daemon.PI_CONFIG_DIR = $configDir }
        $daemon.PI_CODING_AGENT_DIR = if ($original.PI_CODING_AGENT_DIR) { [IO.Path]::GetFullPath($original.PI_CODING_AGENT_DIR) } else { "$env:USERPROFILE\$configDir\agent" }
    }
    if ($Mirror) { $daemon.AGENTWEB_UPDATE_MIRROR = $Mirror }
    if ($env:AGENTWEB_DISABLE_AUTOUPDATE) { $daemon.AGENTWEB_DISABLE_AUTOUPDATE = $env:AGENTWEB_DISABLE_AUTOUPDATE }
    if ($Offline) { $daemon.AGENTWEB_DISABLE_AUTOUPDATE = '1' }
    return @{daemon=$daemon; web=($web + $daemon); url=$url}
}

function Switch-AgentWeb($old, $new, $candidate, $expectedVersion) {
    $probe = if ($candidate) { Join-Path $candidate 'agentweb.exe' } else { $exe }
    Assert-Tasks $old
    if ($old) { Suspend-AgentHost $probe $old }
    elseif (Invoke-HostControl $probe $new) { throw 'Stop the existing Host before installing' }
    $displaced = Join-Path $root ('retired-' + [guid]::NewGuid())
    $started = $activated = $moved = $false
    try {
        if ($old) { Stop-AgentTasks }
        $state = if ($old) { $old } else { $new }
        $endpoint = [uri]$state.url
        for ($i = 0; $i -lt 30; $i++) {
            if (!(Invoke-HostControl $probe $state)) {
                $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $endpoint.Port)
                try { $listener.Start(); break } catch [Net.Sockets.SocketException] { } finally { $listener.Stop() }
            }
            Start-Sleep -Seconds 1
        }
        if ($i -eq 30) { throw 'Host or Web port still in use' }
        if ($candidate) {
            if (Test-Path -LiteralPath $current) {
                [IO.Directory]::Move($current, $displaced)
                $moved = $true
            }
            [IO.Directory]::Move($candidate, $current)
            $activated = $true
        }
        $started = $true
        Set-AgentTasks $new
        if ($new) { Wait-AgentWeb $exe $new $expectedVersion }
        if ($Rollback -and (!$new -or $new.source)) {
            [IO.Directory]::Move($current, $displaced)
            try { [IO.File]::Move($record, "$displaced.json") } catch { [IO.Directory]::Move($displaced, $current); throw }
        } else {
            if ($moved) {
                if (Test-Path -LiteralPath $backup) { [IO.Directory]::Delete($backup, $true) }
                [IO.Directory]::Move($displaced, $backup)
                $displaced = $backup
            }
            [IO.File]::WriteAllText("$work\install.json", (@{active=$new;previous=$old} | ConvertTo-Json -Depth 8), $utf8)
            if ([IO.File]::Exists($record)) { [IO.File]::Replace("$work\install.json", $record, "$work\old.json") }
            else { [IO.File]::Move("$work\install.json", $record) }
        }
    } catch {
        Write-Warning 'Activation failed. Restoring previous services.'
        if ($started -and $new) {
            $status = Invoke-HostControl $exe $new
            if ((Test-HostOwner $status $new) -and !$status.drained) { Suspend-AgentHost $exe $new }
        }
        if ($old -or $started) { Stop-AgentTasks }
        if ($activated) { [IO.Directory]::Move($current, $candidate) }
        if ($moved) { [IO.Directory]::Move($displaced, $current) }
        if ($old -or $started) { Set-AgentTasks $old }
        if ($old) {
            if (!$old.source) { $probe = $exe }
            Wait-AgentWeb $probe $old $null
        }
        throw
    }
}

if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64' -and $env:PROCESSOR_ARCHITEW6432 -ne 'AMD64') { throw 'Windows x64 is required' }
if (($NoService -and $MigrateSource) -or ($Rollback -and $PSBoundParameters.Count -gt 1)) { throw 'Choose one installation mode. -Rollback takes no other options.' }
[IO.Directory]::CreateDirectory($root) | Out-Null
if ((Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'The installation root cannot be a link' }
$lock = [IO.File]::Open("$root\install.lock", 'OpenOrCreate', 'ReadWrite', 'None')
$original = @{}
$guard = $null
try {
    [IO.Directory]::CreateDirectory($work) | Out-Null
    foreach ($key in 'PI_CODING_AGENT_DIR','AGENTWEB_OMP_BIN','AGENTWEB_PACKAGE_DIR','AGENTWEB_PASSWORD','AGENTWEB_PASSWORD_HASH','AGENTWEB_SERVICE_ROOT') {
        $original[$key] = [Environment]::GetEnvironmentVariable($key)
        [Environment]::SetEnvironmentVariable($key, $null)
    }
    $saved = if ([IO.File]::Exists($record)) { Read-JsonFile $record }
    $old = $saved.active
    $previous = $saved.previous
    if ([bool]$old -ne [IO.Directory]::Exists($current)) { throw "Unrecognized installation at $current" }
    if ($old -and ((Get-Item -LiteralPath $current).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'The release directory cannot be a link' }
    if ($old -and ($NoService -or $MigrateSource)) { throw 'This installation is already managed' }
    if ($Rollback -and !$old) { throw 'No managed installation to roll back' }
    if ($MigrateSource -or ($Rollback -and $previous.source)) {
        $manager = if ($Rollback) { $previous.sourceRoot } elseif ($original.AGENTWEB_SERVICE_ROOT) { $original.AGENTWEB_SERVICE_ROOT } else { "$env:LOCALAPPDATA\agentweb\service" }
        if (![IO.File]::Exists("$manager\current.json")) { throw 'No managed source installation. See the migration guide.' }
        $guard = (New-Item -Path "$manager\operation.lock" -ItemType Directory).FullName
        [IO.File]::WriteAllText("$guard\owner-$PID.json", (@{pid=$PID} | ConvertTo-Json), $utf8)
        if ([IO.File]::Exists("$manager\transaction.json")) { throw 'Recover the source installation first' }
        $source = Read-JsonFile "$manager\current.json"
        $command = $source.release.command
        if (![IO.File]::Exists($command) -or !$command.StartsWith("$manager\", [StringComparison]::OrdinalIgnoreCase) -or !$command.EndsWith('\bin\omp-web.js')) { throw 'Invalid source installation' }
        if ($MigrateSource) {
            $old = @{source=$command; sourceRoot=$manager; tasks=@{}; web=$source.config.web; daemon=$source.config.host; url=$source.config.url}
            Assert-Tasks $old
            foreach ($name in $names) { $old.tasks[$name] = Export-ScheduledTask -TaskPath '\' -TaskName $name }
        } elseif ($previous.source -ne $command) { throw 'The original source installation has changed' }
    }
    if ($Rollback) {
        $candidate = if ($previous -and !$previous.source) { $backup }
        Switch-AgentWeb $old $previous $candidate $null
        if ($previous) { Write-Host 'Previous installation restored.' } else { Write-Host 'Services removed. User data retained.' }
        return
    }
    if (!$Channel) { $Channel = if ($env:AGENTWEB_UPDATE_CHANNEL) { $env:AGENTWEB_UPDATE_CHANNEL } elseif ($old.daemon.AGENTWEB_UPDATE_CHANNEL) { $old.daemon.AGENTWEB_UPDATE_CHANNEL } else { 'stable' } }
    if ($Channel -cnotin 'stable','beta') { throw 'Invalid update channel' }
    if (!$PSBoundParameters.ContainsKey('Mirror')) { $Mirror = if ($env:AGENTWEB_UPDATE_MIRROR) { $env:AGENTWEB_UPDATE_MIRROR } else { $old.daemon.AGENTWEB_UPDATE_MIRROR } }
    if ($Mirror) {
        $Mirror = $Mirror.TrimEnd('/')
        if ($Mirror -cnotmatch '^https://[a-zA-Z0-9.:-]+(?:/[a-zA-Z0-9._~/-]*)?$') { throw 'Use an HTTPS mirror without credentials, query or fragment' }
        $releases = $Mirror
    }
    $release = Get-Candidate
    if ($NoService) {
        [IO.Directory]::Move($release.dir, $current)
        Write-Host "Agentweb $($release.version) installed at $exe"
        return
    }
    $new = Get-ServiceConfig $old
    Switch-AgentWeb $old $new $release.dir $release.version
    Write-Host "Agentweb $($release.version) running at $($new.url)`nBinary: $exe"
} finally {
    foreach ($key in $original.Keys) { [Environment]::SetEnvironmentVariable($key, $original[$key]) }
    $lock.Dispose()
    if ($guard) {
        [IO.File]::Delete("$guard\owner-$PID.json")
        [IO.Directory]::Delete($guard)
    }
    if ([IO.Directory]::Exists($work)) { [IO.Directory]::Delete($work, $true) }
}
