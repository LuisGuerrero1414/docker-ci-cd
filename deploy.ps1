param(
    [Parameter(Mandatory = $true)]
    [string] $NewImage,

    [Parameter(Mandatory = $true)]
    [string] $NewWebImage
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-Docker([string[]] $DockerArguments) {
    & docker @DockerArguments
    if ($LASTEXITCODE -ne 0) {
        throw "Docker command failed: docker $($DockerArguments -join ' ')"
    }
}

$timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$backupDirectory = Join-Path (Get-Location) 'backups'
$backupFile = Join-Path $backupDirectory "db_backup_$timestamp.sql"
$webPort = if ([string]::IsNullOrWhiteSpace($env:FORWARD_WEB_PORT)) { '8080' } else { $env:FORWARD_WEB_PORT }
$healthCheckUrl = "http://localhost:$webPort/health"
$maxAttempts = 15
$sleepSeconds = 2
$database = if ([string]::IsNullOrWhiteSpace($env:DB_DATABASE)) { 'laravel' } else { $env:DB_DATABASE }
$username = if ([string]::IsNullOrWhiteSpace($env:DB_USERNAME)) { 'laravel_user' } else { $env:DB_USERNAME }
$password = if ([string]::IsNullOrWhiteSpace($env:DB_PASSWORD)) { 'laravel_pass' } else { $env:DB_PASSWORD }

New-Item -ItemType Directory -Path $backupDirectory -Force | Out-Null

Write-Host "Starting deployment with application image: $NewImage"
$previousImage = (& docker inspect -f '{{.Config.Image}}' laravel_app 2>$null | Select-Object -First 1)
if ($LASTEXITCODE -ne 0) {
    $previousImage = ''
}
$previousWebImage = (& docker inspect -f '{{.Config.Image}}' laravel_web 2>$null | Select-Object -First 1)
if ($LASTEXITCODE -ne 0) {
    $previousWebImage = ''
}

Write-Host 'Creating MySQL backup before deployment...'
$databaseContainer = (& docker compose ps -q db)
if ($LASTEXITCODE -ne 0) {
    throw 'Unable to inspect the Compose database service.'
}
$databaseRunning = $false
if (-not [string]::IsNullOrWhiteSpace($databaseContainer)) {
    $databaseRunning = ((& docker inspect -f '{{.State.Running}}' laravel_db 2>$null) -eq 'true')
}

if ($databaseRunning) {
    $backupContents = & docker compose exec -T db mysqldump "-u$username" "-p$password" $database
    if ($LASTEXITCODE -ne 0) {
        throw 'MySQL backup failed; deployment has been stopped.'
    }
    $utf8WithoutBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllLines($backupFile, [string[]] $backupContents, $utf8WithoutBom)
    Write-Host "Database backup saved to $backupFile"
}
else {
    Write-Warning 'Database container is not running. Skipping backup on initial deployment.'
}

function Restore-PreviousDeployment {
    Write-Warning 'Deployment failed. Attempting rollback.'

    if (-not [string]::IsNullOrWhiteSpace($previousImage)) {
        try {
            $env:APP_IMAGE = $previousImage
            Invoke-Docker @('compose', 'up', '-d', 'app')
        }
        catch {
            Write-Warning "Could not restore the previous application image: $_"
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($previousWebImage)) {
        try {
            $env:WEB_IMAGE = $previousWebImage
            Invoke-Docker @('compose', 'up', '-d', 'web')
        }
        catch {
            Write-Warning "Could not restore the previous web image: $_"
        }
    }

    if (Test-Path $backupFile) {
        try {
            Get-Content -Path $backupFile -Raw -Encoding utf8 |
                & docker compose exec -T db mysql "-u$username" "-p$password" $database
            if ($LASTEXITCODE -ne 0) {
                throw 'MySQL restore command failed.'
            }
            Write-Host 'Database backup restored.'
        }
        catch {
            Write-Warning "Could not restore the database backup: $_"
        }
    }
}

try {
    Write-Host "Pulling application image: $NewImage"
    Invoke-Docker @('pull', $NewImage)

    Write-Host "Pulling web image: $NewWebImage"
    Invoke-Docker @('pull', $NewWebImage)

    $env:APP_IMAGE = $NewImage
    $env:WEB_IMAGE = $NewWebImage
    Write-Host 'Starting updated Compose services...'
    Invoke-Docker @('compose', 'up', '-d', '--remove-orphans')

    Write-Host 'Running Laravel database migrations...'
    Invoke-Docker @('compose', 'exec', '-T', 'app', 'php', 'artisan', 'migrate', '--force')

    foreach ($cacheCommand in @('config:cache', 'route:cache', 'view:cache')) {
        try {
            Invoke-Docker @('compose', 'exec', '-T', 'app', 'php', 'artisan', $cacheCommand)
        }
        catch {
            Write-Warning "Laravel cache command failed ($cacheCommand): $_"
        }
    }

    $healthy = $false
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        try {
            $response = Invoke-WebRequest -Uri $healthCheckUrl -TimeoutSec 5 -UseBasicParsing
            if ($response.StatusCode -eq 200) {
                Write-Host "Health check passed: $($response.Content)"
                $healthy = $true
                break
            }
        }
        catch {
            Write-Host "Health check attempt $attempt/$maxAttempts failed: $($_.Exception.Message)"
        }

        if ($attempt -lt $maxAttempts) {
            Start-Sleep -Seconds $sleepSeconds
        }
    }

    if (-not $healthy) {
        throw "Health check failed: $healthCheckUrl"
    }

    Write-Host "Deployment completed successfully with image $NewImage"
}
catch {
    $deploymentError = $_
    Restore-PreviousDeployment
    throw $deploymentError
}
