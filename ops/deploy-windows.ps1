# Forced OpenSSH command on the Windows Docker Desktop host.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if ($env:USERNAME -ine 'coco') { throw 'Unexpected deployment account.' }
$command = $env:SSH_ORIGINAL_COMMAND
if ($command -ceq 'check') {
    $checkOnly = $true
} elseif ($command -cmatch '^deploy ([0-9a-f]{40})\z') {
    $revision = $Matches[1]
    $image = "wzq-server:$revision"
} else {
    throw 'Expected check or deploy followed by a full Git revision.'
}

$base = Join-Path $env:USERPROFILE 'zhisuan-services\apps\wzq'
$envFile = Join-Path $base '.env'

function Invoke-Docker {
    & docker.exe @args
    if ($LASTEXITCODE -ne 0) { throw "Docker command failed ($LASTEXITCODE)." }
}

function Wait-Game {
    $ErrorActionPreference = 'Continue'
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        $response = docker.exe exec postgrest-loopback wget -q -T 2 -O - http://127.0.0.1:3041/healthz 2>$null
        if ($LASTEXITCODE -eq 0 -and $response -eq '{"ok":true}') { return }
        Start-Sleep -Seconds 1
    }
    throw 'The game failed its health check from the PostgREST relay.'
}

function Get-ReleaseImage {
    $registryUser = [Console]::ReadLine()
    $registryToken = [Console]::ReadLine()
    if ($registryUser -cnotmatch '^[a-zA-Z0-9_\[\]-]{1,80}\z' -or
        $registryToken -cnotmatch '^[!-~]{20,512}\z') {
        throw 'Expected GitHub Container Registry credentials on stdin.'
    }

    $reference = "ghcr.io/shuaileilu/wzq:$revision"
    $endpoint = Invoke-Docker context inspect --format '{{.Endpoints.docker.Host}}'
    $directory = Join-Path $env:TEMP ('wzq-docker-' + [guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($directory) | Out-Null
    try {
        $auth = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${registryUser}:$registryToken"))
        $configJson = @{auths = @{'ghcr.io' = @{auth = $auth}}} | ConvertTo-Json -Depth 4
        [IO.File]::WriteAllText((Join-Path $directory 'config.json'), $configJson)
        Invoke-Docker --config $directory --host $endpoint image pull $reference
    } finally {
        Remove-Item -LiteralPath $directory -Recurse -Force
    }

    $details = Invoke-Docker image inspect $reference | ConvertFrom-Json
    if ($details[0].Config.Labels.'org.opencontainers.image.revision' -cne $revision) {
        throw 'The registry image label does not match the requested Git revision.'
    }
    Invoke-Docker image tag $reference $image
}

$lock = [IO.File]::Open((Join-Path $base '.deploy.lock'), 'OpenOrCreate', 'Write', 'None')
try {
    $game, $relay = (Invoke-Docker container inspect wzq-server postgrest-loopback | ConvertFrom-Json)
    $previousRevision = $game.Config.Labels.'org.opencontainers.image.revision'
    if (-not $previousRevision -and $game.Config.Image -cmatch '^wzq-server:([0-9a-f]{40})\z') {
        $previousRevision = $Matches[1]
    }
    $mount = $game.Mounts | Where-Object { $_.Destination -ceq '/var/lib/wzq/history' }
    $relayImageId = (Invoke-Docker image inspect --format '{{.Id}}' alpine/socat:latest).Trim()
    if ($previousRevision -cnotmatch '^[0-9a-f]{40}\z' -or
        $game.HostConfig.NetworkMode -cne 'zhisuan-local' -or
        $mount.Name -cne 'zhisuan_wzq_history' -or
        ($relay.Config.Image -cne 'alpine/socat:latest' -and $relay.Image -cne $relayImageId) -or
        $relay.HostConfig.NetworkMode -cne ('container:' + $game.Id)) {
        throw 'The existing containers do not match the Windows game deployment.'
    }

    $project = $game.Config.Labels.'com.docker.compose.project'
    $relayProject = $relay.Config.Labels.'com.docker.compose.project'
    if ($project -cne $relayProject -or ($project -and $project -cne 'wzq')) {
        throw 'The containers belong to an unexpected Compose project.'
    }

    if ($checkOnly -or ($previousRevision -ceq $revision -and -not $project)) {
        Wait-Game
        Write-Output "wzq-server:$previousRevision is healthy."
        exit 0
    }

    if (-not (Test-Path -LiteralPath $envFile -PathType Leaf)) { throw 'The game environment file is missing.' }
    $backups = Invoke-Docker container ls --all --quiet --filter 'name=^/(wzq-server|postgrest-loopback)\.before-deploy$'
    if ($backups) { throw 'There are backup containers from an earlier deployment.' }
    if ($previousRevision -ceq $revision) { $image = $game.Image } else { Get-ReleaseImage }

    $gameArgs = @(
        'create', '--pull', 'never', '--name', 'wzq-server', '--restart', 'unless-stopped',
        '--network', 'zhisuan-local', '--network-alias', 'wzq', '--user', '10001',
        '--env-file', $envFile, '--env', 'HOST=0.0.0.0', '--env', 'PORT=3041',
        '--env', 'WZQ_POSTGREST_ORIGIN=http://127.0.0.1:3042',
        '--env', 'WZQ_HISTORY_DIR=/var/lib/wzq/history', '--env', 'WZQ_RAPFI_PATH=/opt/rapfi/pbrain-rapfi',
        '--mount', 'type=volume,source=zhisuan_wzq_history,target=/var/lib/wzq/history',
        '--read-only', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges:true',
        '--log-driver', 'json-file', '--log-opt', 'max-file=3', '--log-opt', 'max-size=10m',
        $image, 'wzq-server'
    )

    $moved = @()
    $created = @()
    try {
        # Preserve the old containers and their shared namespace until the replacements pass health checks.
        Invoke-Docker stop $relay.Id $game.Id | Out-Null
        foreach ($item in $game, $relay) {
            $name = $item.Name.TrimStart('/')
            Invoke-Docker rename $item.Id "$name.before-deploy" | Out-Null
            $moved += $item
        }

        $newGame = Invoke-Docker @gameArgs
        $created = @($newGame)
        Invoke-Docker start $newGame | Out-Null
        $newRelay = Invoke-Docker create --pull never --name postgrest-loopback --restart unless-stopped `
            --network "container:$newGame" --log-driver local 'alpine/socat:latest' `
            'TCP-LISTEN:3042,bind=127.0.0.1,reuseaddr,fork' 'TCP:wzq-postgrest:3000'
        $created = @($newRelay, $newGame)
        Invoke-Docker start $newRelay | Out-Null
        Wait-Game
    } catch {
        $failure = $_
        if ($created) { Invoke-Docker rm --force @created | Out-Null }
        foreach ($item in $moved) {
            Invoke-Docker rename $item.Id ($item.Name.TrimStart('/')) | Out-Null
        }
        Invoke-Docker start $game.Id $relay.Id | Out-Null
        Wait-Game
        throw "Deployment failed and wzq-server:$previousRevision was restored. $failure"
    }

    Invoke-Docker rm $relay.Id $game.Id | Out-Null
    Write-Output "Deployed wzq-server:$revision to wzq-server. Health check passed."
} finally {
    $lock.Dispose()
}
