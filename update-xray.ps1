<#
.SYNOPSIS
    Rebuild & publish the image with the newest Xray-core release (PowerShell
    version of update-xray.sh).

.DESCRIPTION
    Publishing itself is done by CI (.github/workflows/docker-publish.yml): a push
    to main that touches the Dockerfile builds linux/arm64 + linux/amd64 and pushes
    ghcr.io/<owner>/<repo>:<xray version> and :latest. So a release is "bump
    ARG XRAY_VERSION and push" - this script does that, with checks:
      1. finds the latest stable Xray-core release (or takes -Version)
      2. checks the release has the zip for every architecture we build
      3. builds the image locally with that version and validates the generated
         configs (all REVERSE_SERVICES forms, SOCKS, DNS) with `xray run -test`
      4. bumps the version in Dockerfile / build.sh / README, commits, pushes main
      5. waits for the CI build & publish and reports the result
    Env: GITHUB_TOKEN (optional) raises the GitHub API rate limit.

.PARAMETER Version
    Use this Xray version (e.g. 26.11.9 or v26.11.9) instead of the latest stable.
.PARAMETER Yes
    Don't ask before pushing to main.
.PARAMETER DryRun
    Only check and test locally; change nothing.
.PARAMETER NoTest
    Skip the local docker build/test (not recommended).
.PARAMETER NoWait
    Don't wait for the CI publish to finish.

.EXAMPLE
    .\update-xray.ps1 -DryRun
.EXAMPLE
    .\update-xray.ps1 -Version 26.11.9 -Yes
#>
[CmdletBinding()]
param(
    [string]$Version,
    [switch]$Yes,
    [switch]$DryRun,
    [switch]$NoTest,
    [switch]$NoWait
)

# 7.2+: native commands' stderr no longer trips ErrorActionPreference=Stop
# (Windows PowerShell 5.1 would abort on any git/docker stderr line).
#Requires -Version 7.2
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$XrayRepo       = 'XTLS/Xray-core'
$RequiredArches = @('64', 'arm64-v8a')     # built by CI (amd64, arm64)
$OptionalArches = @('arm32-v7a')           # local arm/v7 builds only
$TestImage      = 'xray-mikrotik:update-test'
$WaitTimeout    = 1800                     # seconds to wait for CI
$WaitInterval   = 30

function Info([string]$m) { Write-Host "==> $m" }
function Warn([string]$m) { Write-Warning $m }
function Fail([string]$m) { Write-Host "ERROR: $m" -ForegroundColor Red; exit 1 }

# Run git, stop on failure, return stdout. (Not named "Git": functions win over
# git.exe case-insensitively, so it would call itself.)
function Invoke-Git {
    $out = & git @args
    if ($LASTEXITCODE -ne 0) { Fail "git $($args -join ' ') failed (exit $LASTEXITCODE)" }
    $out
}

$ApiHeaders = @{ Accept = 'application/vnd.github+json' }
if ($env:GITHUB_TOKEN) { $ApiHeaders.Authorization = "Bearer $($env:GITHUB_TOKEN)" }
function Api([string]$path) {
    Invoke-RestMethod -Headers $ApiHeaders -Uri "https://api.github.com/$path"
}

# Files are kept LF + UTF-8 without BOM (.gitattributes); edit them byte-exactly.
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
function Edit-File([string]$path, [string]$pattern, [string]$replacement) {
    $full = Join-Path (Get-Location) $path
    $text = [IO.File]::ReadAllText($full, $Utf8NoBom)
    [IO.File]::WriteAllText($full, [regex]::Replace($text, $pattern, $replacement), $Utf8NoBom)
}

