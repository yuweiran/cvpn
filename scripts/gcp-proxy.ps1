[CmdletBinding()]
param(
    [ValidateSet('init', 'check', 'fetch', 'pull', 'up', 'down', 'status', 'logs')]
    [string]$Action = 'check',

    # Used with -Action fetch via standard OpenSSH scp (e.g. ubuntu@1.2.3.4)
    [string]$SshTarget,
    [string]$IdentityFile,
    [string]$RemoteRepoPath = '~/cvpn',

    # Used with -Action fetch via Google Cloud CLI (gcloud compute scp)
    [string]$Instance,
    [string]$Zone,
    [string]$Project,
    [switch]$TunnelThroughIap,

    # Destination file for -Action fetch (defaults to ignored runtime/downloads folder)
    [string]$OutputPath
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$deployDir = Join-Path $projectRoot 'deploy\gcp-proxy'
$envFile = Join-Path $deployDir '.env'
$envExample = Join-Path $deployDir '.env.example'
$composeFile = Join-Path $deployDir 'compose.yaml'
$downloadsDir = Join-Path $deployDir 'runtime\downloads'

function Read-DotEnv {
    param([string]$Path)
    $values = @{
        COMPOSE_PROJECT_NAME   = 'cvpn-gcp'
        SING_BOX_IMAGE         = 'ghcr.io/sagernet/sing-box:latest'
        SERVER_HOST            = ''
        PROXY_LISTEN_IP        = '0.0.0.0'
        PROXY_PORT             = '443'
        REALITY_SNI            = 'www.microsoft.com'
        REALITY_HANDSHAKE_PORT = '443'
        NODE_NAME              = 'GCP-REALITY'
        LOG_LEVEL              = 'warn'
        HY2_ENABLED            = 'true'
        HY2_PORT               = '443'
        HY2_SNI                = ''
        HY2_UP_MBPS            = '50'
        HY2_DOWN_MBPS          = '200'
        SUB_DOMAIN             = ''
        SUB_EMAIL              = ''
        CADDY_IMAGE            = 'caddy:2-alpine'
        SUB_HTTP_PORT          = '80'
        SUB_HTTPS_PORT         = '8443'
    }
    foreach ($rawLine in Get-Content -LiteralPath $Path) {
        $line = $rawLine.Trim()
        if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith('#')) {
            continue
        }
        if ($line -match '^([A-Z0-9_]+)=(.*)$') {
            $k = $Matches[1]
            $v = $Matches[2].Trim()
            if (($v.StartsWith("'") -and $v.EndsWith("'") -and $v.Length -ge 2) -or
                ($v.StartsWith('"') -and $v.EndsWith('"') -and $v.Length -ge 2)) {
                $v = $v.Substring(1, $v.Length - 2)
            }
            if ($values.ContainsKey($k)) {
                $values[$k] = $v
            }
        }
    }
    return $values
}

function Assert-Port {
    param([string]$Name, [string]$Value)
    $parsed = 0
    if (-not [int]::TryParse($Value, [ref]$parsed) -or $parsed -lt 1 -or $parsed -gt 65535) {
        throw "$Name must be a valid TCP port (1-65535), got: $Value"
    }
}

