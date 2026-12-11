#Requires -Version 7.0
#
# Script to pull and run the Identity Registry, Identity Registry Adapter and
# Civil Registry data source services and the passport app using Docker.
# PowerShell counterpart of run-member-services.sh.
#
# Usage: ./run-member-services.ps1 [identity-registry|identity-registry-adapter|civil-registry|passport-app|all|build|build-run|stop|status|help]

$ErrorActionPreference = 'Stop'

$Command = if ($args.Count -gt 0) { [string]$args[0] } else { 'all' }

# Marker for errors already reported to the user, so the top level only sets the
# exit code.
$ExitMarker = 'OPENNDX_SCRIPT_EXIT'

# Containers started by this run, stopped if the script is interrupted.
$StartedContainers = [System.Collections.Generic.List[string]]::new()

# Directories
$ScriptDir = $PSScriptRoot
$IdentityRegistryDir = Join-Path $ScriptDir 'identity-registry/data-sources/identity-registry-api'
$IdentityRegistryAdapterDir = Join-Path $ScriptDir 'identity-registry/data-sources/identity-registry-adapter'
$CivilRegistryDir = Join-Path $ScriptDir 'civil-registry/data-sources/civil-registry-api'
$PassportAppDir = Join-Path $ScriptDir 'immigration/applications/online-passport-app'

# Get-Setting NAME default: from the environment, then ndx/.env, then the default.
. (Join-Path $ScriptDir '../scripts/settings.ps1')

# Member images. Each service runs its image published to ghcr.io/openndx (for
# linux/amd64 and linux/arm64, by .github/workflows/release-images.yml) unless
# its *_BUILD_LOCAL setting is true, which builds the image from this checkout
# instead. Set these in ndx/.env or the environment.
$IdentityRegistryImage = Get-Setting IDENTITY_REGISTRY_IMAGE 'ghcr.io/openndx/identity-registry-api:v0.2.0'
$IdentityRegistryAdapterImage = Get-Setting IDENTITY_REGISTRY_ADAPTER_IMAGE 'ghcr.io/openndx/identity-registry-adapter:v0.1.0'
$CivilRegistryImage = Get-Setting CIVIL_REGISTRY_IMAGE 'ghcr.io/openndx/civil-registry-api:v0.2.0'
$PassportAppImage = Get-Setting PASSPORT_APP_IMAGE 'ghcr.io/openndx/online-passport-app:v0.2.0'

$BuildLocal = [ordered]@{
    IDENTITY_REGISTRY_BUILD_LOCAL         = Get-Setting IDENTITY_REGISTRY_BUILD_LOCAL 'false'
    IDENTITY_REGISTRY_ADAPTER_BUILD_LOCAL = Get-Setting IDENTITY_REGISTRY_ADAPTER_BUILD_LOCAL 'false'
    CIVIL_REGISTRY_BUILD_LOCAL            = Get-Setting CIVIL_REGISTRY_BUILD_LOCAL 'false'
    PASSPORT_APP_BUILD_LOCAL              = Get-Setting PASSPORT_APP_BUILD_LOCAL 'false'
}

# Images built from this checkout get a local tag, so a local build never
# replaces a published image in Docker's image cache.
$IdentityRegistryLocalImage = 'farajaland/identity-registry-api:local'
$IdentityRegistryAdapterLocalImage = 'farajaland/identity-registry-adapter:local'
$CivilRegistryLocalImage = 'farajaland/civil-registry-api:local'
$PassportAppLocalImage = 'farajaland/online-passport-app:local'

# Container names
$IdentityRegistryContainer = 'identity-registry-api'
$IdentityRegistryAdapterContainer = 'identity-registry-adapter'
$CivilRegistryContainer = 'civil-registry-api'
$PassportAppContainer = 'online-passport-app'

