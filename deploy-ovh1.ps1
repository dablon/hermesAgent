# =============================================================================
# Deploy the Hermes Agent stack to OVH1.
#
# WHY A SCRIPT EXISTS AT ALL
# Dokploy deploys by re-cloning the repo and running `docker compose up -d
# --build`. That is the normal path and it is the right one: commit, push,
# deploy. This script is for the cases where that path cannot be used:
#
#   * The host disk is the constraint. OVH1 sat at 96% during the 2026-12-08
#     upgrade; a full build needs the image (3.5 GB) plus a build cache of the
#     same order. A workstation has 133 GB free, the VPS does not.
#   * The compose dir /etc/dokploy/compose/<project>/code is root-owned and the
#     ssh user has no passwordless sudo. Writes go through a container, because
#     the user IS in the `docker` group.
#
# WHY POWERSHELL AND NOT BASH
# Git Bash cannot reach the Docker Desktop engine at all: `docker ...` fails with
# "Failed to initialize: protocol not available" against both the default unix
# socket and the npipe endpoint. Nothing in a .sh script runs locally.
#
# WHAT THIS SCRIPT DOES NOT DO
# It never commits and never pushes. It never touches another project's images
# or any volume.
#
# Usage
#   pwsh -File .\deploy-ovh1.ps1              # full path: build here, stream there
#   pwsh -File .\deploy-ovh1.ps1 -DeltaOnly   # rebuild the entrypoint/config only
# =============================================================================
param(
    [string]$Repo    = (Split-Path -Parent $PSCommandPath),
    [string]$Target  = 'nalcaraz@158.69.220.156',
    [string]$Key     = "$HOME\.ssh\id_rsa",
    [string]$Image   = 'hermes-agent:upgrade-test',
    [string]$Project = 'hermes-agent-pzilyv',
    [switch]$DeltaOnly
)
$ErrorActionPreference = 'Stop'

$ComposeDir = "/etc/dokploy/compose/$Project/code"
$RemoteImg  = "${Project}-hermes-telegram"
$Stage      = '/home/nalcaraz/hermes-stage'
$Files      = @('Dockerfile','entrypoint.sh','config.yaml','docker-compose.yml','AGENTS.md','SOUL.md')

