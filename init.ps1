#Requires -Version 7.2
#
# Master script to run both NDX infrastructure and member services.
# PowerShell counterpart of init.sh: it does the same steps in the same order.
# Unlike init.sh it needs neither jq nor openssl.
#
# Usage: ./init.ps1
#
# Environment Variables:
#   CLEAN_START - Controls volume cleanup behavior (default: true)
#                 true:  Removes Docker volumes on exit (fresh start every time)
#                 false: Preserves Docker volumes (faster restarts, keeps data)
#
# Examples:
#   ./init.ps1                           # Default: Clean volumes on exit
#   $env:CLEAN_START = 'false'; ./init.ps1   # Preserve data between runs

$ErrorActionPreference = 'Stop'
# Invoke-WebRequest's progress bar slows requests down and clutters the output.
$ProgressPreference = 'SilentlyContinue'

Write-Host "=== Starting script at $(Get-Date -Format 'ddd MMM dd HH:mm:ss yyyy') ==="

# Marker for errors already reported to the user, so the top level only sets the
# exit code.
$ExitMarker = 'OPENNDX_SCRIPT_EXIT'

# Directories
$ScriptDir = $PSScriptRoot
$NdxDir = Join-Path $ScriptDir 'ndx'
$MembersDir = Join-Path $ScriptDir 'members'
$MemberServicesScript = Join-Path $MembersDir 'run-member-services.ps1'

# Settings shared with Docker Compose, read from ndx/.env (a variable set in the
# shell overrides it). The secrets must match what Compose gives ThunderID and
# the OpenNDX services, so this script must not keep its own copies.
. (Join-Path $ScriptDir 'scripts/settings.ps1')
$IdpPort = Get-Setting IDP_PORT '8090'
$IdpIssuer = Get-Setting IDP_ISSUER "http://localhost:$IdpPort"
$DbUser = Get-Setting DB_USER 'exchange'
$ConsentPortalUrl = Get-Setting CONSENT_PORTAL_URL 'http://localhost:5173'
$AdminCliSecret = Get-Setting ADMIN_CLI_SECRET '1234'
$GatewayClientSecret = Get-Setting GATEWAY_CLIENT_SECRET '1234'
$PassportClientSecret = Get-Setting PASSPORT_CLIENT_SECRET '1234'
$MockUserPassword = Get-Setting MOCK_USER_PASSWORD 'Abc12#45'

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

# CLEAN_START is read when it is used, as in init.sh.
function Test-CleanStart {
    $value = if ($env:CLEAN_START) { $env:CLEAN_START } else { 'true' }
    return ($value -ceq 'true')
}

# An HTTP request that never throws on an HTTP error status, like curl without
# -f. Status is 0 when no response arrived (curl's "000"); Content is the
# response body. Requests time out after 60 seconds by default, so a stalled
# server reaches the caller's failure path instead of hanging startup.
function Invoke-Http {
    param(
        [string]$Method = 'GET',
        [Parameter(Mandatory)][string]$Uri,
        [hashtable]$Headers = @{},
        $Body = $null,
        [string]$ContentType = $null,
        [int]$TimeoutSec = 60
    )

    $request = @{
        Method             = $Method
        Uri                = $Uri
        Headers            = $Headers
        SkipHttpErrorCheck = $true
    }
    if ($null -ne $Body) { $request.Body = $Body }
    if ($ContentType) { $request.ContentType = $ContentType }
    $request.TimeoutSec = $TimeoutSec

    try {
        $response = Invoke-WebRequest @request
        # The body is raw bytes when the response names no text content type.
        $content = $response.Content
        if ($content -is [byte[]]) { $content = [Text.Encoding]::UTF8.GetString($content) }
        return [pscustomobject]@{ Status = [int]$response.StatusCode; Content = [string]$content }
    }
    catch {
        return [pscustomobject]@{ Status = 0; Content = '' }
    }
}