# Functions to print colored messages
function Write-Tagged {
    param([string]$Tag, [string]$Color, [string]$Message)
    Write-Host "[$Tag]" -ForegroundColor $Color -NoNewline
    Write-Host " $Message"
}
function Write-Info { param([string]$Message) Write-Tagged 'INFO' 'Blue' $Message }
function Write-Success { param([string]$Message) Write-Tagged 'SUCCESS' 'Green' $Message }
function Write-Err { param([string]$Message) Write-Tagged 'ERROR' 'Red' $Message }
function Write-Warn { param([string]$Message) Write-Tagged 'WARNING' 'Yellow' $Message }
function Write-Step { param([string]$Message) Write-Tagged 'STEP' 'Cyan' $Message }

# Ends the script after an error that has already been printed.
function Stop-Script {
    throw $ExitMarker
}

# Runs a native command, discarding its output; true when it exits with 0.
function Test-Native {
    param([scriptblock]$Command)
    try {
        & $Command *> $null
        return ($LASTEXITCODE -eq 0)
    }
    catch {
        return $false
    }
}

# The names of the containers that exist; -All includes stopped ones. Throws
# when Docker cannot list them, so a failed `docker ps` is not mistaken for "no
# containers" (which would make `status` report everything stopped and `stop`
# skip every removal).
function Get-ContainerName {
    param([switch]$All)
    $global:LASTEXITCODE = 0
    if ($All) { $names = docker ps -a --format '{{.Names}}' } else { $names = docker ps --format '{{.Names}}' }
    if ($LASTEXITCODE -ne 0) {
        Write-Err 'Could not list Docker containers (docker ps failed)'
        Stop-Script
    }
    return @($names)
}

# Function to check if Docker is installed and running
function Test-Docker {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        Write-Err 'Docker is not installed. Please install Docker to use this script.'
        Write-Info 'Visit: https://docs.docker.com/get-docker/'
        Stop-Script
    }

    if (-not (Test-Native { docker info })) {
        Write-Err 'Docker daemon is not running. Please start Docker and try again.'
        Stop-Script
    }

    Write-Success 'Docker is installed and running'
}

# True only when Docker confirms the container does not exist; false when it
# exists or when Docker could not be asked.
function Test-ContainerGone {
    param([string]$ContainerName)
    try {
        $global:LASTEXITCODE = 0
        $found = docker ps -a --filter "name=^/$ContainerName$" --format '{{.Names}}' 2>$null
        return ($LASTEXITCODE -eq 0 -and -not $found)
    }
    catch {
        return $false
    }
}

# Stops and removes a container; true when it is gone afterwards. A container
# that is already absent (for example removed by someone else between listing
# and removal) counts as gone. Never throws, so callers can keep going and
# report every container that is left.
function Remove-Container {
    param([string]$ContainerName)
    try {
        docker stop $ContainerName *> $null
        $global:LASTEXITCODE = 0
        docker rm $ContainerName *> $null
        if ($LASTEXITCODE -eq 0) { return $true }

        # The removal failed: it only counts as done if Docker confirms the
        # container no longer exists.
        return (Test-ContainerGone $ContainerName)
    }
    catch {
        return $false
    }
}

# Function to stop and remove a container if it exists. A start cannot go ahead
# while the old container is still there, so a failed removal ends the script.
function Remove-ExistingContainer {
    param([string]$ContainerName)
    if ((Get-ContainerName -All) -contains $ContainerName) {
        Write-Step "Stopping and removing existing container: $ContainerName"
        if (-not (Remove-Container $ContainerName)) {
            Write-Err "Could not remove container: $ContainerName"
            Stop-Script
        }
        Write-Success "Container removed: $ContainerName"
    }
}

# Function to pull Docker image
function Get-Image {
    param([string]$Image)
    Write-Step "Pulling Docker image: $Image"
    # A failed pull must come back as false, not an exception: with
    # $PSNativeCommandUseErrorActionPreference enabled `docker pull` throws, which
    # would skip Initialize-Image's check for a cached copy of the image.
    $global:LASTEXITCODE = 0
    try {
        docker pull $Image | Out-Host
        $pulled = ($LASTEXITCODE -eq 0)
    }
    catch {
        $pulled = $false
    }
    if ($pulled) {
        Write-Success "Image pulled successfully: $Image"
        return $true
    }
    Write-Err "Failed to pull image: $Image"
    return $false
}