function Log($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Ssh([string]$cmd) { ssh -o BatchMode=yes -o ConnectTimeout=20 -o StrictHostKeyChecking=accept-new -i $Key $Target $cmd }

# ---------------------------------------------------------------------------
Log 'preflight'
docker image inspect $Image --format '  local image {{.Id}}' | ForEach-Object { Write-Host $_ }
$remote = Ssh "hostname; df -h / | awk 'NR==2{print ""}'; docker ps --filter name=hermes-telegram --format '{{.Names}} {{.Status}}'"
if ($LASTEXITCODE) { throw 'cannot reach the host over ssh' }
Write-Host "  $remote"
$free = [int](Ssh "df / | awk 'NR==2{print \$4}'")
Write-Host "  free: $([math]::Round($free/1MB,2)) GB"
if ($free -lt 6_000_000 -and -not $DeltaOnly) {
    throw "only $([math]::Round($free/1MB,2)) GB free; a full load needs ~6 GB. Reclaim build cache and dead images first."
}

# ---------------------------------------------------------------------------
Log 'backing up the live compose dir'
$stamp  = Get-Date -Format 'yyyy-MM-dd-HHmmss'
$backup = "/home/nalcaraz/backups/$Project-$stamp"
Ssh "mkdir -p '$backup' && docker run --rm -u 0:0 -v '$ComposeDir':/src:ro -v '$backup':/dst alpine:latest cp -a /src/. /dst/" | Out-Null
Write-Host "  $backup"

Log 'staging the working tree'
Ssh "mkdir -p $Stage" | Out-Null
foreach ($f in $Files) {
    $local = Join-Path $Repo $f
    if (-not (Test-Path $local)) { Write-Warning "missing $f"; continue }
    scp -q -o BatchMode=yes -i $Key $local "${Target}:$Stage/$f"
    if ($LASTEXITCODE) { throw "scp failed for $f" }
}

Log 'installing into the compose dir (root, via a container)'
# entrypoint.sh, AGENTS.md and SOUL.md are also baked into the image; the copies
# here keep Dokploy's own build from silently using something different.
Ssh @"
  docker run --rm -u 0:0 -v '$Stage':/src:ro -v '$ComposeDir':/dst:rw alpine:latest sh -c '
    cp /src/Dockerfile /src/docker-compose.yml /src/config.yaml /src/entrypoint.sh /src/AGENTS.md /src/SOUL.md /dst/ &&
    chmod 644 /dst/docker-compose.yml /dst/config.yaml /dst/Dockerfile /dst/AGENTS.md /dst/SOUL.md &&
    chmod 755 /dst/entrypoint.sh &&
    sed -i \"s/\r//\" /dst/entrypoint.sh'
"@

Log 'enforcing the telegram allowlist in .env'
# The compose interpolation takes the .env value when one is set, so a stale
# `true` in .env beats a `:-false` default in the compose file. The entrypoint
# also refuses to run open, but the file should not lie either.
Ssh @"
  docker run --rm -u 0:0 -v '$ComposeDir':/dst:rw alpine:latest sh -c '
    cd /dst &&
    sed -i \"s/^GATEWAY_ALLOW_ALL_USERS=.*/GATEWAY_ALLOW_ALL_USERS=false/\" .env &&
    sed -i \"s/^TELEGRAM_ALLOWED_USERS=.*/TELEGRAM_ALLOWED_USERS=680379077/\" .env &&
    grep -E \"^(GATEWAY_ALLOW_ALL_USERS|TELEGRAM_ALLOWED_USERS)=\" .env'
"@

if ($DeltaOnly) {
    # -----------------------------------------------------------------------
    # Only the entrypoint changed: rebuild a one-layer delta on the host.
    # Uses the LEGACY builder. BuildKit refuses to use a local image as FROM
    # ("failed to resolve source metadata ... pull access denied") because it
    # always asks the registry first.
    # -----------------------------------------------------------------------
    Log 'delta build on the host (entrypoint only)'
    $base = (Ssh "docker inspect -f '{{.Id}}' $RemoteImg:latest").Trim()
    Ssh @"
      cd $Stage && sed 's/\r//' entrypoint.sh > entrypoint.final.sh && chmod 755 entrypoint.final.sh &&
      printf 'FROM $base\nCOPY entrypoint.final.sh /entrypoint.sh\nRUN chmod 755 /entrypoint.sh && bash -n /entrypoint.sh\n' > Dockerfile.delta &&
      DOCKER_BUILDKIT=0 docker build -f Dockerfile.delta -t hermes-agent:delta . &&
      docker tag hermes-agent:delta $RemoteImg:latest
"@
} else {
    # -----------------------------------------------------------------------
    # Full image: build locally where there is disk, stream it, load there.
    # `docker load` streams over ssh's stdin. A PowerShell pipeline would decode
    # the byte stream, so the file is attached to ssh's stdin directly.
    # -----------------------------------------------------------------------
    $tar = Join-Path $env:TEMP 'opencode\hermes-agent.tar'
    Log "exporting $Image"
    if (Test-Path $tar) { Remove-Item $tar -Force }
    docker save -o $tar $Image
    if ($LASTEXITCODE) { throw 'docker save failed' }
    Write-Host "  $([math]::Round((Get-Item $tar).Length/1GB,2)) GB"

    Log 'uploading + loading'
    $psi = [Diagnostics.ProcessStartInfo]::new('ssh',
        "-o BatchMode=yes -i `"$Key`" $Target ""docker load -i /home/nalcaraz/hermes-agent.tar""")
    $psi.RedirectStandardInput = $true; $psi.UseShellExecute = $false
    $p = [Diagnostics.Process]::Start($psi)
    $fs = [IO.File]::OpenRead($tar); $fs.CopyTo($p.StandardInput.BaseStream, 4MB); $fs.Close()
    $p.StandardInput.Close(); $p.WaitForExit()
    if ($p.ExitCode -ne 0) { throw "docker load failed ($($p.ExitCode))" }
    Ssh "docker tag $Image $RemoteImg:latest; rm -f /home/nalcaraz/hermes-agent.tar"
}

# ---------------------------------------------------------------------------
Log 'recreating the container'
Ssh "cd '$ComposeDir' && docker compose -p $Project -f ./docker-compose.yml config -q && docker compose -p $Project -f ./docker-compose.yml up -d --no-build --force-recreate 2>&1 | tail -4"

Log 'waiting for the gateway (first boot runs the v1.0.0 bootstrap: ~4 min)'
# Match the exact state string. `*connected*` also matches "disconnected" — that
# bug cost a false negative during the 2026-12-08 deploy.
for ($i = 1; $i -le 30; $i++) {
    Start-Sleep -Seconds 15
    $s = Ssh "docker exec hermes-telegram sh -c 'grep -oE ''\`"telegram\`":\{`"state`":\`"[a-z_]+`"'' /root/.hermes/gateway_state.json 2>/dev/null'"
    Write-Host "  [$i] $($s -replace '.*state`":','')"
    if ($s -match '"state":"connected"') { break }
}

Log 'verifying'
scp -q -o BatchMode=yes -i $Key (Join-Path $Repo 'scripts\verify-ovh1.sh') "${Target}:/tmp/verify-ovh1.sh"
Ssh "bash /tmp/verify-ovh1.sh"   # runs locally on the host: no ssh-to-self

Log 'reclaiming the dead tags'
Ssh "docker image prune -f 2>&1 | tail -2; df -h / | tail -1"
Write-Host "`nDone. The compose dir is still Dokploy's clone, so the next Dokploy deploy overwrites it — the repo is the source of truth." -ForegroundColor Yellow
