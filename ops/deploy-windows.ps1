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
$composeFile = Join-Path $base 'compose.yml'
$compose = @('compose', '--project-name', 'wzq', '--project-directory', $base, '-f', $composeFile)
$services = @('wzq', 'postgrest-loopback')
$containers = @('wzq-server', 'postgrest-loopback')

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

function Set-ComposeFile([string]$content) {
    $temporary = $composeFile + '.new'
    [IO.File]::WriteAllText($temporary, $content)
    $backup = $temporary + '.bak'
    [IO.File]::Replace($temporary, $composeFile, $backup)
    Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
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
    $config = Invoke-Docker @compose config --format json | ConvertFrom-Json
    if (@($config.services.PSObject.Properties).Count -ne $services.Count -or
        $config.services.wzq.container_name -cne $containers[0] -or
        $config.services.'postgrest-loopback'.container_name -cne $containers[1] -or
        $config.services.'postgrest-loopback'.network_mode -cne 'service:wzq' -or
        $config.volumes.wzq_history.name -cne 'zhisuan_wzq_history') {
        throw 'The Compose configuration does not match the Windows game deployment.'
    }

    $game, $relay = (Invoke-Docker container inspect @containers | ConvertFrom-Json)
    $previousImage = $game.Config.Image
    if ($previousImage -cnotmatch '^wzq-server:[0-9a-f]{40}\z' -or
        $relay.Config.Image -cne $config.services.'postgrest-loopback'.image -or
        $relay.HostConfig.NetworkMode -cne ('container:' + $game.Id)) {
        throw 'The existing containers do not match the Windows game deployment.'
    }

    if ($checkOnly -or $previousImage -ceq $image) {
        Wait-Game
        Write-Output "$previousImage is healthy in wzq-server."
        exit 0
    }

    $project = $game.Config.Labels.'com.docker.compose.project'
    $relayProject = $relay.Config.Labels.'com.docker.compose.project'
    if ($project -cne $relayProject -or ($project -and $project -cne 'wzq')) {
        throw 'The containers belong to an unexpected Compose project.'
    }

    $original = [IO.File]::ReadAllText($composeFile)
    $imageLine = [regex]'(?m)^([ \t]*image:[ \t]*)wzq-server:[0-9a-f]{40}([ \t]*\r?)$'
    if ($imageLine.Matches($original).Count -ne 1 -or $config.services.wzq.image -cne $previousImage) {
        throw 'The Compose image does not match the running game, so rollback would be unsafe.'
    }

    Get-ReleaseImage

    $moved = @()
    try {
        # The initial installation used docker run. Preserve both original containers until Compose takes over.
        if (-not $project) {
            Invoke-Docker stop $containers[1] $containers[0] | Out-Null
            foreach ($name in $containers) {
                Invoke-Docker rename $name "$name.before-compose" | Out-Null
                $moved += $name
            }
        }

        Set-ComposeFile ($imageLine.Replace($original, ('${1}' + $image + '${2}'), 1))
        Invoke-Docker @compose up --detach --force-recreate --pull never @services
        Wait-Game
    } catch {
        $failure = $_
        Set-ComposeFile $original
        if ($project) {
            Invoke-Docker @compose up --detach --force-recreate --pull never @services
        } else {
            if ($moved.Count -eq $containers.Count) {
                Invoke-Docker @compose rm --stop --force @services
            }
            foreach ($name in $moved) {
                Invoke-Docker rename "$name.before-compose" $name | Out-Null
            }
            Invoke-Docker start @containers | Out-Null
        }
        Wait-Game
        throw "Deployment failed and $previousImage was restored. $failure"
    }

    foreach ($name in $moved) {
        Invoke-Docker rm "$name.before-compose" | Out-Null
    }
    Write-Output "Deployed $image to wzq-server. Health check passed."
} finally {
    $lock.Dispose()
}