# Function to build Docker image locally
function Build-Image {
    param([string]$ServiceName, [string]$ServiceDir, [string]$ImageName)

    Write-Step "Building Docker image for $ServiceName..."

    if (-not (Test-Path -LiteralPath $ServiceDir -PathType Container)) {
        Write-Err "Service directory not found: $ServiceDir"
        return $false
    }

    if (-not (Test-Path -LiteralPath (Join-Path $ServiceDir 'Dockerfile') -PathType Leaf)) {
        Write-Err "Dockerfile not found in: $ServiceDir"
        return $false
    }

    # The Ballerina services' Dockerfiles compile the project inside Docker, so
    # no local Ballerina install is needed.
    Push-Location $ServiceDir
    try {
        # A failed build must come back as false, not an exception: with
        # $PSNativeCommandUseErrorActionPreference enabled `docker build` throws,
        # which would end Build-All before it collects the other services' results.
        $global:LASTEXITCODE = 0
        try {
            docker build -t $ImageName . | Out-Host
            $buildExit = $LASTEXITCODE
        }
        catch {
            $buildExit = 1
        }
    }
    finally {
        Pop-Location
    }

    if ($buildExit -ne 0) {
        Write-Err "Docker build failed for $ServiceName"
        return $false
    }

    Write-Success "Image built successfully: $ImageName"
    return $true
}

# Gets the image a service runs and returns its name: builds it from this
# checkout when the service's *_BUILD_LOCAL setting is true, otherwise pulls the
# published image, falling back to a copy already in Docker's image cache. Ends
# the script if neither works.
function Initialize-Image {
    param(
        [string]$Label,
        [string]$Dir,
        [string]$Published,
        [string]$LocalImage,
        [string]$SettingName
    )

    # Only the selection this start uses is checked, so a typo in another
    # service's setting does not block it.
    Test-BuildSetting $SettingName

    if ($BuildLocal[$SettingName] -ceq 'true') {
        if (-not (Build-Image $Label $Dir $LocalImage)) { Stop-Script }
        return $LocalImage
    }

    if (-not (Get-Image $Published)) {
        Write-Warn 'Failed to pull image. Checking if local image exists...'
        if (-not (Test-Native { docker image inspect $Published })) {
            Write-Err "Image not found locally or in registry: $Published"
            Write-Info "Set ${SettingName}=true in ndx/.env to build it from this checkout"
            Stop-Script
        }
    }
    return $Published
}

# Ends the script if a *_BUILD_LOCAL setting is anything other than true or false.
function Test-BuildSetting {
    param([string[]]$SettingName)
    foreach ($name in $SettingName) {
        $value = $BuildLocal[$name]
        if ($value -cne 'true' -and $value -cne 'false') {
            Write-Err "$name must be true or false, not '$value' (set in ndx/.env or the environment)"
            Stop-Script
        }
    }
}