function Test-EnvConfig {
    param([hashtable]$Config)

    if (-not [string]::IsNullOrWhiteSpace($Config['SERVER_HOST'])) {
        if ($Config['SERVER_HOST'] -notmatch '^[A-Za-z0-9._:-]+$') {
            throw "SERVER_HOST contains invalid characters: $($Config['SERVER_HOST'])"
        }
    }
    if ($Config['PROXY_LISTEN_IP'] -notmatch '^[0-9a-fA-F.:]+$') {
        throw "PROXY_LISTEN_IP is invalid: $($Config['PROXY_LISTEN_IP'])"
    }
    Assert-Port -Name 'PROXY_PORT' -Value $Config['PROXY_PORT']
    Assert-Port -Name 'REALITY_HANDSHAKE_PORT' -Value $Config['REALITY_HANDSHAKE_PORT']

    if ($Config['REALITY_SNI'] -notmatch '^[A-Za-z0-9.-]+$' -or -not $Config['REALITY_SNI'].Contains('.')) {
        throw "REALITY_SNI must be a valid domain name, got: $($Config['REALITY_SNI'])"
    }
    if ([string]::IsNullOrWhiteSpace($Config['NODE_NAME']) -or $Config['NODE_NAME'] -match '["''\\]') {
        throw 'NODE_NAME must be non-empty and must not contain quotes or backslashes.'
    }
    if (@('trace', 'debug', 'info', 'warn', 'error', 'fatal', 'panic') -notcontains $Config['LOG_LEVEL']) {
        throw "LOG_LEVEL is invalid: $($Config['LOG_LEVEL'])"
    }
    if (@('true', 'false') -notcontains $Config['HY2_ENABLED']) {
        throw "HY2_ENABLED must be true or false, got: $($Config['HY2_ENABLED'])"
    }
    if ($Config['HY2_ENABLED'] -eq 'true') {
        Assert-Port -Name 'HY2_PORT' -Value $Config['HY2_PORT']
        $hy2Sni = if ([string]::IsNullOrWhiteSpace($Config['HY2_SNI'])) { $Config['REALITY_SNI'] } else { $Config['HY2_SNI'] }
        if ($hy2Sni -notmatch '^[A-Za-z0-9.-]+$' -or -not $hy2Sni.Contains('.')) {
            throw "HY2_SNI must be a valid domain name, got: $hy2Sni"
        }
        $upVal = 0; $downVal = 0
        if (-not [int]::TryParse($Config['HY2_UP_MBPS'], [ref]$upVal) -or $upVal -lt 1 -or $upVal -gt 10000) {
            throw "HY2_UP_MBPS must be 1-10000, got: $($Config['HY2_UP_MBPS'])"
        }
        if (-not [int]::TryParse($Config['HY2_DOWN_MBPS'], [ref]$downVal) -or $downVal -lt 1 -or $downVal -gt 10000) {
            throw "HY2_DOWN_MBPS must be 1-10000, got: $($Config['HY2_DOWN_MBPS'])"
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($Config['SUB_DOMAIN'])) {
        if ($Config['SUB_DOMAIN'] -notmatch '^[A-Za-z0-9.-]+$' -or -not $Config['SUB_DOMAIN'].Contains('.')) {
            throw "SUB_DOMAIN must be a valid domain name without scheme/path, got: $($Config['SUB_DOMAIN'])"
        }
        Assert-Port -Name 'SUB_HTTP_PORT' -Value $Config['SUB_HTTP_PORT']
        Assert-Port -Name 'SUB_HTTPS_PORT' -Value $Config['SUB_HTTPS_PORT']
        if ($Config['SUB_HTTPS_PORT'] -eq $Config['PROXY_PORT']) {
            throw "SUB_HTTPS_PORT ($($Config['SUB_HTTPS_PORT'])) cannot equal PROXY_PORT ($($Config['PROXY_PORT']))."
        }
        if ($Config['SUB_HTTP_PORT'] -eq $Config['PROXY_PORT'] -or $Config['SUB_HTTP_PORT'] -eq $Config['SUB_HTTPS_PORT']) {
            throw "SUB_HTTP_PORT ($($Config['SUB_HTTP_PORT'])) conflicts with PROXY_PORT or SUB_HTTPS_PORT."
        }
        if (-not [string]::IsNullOrWhiteSpace($Config['SUB_EMAIL']) -and
            $Config['SUB_EMAIL'] -notmatch '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$') {
            throw "SUB_EMAIL is invalid: $($Config['SUB_EMAIL'])"
        }
    }
}

if ($Action -eq 'init') {
    if (Test-Path -LiteralPath $envFile) {
        Write-Output 'deploy/gcp-proxy/.env already exists; left unchanged.'
    } else {
        Copy-Item -LiteralPath $envExample -Destination $envFile
        Write-Output 'Created deploy/gcp-proxy/.env. Edit SERVER_HOST before deploying to GCP.'
    }
    return
}

if ($Action -eq 'fetch') {
    if ([string]::IsNullOrWhiteSpace($OutputPath)) {
        if (-not (Test-Path -LiteralPath $downloadsDir)) {
            New-Item -ItemType Directory -Path $downloadsDir -Force | Out-Null
        }
        $OutputPath = Join-Path $downloadsDir 'clash-verge.yaml'
    } else {
        $parentDir = Split-Path -Parent $OutputPath
        if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path -LiteralPath $parentDir)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        }
    }

    $remoteFile = "$($RemoteRepoPath.TrimEnd('/'))/deploy/gcp-proxy/runtime/sub/clash-verge.yaml"

    if (-not [string]::IsNullOrWhiteSpace($Instance)) {
        if ([string]::IsNullOrWhiteSpace($Zone)) {
            throw 'When using -Instance, you must also specify -Zone (e.g. -Zone us-west1-b).'
        }
        if (-not (Get-Command gcloud -ErrorAction SilentlyContinue)) {
            throw 'gcloud CLI is not installed. Install Google Cloud CLI or use -SshTarget <user@ip> with scp.'
        }
        $gcloudArgs = @('compute', 'scp', "${Instance}:${remoteFile}", $OutputPath, '--zone', $Zone)
        if (-not [string]::IsNullOrWhiteSpace($Project)) {
            $gcloudArgs += @('--project', $Project)
        }
        if ($TunnelThroughIap) {
            $gcloudArgs += '--tunnel-through-iap'
        }
        & gcloud @gcloudArgs
        if ($LASTEXITCODE -ne 0) {
            throw "gcloud compute scp failed with exit code $LASTEXITCODE."
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($SshTarget)) {
        if (-not (Get-Command scp -ErrorAction SilentlyContinue)) {
            throw 'OpenSSH scp command was not found on PATH.'
        }
        $scpArgs = @()
        if (-not [string]::IsNullOrWhiteSpace($IdentityFile)) {
            $scpArgs += @('-i', $IdentityFile)
        }
        $scpArgs += @("${SshTarget}:${remoteFile}", $OutputPath)
        & scp @scpArgs
        if ($LASTEXITCODE -ne 0) {
            throw "scp failed with exit code $LASTEXITCODE."
        }
    } else {
        throw 'Specify either -SshTarget <user@ip> or (-Instance <vm-name> -Zone <zone>).'
    }

    Write-Output "Downloaded Clash Verge profile to: $OutputPath"
    Write-Output 'Drag this file into Clash Verge Rev -> Profiles (or use Import Local File).'
    return
}