# Known ThunderID 1.1.1 issue: it HTML-escapes the password typed at sign-in
# (& becomes &amp;) but stores a password it imports as given, so the demo
# citizen cannot sign in if MOCK_USER_PASSWORD contains & < > ' or ". The
# password itself is fine, so warn rather than refuse it.
function Write-MockUserPasswordWarning {
    if ($MockUserPassword -match '[&<>''"]') {
        Write-Warn 'MOCK_USER_PASSWORD contains & < > '' or ". Because of a ThunderID 1.1.1 issue, the demo citizen cannot sign in with it (see SETUP.md).'
    }
}

# Resolves a {{ .PLACEHOLDER }} template var by literal substitution (this
# file is imported directly via /import, which - unlike thunderid-setup's own
# bootstrap - does not apply SubstituteEnvironmentVariables), then POSTs the
# result to ThunderID's /import API using the admin token minted above.
function Import-ThunderIdResource {
    param([string]$Label, [string]$YamlFile, [string]$Placeholder, [string]$Value)

    # Insert the value as literal text, so a secret may contain any character.
    # The placeholders sit inside double-quoted YAML strings, so backslashes and
    # double quotes are escaped, and control characters (a raw line break would
    # be folded or rejected by the YAML parser) become \uXXXX escapes.
    $yamlValue = $Value.Replace('\', '\\').Replace('"', '\"')
    $yamlValue = [regex]::Replace($yamlValue, '[\x00-\x1F\x7F\u0085  ]', {
        param($m) '\u{0:X4}' -f [int][char]$m.Value
    })
    $resolved = [IO.File]::ReadAllText($YamlFile).TrimEnd("`n").Replace($Placeholder, $yamlValue)
    $payload = [ordered]@{
        content = $resolved
        options = [ordered]@{ upsert = $true; continueOnError = $false; target = 'runtime' }
    } | ConvertTo-Json -Depth 5 -Compress

    $import = Invoke-Http -Method POST -Uri "http://$ThunderIdUrl/import" `
        -Headers @{ Authorization = "Bearer $AdminToken" } `
        -Body $payload -ContentType 'application/json; charset=utf-8'

    $failed = 'unknown'
    try {
        $summaryFailed = ($import.Content | ConvertFrom-Json).summary.failed
        if ($null -ne $summaryFailed) { $failed = [string]$summaryFailed }
    }
    catch {
        # An empty or non-JSON response leaves $failed as "unknown", an error below.
    }

    if ($failed -eq '0') {
        Write-Success "$Label registered successfully"
    }
    else {
        Write-Err "Failed to register $Label (HTTP response below)"
        Write-Err "Response: $($import.Content)"
        Stop-Script
    }
}

# The PEM form of the public key in an X.509 certificate file, the output of
# `openssl x509 -pubkey -noout` without its trailing newline.
function Get-PublicKeyPem {
    param([string]$CertFile)

    $certType = [System.Security.Cryptography.X509Certificates.X509Certificate2]
    try {
        $cert = $certType::CreateFromPem([IO.File]::ReadAllText($CertFile))
    }
    catch {
        $cert = $certType::new($CertFile)
    }

    $base64 = [Convert]::ToBase64String($cert.PublicKey.ExportSubjectPublicKeyInfo())
    $lines = for ($i = 0; $i -lt $base64.Length; $i += 64) {
        $base64.Substring($i, [Math]::Min(64, $base64.Length - $i))
    }
    return "-----BEGIN PUBLIC KEY-----`n$($lines -join "`n")`n-----END PUBLIC KEY-----"
}

# Registers (PUT) an APISIX route and returns the HTTP status code.
function Set-ApisixRoute {
    param([Parameter(Mandatory)]$Route)

    $result = Invoke-Http -Method PUT -Uri 'http://localhost:9180/apisix/admin/routes' `
        -Headers @{ 'X-API-KEY' = 'demo-apisix-admin-key' } `
        -Body ($Route | ConvertTo-Json -Depth 10 -Compress) -ContentType 'application/json; charset=utf-8'
    return $result
}

# Function to cleanup on exit
function Invoke-Cleanup {
    param([int]$ExitCode)

    # Exit codes 130 (Ctrl+C) and 143 (SIGTERM) are normal user-initiated stops
    if ($ExitCode -ne 0 -and $ExitCode -ne 130 -and $ExitCode -ne 143) {
        Write-Err "Script failed with exit code: $ExitCode"
    }

    Write-Info 'Stopping all services...'

    # run-member-services.ps1 starts the member services with `docker run`,
    # outside Compose, so `docker compose down` below leaves them running.
    # A failure here must not skip the Compose teardown.
    Write-Info 'Stopping member services...'
    $global:LASTEXITCODE = 0
    $stopFailed = $false
    try {
        & $MemberServicesScript stop
        if ($LASTEXITCODE -ne 0) { $stopFailed = $true }
    }
    catch {
        $stopFailed = $true
    }
    if ($stopFailed) {
        Write-Warn 'Could not stop the member services. Run ./members/run-member-services.ps1 stop'
    }

    # Stop docker compose services
    Write-Info 'Stopping NDX infrastructure services...'

    # Remove volumes based on CLEAN_START environment variable
    # Set CLEAN_START=false to preserve data between runs
    Set-Location $NdxDir
    $downArgs = @('down')
    if (Test-CleanStart) {
        Write-Info 'Removing volumes (set CLEAN_START=false to preserve data)...'
        $downArgs += '-v'
    }
    else {
        Write-Info 'Preserving volumes...'
    }

    # Report a failed teardown instead of claiming success. This runs in the
    # `finally` block, so it must not throw: the original startup error and exit
    # code stay intact even when cleanup fails too.
    $global:LASTEXITCODE = 0
    $downFailed = $false
    try {
        docker compose @downArgs
        if ($LASTEXITCODE -ne 0) { $downFailed = $true }
    }
    catch {
        $downFailed = $true
    }
    if ($downFailed) {
        Write-Err "Failed: docker compose $($downArgs -join ' ')"
        Write-Err "Some services may still be running. Retry with: cd ndx; docker compose $($downArgs -join ' ')"
        return
    }

    Write-Success 'All services stopped'
}

function Invoke-Main {
    # Check if docker is running
    if (-not (Test-Native { docker info })) {
        Write-Err 'Docker is not running. Please start Docker and try again.'
        Stop-Script
    }

    # Check that Docker Compose v2 (`docker compose`) is available
    if (-not (Test-Native { docker compose version })) {
        Write-Err "Docker Compose v2 ('docker compose') is not installed."
        Write-Host '  - Docker Desktop includes it'
        Write-Host '  - Linux: install the Compose plugin, see https://docs.docker.com/compose/install/linux/'
        Stop-Script
    }

    Write-MockUserPasswordWarning

    Write-Info 'Starting OpenNDX Farajaland - All Services'
    Write-Info '==========================================='
    Write-Host ''

    # Show cleanup behavior
    if (Test-CleanStart) {
        Write-Info 'Volume cleanup: Enabled (set CLEAN_START=false to preserve data)'
    }
    else {
        Write-Info 'Volume cleanup: Disabled (data will be preserved between runs)'
    }
    Write-Host ''

    # Initialize Variables. This script runs on the host, so it reaches ThunderID
    # at the published localhost:8090 port - no hosts-file entry and no host-IP
    # detection are needed for this local-only stack.
    $env:IDP_PORT = $IdpPort
    $script:ThunderIdUrl = "localhost:$IdpPort"

    # The OIDC issuer, IDP_ISSUER in ndx/.env (http://localhost:8090). The browser
    # reaches it directly; consent-engine and OE validate the token `iss` against
    # the same value, and APISIX must too. JWKS is fetched server-side over Docker
    # DNS (thunderid:8090).
    $issuerUrl = $IdpIssuer

    # Start NDX infrastructure services
    Write-Info 'Starting NDX infrastructure services (docker compose)...'
    Set-Location $NdxDir

    if (-not (Test-Path -LiteralPath 'compose.yml' -PathType Leaf)) {
        Write-Err 'compose.yml not found in ndx directory'
        Stop-Script
    }

    # Start docker compose in detached mode
    docker compose up -d
    if ($LASTEXITCODE -ne 0) {
        Write-Err 'Failed to start docker compose services'
        Stop-Script
    }

    Write-Success 'NDX infrastructure services started'
    Write-Host ''
    Write-Info 'Running services:'
    Write-Info '  - etcd (ports 2379, 2380)'
    Write-Info '  - API Gateway (ports 9081, 9180)'
    Write-Info '  - Policy Decision Point (port 8082)'
    Write-Info '  - Consent Engine (port 8081)'
    Write-Info '  - Orchestration Engine (port 4000)'
    Write-Info '  - PostgreSQL (port 5432)'
    Write-Host ''

    # Wait for infrastructure services to be ready
    Write-Info 'Waiting for infrastructure services to be ready...'
    Start-Sleep -Seconds 20

    # Check if postgres is ready
    Write-Info 'Checking PostgreSQL health...'
    for ($i = 1; $i -le 30; $i++) {
        if (Test-Native { docker compose exec -T postgres pg_isready -U $DbUser }) {
            Write-Success 'PostgreSQL is ready'
            break
        }
        if ($i -eq 30) {
            Write-Warn 'PostgreSQL health check timeout, continuing anyway...'
        }
        Start-Sleep -Seconds 1
    }

    Write-Info 'Checking ThunderID health...'

    for ($i = 1; $i -le 30; $i++) {
        # ThunderID's own convention: any HTTP response (including 401) means the
        # server is up - don't exit on a failed request, just retry.
        $health = Invoke-Http -Uri "http://$ThunderIdUrl/" -TimeoutSec 10

        if ($health.Status -ne 0) {
            Write-Success "ThunderID is ready (HTTP $($health.Status))"
            break
        }
        Write-Info "ThunderID not reachable yet, retrying... ($i/30)"

        if ($i -eq 30) {
            Write-Err 'ThunderID health check failed after 30 attempts'
            Write-Err 'Please check if the ThunderID containers are running properly:'
            Write-Err "  docker compose -f $NdxDir/compose.yml logs thunderid thunderid-setup thunderid-db-init"
            Write-Err ''
            Write-Err 'The script will now exit. Please resolve the issue and try again.'
            Stop-Script
        }

        Start-Sleep -Seconds 2
    }

    # The API Gateway client, the Consent Portal client, CORS, the OE resource
    # server and the Citizen user type are infrastructure - provisioned
    # declaratively at startup by thunderid-setup's in-process bootstrap
    # (config/thunderid/bootstrap/02..07-*.yaml, see compose.yml). Nothing left
    # for this script to POST for those; the client ids/secrets below just have
    # to agree with those files (see ndx/.env).
    $gatewayClientId = 'ndx-api-gateway'
    $clientId = $gatewayClientId

    $portalClientId = 'CONSENT_PORTAL_APP'

    Write-Success 'ThunderID infra apps, CORS, and the OE resource server were already provisioned by thunderid-setup'
    Write-Info "API Gateway Client ID: $clientId"
    Write-Info "Consent Portal Client ID: $portalClientId"
    Write-Host ''

    # The passport app, by contrast, is a data-consumer application, not exchange
    # infrastructure - in a real deployment it would be onboarded at runtime,
    # after the exchange is already up, through whatever registration flow the
    # exchange operator exposes. We register it the same way here: mint a
    # system-scoped management token from admin-cli (created by
    # config/thunderid/bootstrap/02-admin-cli.yaml), then POST its declarative
    # resource file to ThunderID's authenticated /import API - the same
    # import mechanism thunderid-setup itself uses internally, just invoked
    # explicitly and after the fact rather than at boot. This is a convenience so
    # trying the passport app doesn't require hand-crafting a REST payload; it is
    # not a stand-in for the real (manual, admin-console/API) onboarding flow.
    Write-Info 'Registering the Passport Application data-consumer app...'
    $m2mClientId = 'passport-app'
    $m2mClientSecret = $PassportClientSecret

    # The image-shipped "System" resource server's identifier (see
    # config/thunderid/bootstrap/02-admin-cli.yaml's resourceServerId) - since 1.0.1,
    # ThunderID requires client_credentials token requests to name a target resource
    # explicitly via `resource`, unlike 0.48. This built-in resource's identifier
    # is fixed at https://localhost:8090/mcp even when ThunderID serves HTTP;
    # it is an OAuth audience string, not a URL this script connects to.
    $systemResourceServer = 'https://localhost:8090/mcp'
    $basicCredentials = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("ADMIN_CLI:$AdminCliSecret"))
    $adminTokenResponse = Invoke-Http -Method POST -Uri "http://$ThunderIdUrl/oauth2/token" `
        -Headers @{ Authorization = "Basic $basicCredentials" } `
        -ContentType 'application/x-www-form-urlencoded' `
        -Body @{ grant_type = 'client_credentials'; scope = 'system'; resource = $systemResourceServer }
    $script:AdminToken = $null
    try {
        $script:AdminToken = ($adminTokenResponse.Content | ConvertFrom-Json).access_token
    }
    catch {
        # An empty or non-JSON response is reported below.
    }

    if ([string]::IsNullOrEmpty($script:AdminToken)) {
        Write-Err 'Failed to mint admin-cli management token'
        Write-Err "Response was: $($adminTokenResponse.Content)"
        Stop-Script
    }

    Import-ThunderIdResource -Label 'Passport Application' `
        -YamlFile (Join-Path $NdxDir 'config/thunderid/data-consumers/passport-application.yaml') `
        -Placeholder '{{ .PASSPORT_CLIENT_SECRET }}' -Value $m2mClientSecret
    Write-Info "Passport Application Client ID: $m2mClientId"
    Write-Host ''

    # The demo citizen user gets the same treatment as the passport app above:
    # not exchange infrastructure, so registered explicitly at runtime rather
    # than as part of ThunderID's own boot sequence (see
    # config/thunderid/demo-citizens/mock-user.yaml).
    Write-Info 'Registering the demo citizen user...'
    Import-ThunderIdResource -Label 'Demo citizen user (suresh)' `
        -YamlFile (Join-Path $NdxDir 'config/thunderid/demo-citizens/mock-user.yaml') `
        -Placeholder '{{ .MOCK_USER_PASSWORD }}' -Value $MockUserPassword
    Write-Info 'Demo citizen username: suresh'
    Write-Host ''

    # Extract ThunderID's RS256 signing public key so APISIX can verify token
    # signatures locally (public_key mode). We validate locally rather than via JWKS
    # because the issuer is http://localhost:8090: the JWKS URL advertised in the
    # discovery document would be http://localhost:8090/oauth2/jwks, which the APISIX
    # container cannot reach (there, localhost means APISIX itself). Local verification
    # needs no network call to the IdP, so the issuer host is only ever compared as a
    # string (claim_validator.issuer.valid_issuers), never dereferenced.
    Write-Info 'Extracting ThunderID signing public key for APISIX token validation...'
    $thunderIdContainer = docker compose ps -q thunderid
    if ([string]::IsNullOrWhiteSpace($thunderIdContainer)) {
        Write-Err 'Could not find the thunderid container to extract its signing key'
        Stop-Script
    }
    $signingCertFile = [IO.Path]::GetTempFileName()
    try {
        if (-not (Test-Native { docker cp "${thunderIdContainer}:/opt/thunderid/config/certs/signing.cert" $signingCertFile })) {
            Write-Err 'Failed to copy the signing certificate from the thunderid container'
            Stop-Script
        }
        try {
            $idpPublicKey = Get-PublicKeyPem $signingCertFile
        }
        catch {
            $idpPublicKey = $null
        }
    }
    finally {
        Remove-Item -LiteralPath $signingCertFile -Force -ErrorAction SilentlyContinue
    }
    if ([string]::IsNullOrEmpty($idpPublicKey)) {
        Write-Err 'Failed to extract the ThunderID signing public key from the certificate'
        Stop-Script
    }
    Write-Success 'Extracted ThunderID signing public key'
    Write-Host ''

    $discovery = "http://thunderid:$IdpPort/.well-known/openid-configuration"

    # Register Orchestration Engine Routes
    Write-Info 'Exposing OE Endpoints Publicly with OpenID Connect Authentication'
    $oeRoute = [ordered]@{
        uri      = '/public/*'
        methods  = @('GET', 'POST')
        upstream = [ordered]@{ type = 'roundrobin'; nodes = [ordered]@{ 'orchestration-engine:4000' = 1 } }
        plugins  = [ordered]@{
            'openid-connect' = [ordered]@{
                client_id                         = $clientId
                client_secret                     = $GatewayClientSecret
                discovery                         = $discovery
                bearer_only                       = $true
                public_key                        = $idpPublicKey
                token_signing_alg_values_expected = 'RS256'
                claim_validator                   = [ordered]@{ issuer = [ordered]@{ valid_issuers = @($issuerUrl) } }
                set_userinfo_header               = $true
            }
        }
        id       = 'oe-endpoint'
    }
    $oeRouteResult = Set-ApisixRoute $oeRoute

    if ($oeRouteResult.Status -ne 200 -and $oeRouteResult.Status -ne 201) {
        Write-Err ('Failed to register OE public routes (HTTP {0:000})' -f $oeRouteResult.Status)
        Stop-Script
    }

    # Consumer apps reach the identity provider's token endpoint through the
    # exchange's public entry point, as they would in production. ThunderID's own
    # port stays on this machine (see ndx/compose.yml).
    Write-Info 'Exposing the ThunderID token endpoint through the API gateway'
    $tokenRoute = [ordered]@{
        uri      = '/oauth2/token'
        methods  = @('POST')
        upstream = [ordered]@{ type = 'roundrobin'; nodes = [ordered]@{ "thunderid:$IdpPort" = 1 } }
        id       = 'idp-token-endpoint'
    }
    $tokenRouteResult = Set-ApisixRoute $tokenRoute

    if ($tokenRouteResult.Status -ne 200 -and $tokenRouteResult.Status -ne 201) {
        Write-Err ('Failed to register the token endpoint route (HTTP {0:000})' -f $tokenRouteResult.Status)
        Stop-Script
    }

    Write-Success 'Token endpoint route registered'
    Write-Host ''

    Write-Info 'Exposing Required Consent Engine Endpoints Publicly with OpenID Connect Authentication'

    $consentRoute = [ordered]@{
        uris     = @('/api/v1/consents', '/api/v1/consents/*')
        methods  = @('GET', 'PUT', 'OPTIONS')
        upstream = [ordered]@{ type = 'roundrobin'; nodes = [ordered]@{ 'consent-engine:8081' = 1 } }
        plugins  = [ordered]@{
            'openid-connect' = [ordered]@{
                client_id                           = $clientId
                client_secret                       = $GatewayClientSecret
                discovery                           = $discovery
                bearer_only                         = $true
                public_key                          = $idpPublicKey
                token_signing_alg_values_expected   = 'RS256'
                claim_validator                     = [ordered]@{ issuer = [ordered]@{ valid_issuers = @($issuerUrl) } }
                set_userinfo_header                 = $true
                access_token_in_authorization_header = $true
            }
            'cors'           = [ordered]@{
                allow_origins = $ConsentPortalUrl
                allow_headers = '*'
                allow_methods = 'GET,PUT,OPTIONS'
            }
        }
        id       = 'consent-endpoint'
    }
    $consentRouteResult = Set-ApisixRoute $consentRoute

    if ($consentRouteResult.Status -ne 200 -and $consentRouteResult.Status -ne 201) {
        Write-Err ('Failed to register consent engine routes (HTTP {0:000})' -f $consentRouteResult.Status)
        Stop-Script
    }

    Write-Success 'Consent engine routes registered successfully'
    Write-Host ''

    Write-Info 'Exposing Required Audit Service Endpoints Publicly'

    $auditRoute = [ordered]@{
        uri      = '/api/audit-logs'
        methods  = @('GET')
        upstream = [ordered]@{ type = 'roundrobin'; nodes = [ordered]@{ 'audit-service:3001' = 1 } }
        id       = 'audit-endpoint'
    }
    $auditRouteResult = Set-ApisixRoute $auditRoute

    if ($auditRouteResult.Status -ne 200 -and $auditRouteResult.Status -ne 201) {
        Write-Err ('Failed to register audit service routes (HTTP {0:000})' -f $auditRouteResult.Status)
        Write-Err "Response: $($auditRouteResult.Content)"
        Stop-Script
    }

    Write-Success 'Audit Service public routes registered successfully'
    Write-Host ''

    Write-Success '=========================================='
    Write-Success 'M2M Application Credentials'
    Write-Success '=========================================='
    Write-Info 'Application Name: Passport Application'
    Write-Info "Client ID:        $m2mClientId"
    Write-Info "Client Secret:    $m2mClientSecret"
    Write-Success '=========================================='
    Write-Host ''
    Write-Info 'Mock user - Username: suresh'
    Write-Info "Mock user - Password: $MockUserPassword"
    Write-MockUserPasswordWarning
    Write-Host ''

    # Start member services
    Write-Info 'Starting member data source services...'
    Set-Location $MembersDir

    if (-not (Test-Path -LiteralPath $MemberServicesScript -PathType Leaf)) {
        Write-Err 'run-member-services.ps1 not found in members directory'
        Stop-Script
    }

    # Export M2M credentials for use by run-member-services.ps1
    $env:M2M_CLIENT_ID = $m2mClientId
    $env:M2M_CLIENT_SECRET = $m2mClientSecret

    # Run member services
    $global:LASTEXITCODE = 0
    & $MemberServicesScript all
    if ($LASTEXITCODE -ne 0) { Stop-Script }

    Write-Success '=========================================='
    Write-Success 'All services started successfully!'
    Write-Success '=========================================='
    Write-Host ''

    # Prompt user to access the passport application
    Write-Host ''
    Write-Info '=========================================='
    Write-Info 'Next Step: Test Passport Application'
    Write-Info '=========================================='
    Write-Host ''
    Write-Info 'Please open the passport application in your browser:'
    Write-Info '  URL: http://localhost:3000'
    Write-Host ''
    Write-Info 'Login with the following credentials:'
    Write-Info '  Username:   suresh'
    Write-Info "  Password:   $MockUserPassword"
    Write-Host ''
    Write-Info 'This will allow you to provide consent for the application.'
    Write-Info '=========================================='
    Write-Host ''
    Write-Warn 'Press Ctrl+C to stop all services'

    # Keep script running until interrupted
    Write-Info 'All services are running. Monitoring...'
    while ($true) {
        Start-Sleep -Seconds 60
    }
}

# Every way out of the script (an error, Ctrl+C) stops all services, as the EXIT
# trap does in init.sh. The script never finishes by itself, so the exit code
# stays 130 (Ctrl+C) unless an error sets it.
$script:ExitCode = 130

# The script exports these for its child commands. Unlike a shell script's, they
# would outlive it in the caller's session and override ndx/.env on the next run,
# so remember what each held (null when it was unset) and restore it on the way out.
$exportedVariables = 'IDP_PORT', 'M2M_CLIENT_ID', 'M2M_CLIENT_SECRET'
$originalEnvironment = @{}
foreach ($name in $exportedVariables) {
    $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
}

Push-Location
try {
    Invoke-Main
}
catch {
    $script:ExitCode = 1
    if ($_.Exception.Message -ne $ExitMarker) {
        Write-Err "Command failed at line $($_.InvocationInfo.ScriptLineNumber) with exit code 1"
        Write-Err "Failed command: $($_.InvocationInfo.Line.Trim())"
        Write-Err $_.Exception.Message
        Write-Err "Error occurred at $(Get-Date -Format 'ddd MMM dd HH:mm:ss yyyy')"
    }
}
finally {
    try {
        Invoke-Cleanup -ExitCode $script:ExitCode
    }
    finally {
        # Location is session-wide in PowerShell, unlike a shell script's `cd`.
        Pop-Location
        foreach ($name in $exportedVariables) {
            if ($null -eq $originalEnvironment[$name]) {
                Remove-Item -LiteralPath "Env:$name" -ErrorAction Ignore
            }
            else {
                Set-Item -LiteralPath "Env:$name" -Value $originalEnvironment[$name]
            }
        }
    }
}
exit $script:ExitCode