# Docker accepts forward slashes in Windows host paths, which keeps the
# host:container:mode volume spec unambiguous.
function ConvertTo-DockerPath {
    param([string]$Path)
    return $Path.Replace('\', '/')
}

# Runs `docker run` with the given arguments and ends the script if it fails
# (`set -e` in the shell script).
function Start-Container {
    param([string]$ContainerName, [string[]]$RunArgs)
    # Record the name before `docker run`: if Ctrl+C lands after Docker has
    # started the container but before this script gets control back, the
    # interrupt cleanup still knows to remove it.
    $StartedContainers.Add($ContainerName)
    docker run @RunArgs | Out-Host
    if ($LASTEXITCODE -ne 0) { Stop-Script }
}

# Function to run the Identity Registry API service
function Start-IdentityRegistry {
    Write-Info 'Starting Identity Registry API service...'

    Remove-ExistingContainer $IdentityRegistryContainer

    $image = Initialize-Image 'Identity Registry API' $IdentityRegistryDir $IdentityRegistryImage $IdentityRegistryLocalImage 'IDENTITY_REGISTRY_BUILD_LOCAL'

    Write-Step 'Starting Identity Registry API container...'
    $configToml = ConvertTo-DockerPath (Join-Path $IdentityRegistryDir 'Config.toml')
    $mockData = ConvertTo-DockerPath (Join-Path $IdentityRegistryDir 'mock_data.json')
    Start-Container $IdentityRegistryContainer @(
        '-d',
        '--name', $IdentityRegistryContainer,
        '-p', '9090:9090',
        '-v', "${configToml}:/home/ballerina/Config.toml:ro",
        '-v', "${mockData}:/home/ballerina/mock_data.json:ro",
        '--restart', 'unless-stopped',
        $image
    )

    Write-Success 'Identity Registry API started at http://localhost:9090'
    Write-Info "Container name: $IdentityRegistryContainer"
}

# Function to run Identity Registry Adapter service
function Start-IdentityRegistryAdapter {
    Write-Info 'Starting Identity Registry Adapter service...'

    Remove-ExistingContainer $IdentityRegistryAdapterContainer

    $image = Initialize-Image 'Identity Registry Adapter' $IdentityRegistryAdapterDir $IdentityRegistryAdapterImage $IdentityRegistryAdapterLocalImage 'IDENTITY_REGISTRY_ADAPTER_BUILD_LOCAL'

    Write-Step 'Starting Identity Registry Adapter container...'
    Start-Container $IdentityRegistryAdapterContainer @(
        '-d',
        '--name', $IdentityRegistryAdapterContainer,
        '-p', '9091:9091',
        '-e', 'BAL_CONFIG_VAR_SERVICEURL=http://host.docker.internal:9090',
        '-e', 'BAL_CONFIG_VAR_CHOREOAPIKEY=your-api-key',
        '-e', 'BAL_CONFIG_VAR_PORT=9091',
        '--restart', 'unless-stopped',
        $image
    )

    Write-Success 'Identity Registry Adapter started at http://localhost:9091'
    Write-Info 'GraphQL endpoint: http://localhost:9091/'
    Write-Info "Container name: $IdentityRegistryAdapterContainer"
}

# Function to run the Civil Registry API service
function Start-CivilRegistry {
    Write-Info 'Starting Civil Registry API service...'

    Remove-ExistingContainer $CivilRegistryContainer

    $image = Initialize-Image 'Civil Registry API' $CivilRegistryDir $CivilRegistryImage $CivilRegistryLocalImage 'CIVIL_REGISTRY_BUILD_LOCAL'

    Write-Step 'Starting Civil Registry API container...'
    $mockData = ConvertTo-DockerPath (Join-Path $CivilRegistryDir 'mock_data.json')
    Start-Container $CivilRegistryContainer @(
        '-d',
        '--name', $CivilRegistryContainer,
        '-p', '8080:8080',
        '-v', "${mockData}:/app/mock_data.json:ro",
        '--restart', 'unless-stopped',
        $image
    )

    Write-Success 'Civil Registry API started at http://localhost:8080'
    Write-Info 'GraphQL endpoint: http://localhost:8080/graphql'
    Write-Info 'API docs: http://localhost:8080/docs'
    Write-Info "Container name: $CivilRegistryContainer"
}

# Function to run the passport app
function Start-PassportApp {
    Write-Info 'Starting Online Passport App...'

    Remove-ExistingContainer $PassportAppContainer

    $image = Initialize-Image 'Online Passport App' $PassportAppDir $PassportAppImage $PassportAppLocalImage 'PASSPORT_APP_BUILD_LOCAL'

    Write-Step 'Starting Online Passport App container...'
    # This container is NOT on the exchange-network. Like any outside consumer it
    # uses only the exchange's public entry point, the gateway on 9081, for both
    # its token and its queries. It reaches the gateway via host.docker.internal
    # (the same host alias the orchestration engine uses for data sources in
    # ndx/config/openndx/oe.yaml); `localhost` here would mean the container itself.
    # The credentials go to Docker through this process's environment (`-e NAME`
    # with no value) instead of as `-e NAME=value` arguments: before PowerShell
    # 7.3, a native command's arguments lose embedded double quotes, which would
    # change a secret that contains one. The variables are put back afterwards.
    $credentialVariables = @{
        CLIENT_ID     = $env:M2M_CLIENT_ID
        CLIENT_SECRET = $env:M2M_CLIENT_SECRET
    }
    $originalEnvironment = @{}
    foreach ($name in $credentialVariables.Keys) {
        $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    try {
        foreach ($name in $credentialVariables.Keys) {
            Set-Item -LiteralPath "Env:$name" -Value $credentialVariables[$name]
        }
        Start-Container $PassportAppContainer @(
            '-d',
            '--name', $PassportAppContainer,
            '-p', '3000:3000',
            '-e', 'CLIENT_ID',
            '-e', 'CLIENT_SECRET',
            '-e', 'NDX_GRAPHQL_API_URL=http://host.docker.internal:9081/public/graphql',
            '-e', 'TOKEN_URL=http://host.docker.internal:9081/oauth2/token',
            '-e', 'TOKEN_RESOURCE=http://api.openndx.local',
            '-e', 'TOKEN_SCOPE=getdata',
            '--add-host=host.docker.internal:host-gateway',
            '--restart', 'unless-stopped',
            $image
        )
    }
    finally {
        foreach ($name in $credentialVariables.Keys) {
            if ($null -eq $originalEnvironment[$name]) {
                Remove-Item -LiteralPath "Env:$name" -ErrorAction Ignore
            }
            else {
                Set-Item -LiteralPath "Env:$name" -Value $originalEnvironment[$name]
            }
        }
    }

    Write-Success 'Online Passport App started at http://localhost:3000'
    Write-Info "Container name: $PassportAppContainer"
}

# Function to build all services locally
function Build-All {
    Write-Info 'Building all services locally...'

    $buildSuccess = $true

    Write-Info '=== Building Identity Registry API ==='
    if (-not (Build-Image 'Identity Registry API' $IdentityRegistryDir $IdentityRegistryLocalImage)) {
        $buildSuccess = $false
        Write-Err 'Failed to build Identity Registry API'
    }

    Write-Info '=== Building Identity Registry Adapter ==='
    if (-not (Build-Image 'Identity Registry Adapter' $IdentityRegistryAdapterDir $IdentityRegistryAdapterLocalImage)) {
        $buildSuccess = $false
        Write-Err 'Failed to build Identity Registry Adapter'
    }

    Write-Info '=== Building Civil Registry API ==='
    if (-not (Build-Image 'Civil Registry API' $CivilRegistryDir $CivilRegistryLocalImage)) {
        $buildSuccess = $false
        Write-Err 'Failed to build Civil Registry API'
    }

    Write-Info '=== Building Online Passport App ==='
    if (-not (Build-Image 'Online Passport App' $PassportAppDir $PassportAppLocalImage)) {
        $buildSuccess = $false
        Write-Err 'Failed to build Online Passport App'
    }

    if ($buildSuccess) {
        Write-Success 'All images built successfully!'
        Write-Info "Run them with: $ScriptName build-run, or set the *_BUILD_LOCAL settings in ndx/.env to true"
    }
    else {
        Write-Err 'Some builds failed. Please check the errors above.'
        Stop-Script
    }
}

# Function to run all services
function Start-All {
    Write-Info 'Starting all services...'
    Write-Warn 'Services will run in Docker containers'

    Start-IdentityRegistry
    Start-Sleep -Seconds 2
    Start-IdentityRegistryAdapter
    Start-Sleep -Seconds 2
    Start-CivilRegistry
    Start-Sleep -Seconds 2
    Start-PassportApp

    Write-Host ''
    Write-Success 'All services started successfully!'
    Write-Host ''
    Write-Info 'Service URLs:'
    Write-Info '  Identity Registry API:               http://localhost:9090'
    Write-Info '  Identity Registry Adapter (GraphQL): http://localhost:9091/'
    Write-Info '  Civil Registry API:                  http://localhost:8080'
    Write-Info '  Civil Registry GraphQL:              http://localhost:8080/graphql'
    Write-Info '  Civil Registry API Docs:             http://localhost:8080/docs'
    Write-Info '  Online Passport App:                 http://localhost:3000'
    Write-Host ''
    Write-Info 'To view logs:'
    Write-Info "  docker logs -f $IdentityRegistryContainer"
    Write-Info "  docker logs -f $IdentityRegistryAdapterContainer"
    Write-Info "  docker logs -f $CivilRegistryContainer"
    Write-Info "  docker logs -f $PassportAppContainer"
    Write-Host ''
    Write-Info 'To stop all services:'
    Write-Info "  docker stop $IdentityRegistryContainer $IdentityRegistryAdapterContainer $CivilRegistryContainer $PassportAppContainer"
}

# Function to stop all services
function Stop-All {
    Write-Info 'Stopping all services...'

    # Try every member before failing, so one stuck container does not leave the
    # others running.
    $existing = Get-ContainerName -All
    $failed = [System.Collections.Generic.List[string]]::new()
    foreach ($container in @($IdentityRegistryContainer, $IdentityRegistryAdapterContainer, $CivilRegistryContainer, $PassportAppContainer)) {
        if ($existing -notcontains $container) { continue }
        Write-Step "Stopping and removing container: $container"
        if (Remove-Container $container) {
            Write-Success "Container removed: $container"
        }
        else {
            Write-Err "Could not remove container: $container"
            $failed.Add($container)
        }
    }

    if ($failed.Count -gt 0) {
        Write-Err "Still present: $($failed -join ', '). Check with 'docker ps -a' and retry."
        Stop-Script
    }

    Write-Success 'All services stopped'
}

# Function to show service status
function Show-Status {
    Write-Info 'Service Status:'
    Write-Host ''

    $running = Get-ContainerName
    foreach ($container in @($IdentityRegistryContainer, $IdentityRegistryAdapterContainer, $CivilRegistryContainer, $PassportAppContainer)) {
        if ($running -contains $container) {
            # The container can disappear between the listing and the inspection,
            # so check the result rather than print an empty start time.
            $global:LASTEXITCODE = 0
            try {
                $startedAt = docker inspect -f '{{.State.StartedAt}}' $container 2>$null
                $inspected = ($LASTEXITCODE -eq 0 -and $startedAt)
            }
            catch {
                $inspected = $false
            }
            if ($inspected) {
                Write-Success "${container}: Running (since $startedAt)"
            }
            elseif (Test-ContainerGone $container) {
                Write-Warn "${container}: No longer present"
            }
            else {
                Write-Warn "${container}: Running, but its status could not be read"
            }
        }
        else {
            Write-Warn "${container}: Not running"
        }
    }
}

# Function to display usage
function Show-Usage {
    @"
Usage: $ScriptName [COMMAND]

Commands:
  identity-registry          Run only the Identity Registry API (port 9090)
  identity-registry-adapter  Run only the Identity Registry Adapter (GraphQL, port 9091)
  civil-registry             Run only the Civil Registry API (port 8080)
  passport-app               Run only the Online Passport App (port 3000)
  all                        Run all services (default)
  build                      Build all images from this checkout (tagged farajaland/<name>:local)
  build-run                  Build all images from this checkout and run them
  stop                       Stop all running services
  status                     Show status of all services
  help                       Show this help message

Settings (read from the environment, then ndx/.env):
  IDENTITY_REGISTRY_BUILD_LOCAL          true builds the Identity Registry API from this checkout; false pulls its image (default: false)
  IDENTITY_REGISTRY_ADAPTER_BUILD_LOCAL  Same for the Identity Registry Adapter (default: false)
  CIVIL_REGISTRY_BUILD_LOCAL             Same for the Civil Registry API (default: false)
  PASSPORT_APP_BUILD_LOCAL               Same for the passport app (default: false)
  IDENTITY_REGISTRY_IMAGE                Image pulled for the Identity Registry API (default: ghcr.io/openndx/identity-registry-api:v0.2.0)
  IDENTITY_REGISTRY_ADAPTER_IMAGE        Image pulled for the Identity Registry Adapter (default: ghcr.io/openndx/identity-registry-adapter:v0.1.0)
  CIVIL_REGISTRY_IMAGE                   Image pulled for the Civil Registry API (default: ghcr.io/openndx/civil-registry-api:v0.2.0)
  PASSPORT_APP_IMAGE                     Image pulled for the passport app (default: ghcr.io/openndx/online-passport-app:v0.2.0)

Examples:
  $ScriptName identity-registry                      # Run only the Identity Registry API
  $ScriptName all                                    # Run all services
  $ScriptName build                                  # Build all images locally
  $ScriptName build-run                              # Build and run all services
  $ScriptName stop                                   # Stop all services
  `$env:PASSPORT_APP_BUILD_LOCAL='true'; $ScriptName all   # Run all services, building only the passport app from this checkout
  `$env:CIVIL_REGISTRY_IMAGE='ghcr.io/openndx/civil-registry-api:v0.3.0'; $ScriptName civil-registry  # Run another version

Service Information:
  Identity Registry API:      Mock identity registry REST API (Ballerina)
  Identity Registry Adapter:  GraphQL adapter for the Identity Registry API (Ballerina)
  Civil Registry API:         Mock birth registration GraphQL API (Python/FastAPI)

Docker Images (pulled / built locally):
  Identity Registry API:      $IdentityRegistryImage / $IdentityRegistryLocalImage
  Identity Registry Adapter:  $IdentityRegistryAdapterImage / $IdentityRegistryAdapterLocalImage
  Civil Registry API:         $CivilRegistryImage / $CivilRegistryLocalImage
  Passport App:               $PassportAppImage / $PassportAppLocalImage

"@ | Write-Host
}

$ScriptName = './run-member-services.ps1'

function Invoke-Main {
    # Always check Docker first (except for help)
    if ($Command -notin @('help', '-h', '--help')) {
        Test-Docker
    }

    switch ($Command) {
        'identity-registry' { Start-IdentityRegistry }
        'identity-registry-adapter' { Start-IdentityRegistryAdapter }
        'civil-registry' { Start-CivilRegistry }
        'passport-app' { Start-PassportApp }
        'all' {
            # Check every selection before starting anything, so a typo does not
            # leave only some of the services started.
            Test-BuildSetting @($BuildLocal.Keys)
            Start-All
        }
        'build' { Build-All }
        'build-run' {
            # Build every service from this checkout as it starts.
            foreach ($name in @($BuildLocal.Keys)) { $BuildLocal[$name] = 'true' }
            Start-All
        }
        'stop' { Stop-All }
        'status' { Show-Status }
        { $_ -in @('-h', '--help', 'help') } { Show-Usage }
        default {
            Write-Err "Unknown command: $Command"
            Write-Host ''
            Show-Usage
            Stop-Script
        }
    }
}

# Containers are stopped only if the script is interrupted (Ctrl+C), not when it
# fails or finishes: init.ps1 stops them itself on exit.
$exitCode = 0
$finished = $false
try {
    Invoke-Main
    $finished = $true
}
catch {
    $finished = $true
    $exitCode = 1
    if ($_.Exception.Message -ne $ExitMarker) {
        Write-Err "Command failed at line $($_.InvocationInfo.ScriptLineNumber): $($_.InvocationInfo.Line.Trim())"
        Write-Err $_.Exception.Message
    }
}
finally {
    if (-not $finished -and $StartedContainers.Count -gt 0) {
        Write-Host ''
        Write-Warn 'Script interrupted. Stopping containers started by this script...'
        # Remove-Container does not need the container to be running or listed
        # (a container interrupted mid-start may be neither), treats an absent one
        # as done, and does not throw, so every recorded container gets a try.
        $remaining = [System.Collections.Generic.List[string]]::new()
        foreach ($container in $StartedContainers) {
            Write-Step "Stopping container: $container"
            if (-not (Remove-Container $container)) {
                Write-Err "Could not remove container: $container"
                $remaining.Add($container)
            }
        }
        if ($remaining.Count -gt 0) {
            Write-Warn "Cleanup incomplete. Still present: $($remaining -join ', '). Check with 'docker ps -a' and retry: $ScriptName stop"
            $exitCode = 1
        }
        else {
            Write-Success 'Cleanup complete'
        }
    }
}
exit $exitCode