if (-not (Test-Path -LiteralPath $envFile)) {
    throw 'Missing deploy/gcp-proxy/.env. Run: .\scripts\gcp-proxy.ps1 init'
}

$cfg = Read-DotEnv -Path $envFile
Test-EnvConfig -Config $cfg

if ($Action -eq 'check') {
    if ([string]::IsNullOrWhiteSpace($cfg['SERVER_HOST'])) {
        Write-Output 'Note: SERVER_HOST is still empty in deploy/gcp-proxy/.env (fill it in before deploying on GCP).'
    }
    if (Get-Command docker -ErrorAction SilentlyContinue) {
        $composeArgs = @('compose', '--env-file', $envFile, '-f', $composeFile)
        if (-not [string]::IsNullOrWhiteSpace($cfg['SUB_DOMAIN'])) {
            $composeArgs += @('--profile', 'sub-https')
        }
        $composeArgs += @('config', '--quiet')
        & docker @composeArgs
        if ($LASTEXITCODE -ne 0) {
            throw "Docker Compose validation failed with exit code $LASTEXITCODE."
        }
        Write-Output 'OK: .env and Docker Compose configuration passed validation.'
    } else {
        Write-Output 'OK: .env validation passed (Docker is not installed locally; Compose validation will run on your GCP Linux VM).'
    }
    return
}

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    throw 'Docker with Compose v2 is not installed locally. Production deployment runs on your GCP Linux VM via: bash scripts/gcp-proxy.sh'
}

$composeArgs = @('compose', '--env-file', $envFile, '-f', $composeFile)
if ($Action -eq 'down' -or $Action -eq 'status' -or -not [string]::IsNullOrWhiteSpace($cfg['SUB_DOMAIN'])) {
    $composeArgs += @('--profile', 'sub-https')
}

switch ($Action) {
    'pull'   { $composeArgs += @('pull') }
    'up'     { $composeArgs += @('up', '-d', '--remove-orphans') }
    'down'   { $composeArgs += @('down') }
    'status' { $composeArgs += @('ps') }
    'logs'   { $composeArgs += @('logs', '--tail=100', '-f') }
}

& docker @composeArgs
if ($LASTEXITCODE -ne 0) {
    throw "Docker Compose failed with exit code $LASTEXITCODE."
}