Push-Location $PSScriptRoot
try {
    if (-not ((Test-Path Dockerfile) -and (Test-Path entrypoint.sh))) { Fail 'run from the xray-mikrotik repository' }

    # --- repository state -----------------------------------------------------
    if (-not $DryRun) {
        $dirty = Invoke-Git status --porcelain
        if ($dirty) { Fail ("working tree is not clean - commit or stash first:`n" + ($dirty -join "`n")) }
        $branch = Invoke-Git rev-parse --abbrev-ref HEAD
        if ($branch -ne 'main') { Fail "on branch '$branch'; releases go from main (git switch main)" }
        Invoke-Git fetch -q origin main | Out-Null
        if ([int](Invoke-Git rev-list --count 'HEAD..origin/main') -ne 0) { Fail 'main is behind origin/main - git pull first' }
    }

    # --- versions -------------------------------------------------------------
    $m = Select-String -Path Dockerfile -Pattern '^ARG\s+XRAY_VERSION=(\S+)' | Select-Object -First 1
    if (-not $m) { Fail 'ARG XRAY_VERSION not found in Dockerfile' }
    $Current = $m.Matches[0].Groups[1].Value

    $explicit = [bool]$Version
    try {
        if ($explicit) {
            $Target = if ($Version.StartsWith('v')) { $Version } else { "v$Version" }
            $release = Api "repos/$XrayRepo/releases/tags/$Target"
        } else {
            $release = Api "repos/$XrayRepo/releases/latest"   # newest non-prerelease
            $Target = $release.tag_name
        }
    } catch {
        Fail "cannot get Xray release $(if ($explicit) { $Target } else { 'latest' }) from GitHub: $($_.Exception.Message)"
    }
    if ($Target -notmatch '^v\d+(\.\d+)+$') { Fail "unexpected Xray version '$Target'" }

    Info "Xray in Dockerfile: $Current, target: $Target"
    if ($Target -eq $Current) { Info "Already on $Target - nothing to publish."; exit 0 }
    $older = [version]$Target.TrimStart('v') -lt [version]$Current.TrimStart('v')
    if ($older -and -not $explicit) {
        Info "Dockerfile ($Current) is newer than the latest stable release ($Target) - nothing to do."
        exit 0
    }
    if ($older) { Warn "$Target is OLDER than $Current (downgrade requested explicitly)" }

    # --- release assets -------------------------------------------------------
    Info "Checking release assets for $Target ..."
    $assets = @($release.assets | ForEach-Object { $_.name })
    foreach ($arch in $RequiredArches + $OptionalArches) {
        $asset = "Xray-linux-$arch.zip"
        if ($assets -contains $asset) { Write-Host "    ${asset}: ok" }
        elseif ($RequiredArches -contains $arch) { Fail "$asset is missing in $Target - release not complete yet?" }
        else { Warn "$asset is missing in $Target; arm/v7 builds won't work" }
    }

    # --- local build & config validation ---------------------------------------
    if ($NoTest) {
        Warn 'skipping the local build/test (-NoTest)'
    } else {
        if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { Fail 'docker not found (or use -NoTest)' }
        docker info *> $null
        if ($LASTEXITCODE -ne 0) { Fail 'Docker is not running - start Docker Desktop (or use -NoTest)' }

        Info "Building $TestImage with Xray $Target ..."
        docker build -q --build-arg "XRAY_VERSION=$Target" -t $TestImage . | Out-Null
        if ($LASTEXITCODE -ne 0) { Fail 'docker build failed' }
        $ver = (docker run --rm --entrypoint /usr/local/bin/xray $TestImage version | Select-Object -First 1)
        Write-Host "    $ver"
        if ($ver -notlike "* $($Target.TrimStart('v')) *") { Fail "image reports '$ver', expected $($Target.TrimStart('v'))" }

        # Sample links: `xray run -test` checks the schema only, nothing is dialed.
        $srv  = 'vless://11111111-1111-1111-1111-111111111111@example.com:443?type=xhttp&security=reality&sni=www.example.com&pbk=Z84J2IelR9ch3k8VtlVhhs5ycBUlXA7wHBWcBLqoiko&sid=1234&fp=chrome&path=%2Fx&mode=auto'
        $rsrv = 'vless://22222222-2222-2222-2222-222222222222@portal.example.com:443?type=tcp&security=reality&sni=www.example.com&pbk=Z84J2IelR9ch3k8VtlVhhs5ycBUlXA7wHBWcBLqoiko&sid=1234&fp=chrome&flow=xtls-rprx-vision'
        # Swap the final `run_xray` (restart supervisor) for a one-shot `xray run -test`.
        # Passed base64-encoded so no quoting survives PowerShell's native-arg passing.
        $testCmd = @'
sed 's#^run_xray$#/usr/local/bin/xray run -test -c "$CONFIG_FILE"; exit $?#' /entrypoint.sh > /tmp/e.sh
grep -q "run -test" /tmp/e.sh || { echo "TEST HOOK NOT FOUND (run_xray line changed?)"; exit 3; }
timeout 60 sh /tmp/e.sh 2>&1
'@ -replace "`r", ''
        $testB64 = [Convert]::ToBase64String($Utf8NoBom.GetBytes($testCmd))
        $failed = $false
        foreach ($svc in @('web:443:192.0.2.10:80,ssh:2222:192.0.2.10:22', 'web:192.0.2.10:80', 'lan:192.0.2.0/24:80;443;8000-9000')) {
            $out = (docker run --rm --cap-add NET_ADMIN `
                -e "SRV=$srv" -e "RSRV=$rsrv" -e "REVERSE_SERVICES=$svc" `
                -e SOCKS_PORT=1080 -e SOCKS_USER=u -e SOCKS_PASSWORD=p `
                -e 'DNS_SERVERS=1.1.1.1,https://dns.google/dns-query' -e "T=$testB64" `
                --entrypoint sh $TestImage -c 'echo $T | base64 -d | sh' 2>&1 | Out-String)
            if ($out -match 'Configuration OK') {
                Write-Host "    config test ($svc): OK"
            } else {
                Write-Host "    config test ($svc): FAILED"
                ($out -split '\r?\n' | Where-Object { $_ -notmatch '^\[INFO\]' -and $_.Trim() } | Select-Object -Last 15) |
                    ForEach-Object { Write-Host "      | $_" }
                $failed = $true
            }
        }
        docker rmi -f $TestImage *> $null
        if ($failed) { Fail "Xray $Target rejects the generated config - fix entrypoint.sh first" }
    }

    if ($DryRun) { Info "Dry run: $Current -> $Target checks passed; nothing changed."; exit 0 }

    # --- bump, commit, push ---------------------------------------------------
    Info "Bumping $Current -> $Target ..."
    Edit-File 'Dockerfile' '(?m)^ARG XRAY_VERSION=.*$' "ARG XRAY_VERSION=$Target"
    Edit-File 'build.sh' 'XRAY_VERSION="\$\{XRAY_VERSION:-v[^}]*\}"' ('XRAY_VERSION="$${XRAY_VERSION:-' + $Target + '}"')
    # pin example in the Mikrotik section of the README
    Edit-File 'README.md' (':' + [regex]::Escape($Current.TrimStart('v')) + '\)') (':' + $Target.TrimStart('v') + ')')
    git diff --quiet Dockerfile      # exit 1 = changed, which is what we want
    if ($LASTEXITCODE -eq 0) { Fail 'failed to update ARG XRAY_VERSION in Dockerfile' }
    git --no-pager diff --stat

    $tested = if ($NoTest) { 'Local build/config test skipped (-NoTest).' } else { 'Generated configs validated with xray run -test by update-xray.ps1.' }
    Invoke-Git add Dockerfile build.sh README.md | Out-Null
    Invoke-Git commit -q -m "Bump Xray-core to $Target" `
        -m "Previous: $Current. Release: https://github.com/$XrayRepo/releases/tag/$Target" `
        -m $tested | Out-Null
    $sha = Invoke-Git rev-parse HEAD
    Info "Committed $(Invoke-Git rev-parse --short HEAD)"

    if (-not $Yes) {
        # ${} needed: "?" is a valid variable-name character in PowerShell
        $ans = Read-Host "Push to origin/main and publish the image with Xray ${Target}? [y/N]"
        if ($ans -notmatch '^(y|yes)$') {
            Info "Not pushed. The commit stays local: 'git push origin main' to publish, 'git reset --hard HEAD~1' to drop it."
            exit 0
        }
    }
    Invoke-Git push -q origin main | Out-Null
    Info 'Pushed to main - CI builds and publishes the image.'

    # --- wait for CI ------------------------------------------------------------
    $remote = Invoke-Git remote get-url origin
    if ($remote -notmatch '^(https://github\.com/|git@github\.com:)(.+?)(\.git)?$') {
        Info "origin is not GitHub ($remote) - no CI to wait for."
        exit 0
    }
    $slug    = $Matches[2]
    $image   = "ghcr.io/$($slug.ToLower())"
    $actions = "https://github.com/$slug/actions"
    if ($NoWait) { Info "Not waiting (-NoWait). Progress: $actions"; exit 0 }

    Info "Waiting for the CI run (up to $($WaitTimeout / 60) min) ..."
    $start = Get-Date; $last = ''
    while ($true) {
        try {
            $run = (Api "repos/$slug/actions/runs?head_sha=$sha").workflow_runs | Select-Object -First 1
        } catch {
            Warn "GitHub API request failed ($($_.Exception.Message)); check manually: $actions"
            exit 0
        }
        if ($run -and $run.status -ne $last) {
            Write-Host "    run: $($run.status)  ($($run.html_url))"
            $last = $run.status
        }
        if ($run -and $run.status -eq 'completed') {
            if ($run.conclusion -eq 'success') {
                Info "Published: ${image}:$($Target.TrimStart('v')) and ${image}:latest"
                exit 0
            }
            Fail "CI finished with '$($run.conclusion)': $($run.html_url)"
        }
        if (((Get-Date) - $start).TotalSeconds -ge $WaitTimeout) {
            Fail "CI still not finished after $($WaitTimeout / 60) min: $(if ($run) { $run.html_url } else { $actions })"
        }
        Start-Sleep -Seconds $WaitInterval
    }
} finally {
    Pop-Location
}
