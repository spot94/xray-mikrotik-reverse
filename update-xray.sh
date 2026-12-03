#!/bin/bash
# Rebuild & publish the image with the newest Xray-core release.
#
# Publishing itself is done by CI (.github/workflows/docker-publish.yml): a push to
# main that touches the Dockerfile builds linux/arm64 + linux/amd64 and pushes
# ghcr.io/<owner>/<repo>:<xray version> and :latest. So a release is "bump
# ARG XRAY_VERSION and push" — this script does that, with checks:
#   1. finds the latest stable Xray-core release (or takes --version)
#   2. checks the release has the zip for every architecture we build
#   3. builds the image locally with that version and validates the generated
#      configs (all REVERSE_SERVICES forms, SOCKS, DNS) with `xray run -test`
#   4. bumps the version in Dockerfile / build.sh / README, commits, pushes main
#   5. waits for the CI build & publish and reports the result
#
# Usage: ./update-xray.sh [options]
#   -v, --version vX.Y.Z  use this Xray version instead of the latest stable one
#   -y, --yes             don't ask before pushing to main
#       --dry-run         only check and test locally; change nothing
#       --no-test         skip the local docker build/test (not recommended)
#       --no-wait         don't wait for the CI publish to finish
#   -h, --help
# Env: GITHUB_TOKEN (optional) — raises the GitHub API rate limit while waiting.
set -euo pipefail

# Git Bash on Windows rewrites container paths like /entrypoint.sh in docker args;
# switch that off for docker only (curl etc. still need /dev/null translated).
dk() { MSYS_NO_PATHCONV=1 docker "$@"; }

XRAY_REPO="XTLS/Xray-core"
REQUIRED_ARCHES="64 arm64-v8a"        # built by CI (amd64, arm64)
OPTIONAL_ARCHES="arm32-v7a"           # local arm/v7 builds only
TEST_IMAGE="xray-mikrotik:update-test"
WAIT_TIMEOUT=1800                     # seconds to wait for CI
WAIT_INTERVAL=30

TARGET=""; YES=0; DRY_RUN=0; NO_TEST=0; NO_WAIT=0

info() { echo "==> $*"; }
warn() { echo "WARNING: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
    case "$1" in
        -v|--version) [ $# -ge 2 ] || die "$1 needs a value"; TARGET="$2"; shift ;;
        -y|--yes)     YES=1 ;;
        --dry-run)    DRY_RUN=1 ;;
        --no-test)    NO_TEST=1 ;;
        --no-wait)    NO_WAIT=1 ;;
        -h|--help)    usage ;;
        *)            die "unknown option: $1 (see --help)" ;;
    esac
    shift
done

cd "$(dirname "$0")"
[ -f Dockerfile ] && [ -f entrypoint.sh ] || die "run from the xray-mikrotik repository"

# --- repository state ---------------------------------------------------------
if [ "$DRY_RUN" = 0 ]; then
    dirty=$(git status --porcelain)
    [ -z "$dirty" ] || die "working tree is not clean — commit or stash first:
$dirty"
    branch=$(git rev-parse --abbrev-ref HEAD)
    [ "$branch" = main ] || die "on branch '$branch'; releases go from main (git switch main)"
    git fetch -q origin main
    [ "$(git rev-list --count HEAD..origin/main)" = 0 ] || die "main is behind origin/main — git pull first"
fi

# --- versions -----------------------------------------------------------------
CURRENT=$(awk -F= '/^ARG[[:space:]]+XRAY_VERSION=/{print $2; exit}' Dockerfile | tr -d '[:space:]')
[ -n "$CURRENT" ] || die "ARG XRAY_VERSION not found in Dockerfile"

EXPLICIT=0
if [ -n "$TARGET" ]; then
    EXPLICIT=1
    case "$TARGET" in v*) ;; *) TARGET="v$TARGET" ;; esac
else
    # /releases/latest redirects to the newest non-prerelease tag; no API/jq needed.
    url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$XRAY_REPO/releases/latest") \
        || die "cannot reach GitHub to look up the latest Xray release"
    TARGET="${url##*/}"
fi
printf '%s' "$TARGET" | grep -Eq '^v[0-9]+(\.[0-9]+)+$' || die "unexpected Xray version '$TARGET'"

info "Xray in Dockerfile: $CURRENT, target: $TARGET"
if [ "$TARGET" = "$CURRENT" ]; then
    info "Already on $TARGET — nothing to publish."
    exit 0
fi
newest=$(printf '%s\n%s\n' "${CURRENT#v}" "${TARGET#v}" | sort -V | tail -n 1)
if [ "$newest" = "${CURRENT#v}" ] && [ "$EXPLICIT" = 0 ]; then
    info "Dockerfile ($CURRENT) is newer than the latest stable release ($TARGET) — nothing to do."
    exit 0
fi
[ "$newest" = "${CURRENT#v}" ] && warn "$TARGET is OLDER than $CURRENT (downgrade requested explicitly)"

# --- release assets -----------------------------------------------------------
info "Checking release assets for $TARGET ..."
for arch in $REQUIRED_ARCHES $OPTIONAL_ARCHES; do
    asset="Xray-linux-$arch.zip"
    code=$(curl -s -o /dev/null -I -L -w '%{http_code}' \
        "https://github.com/$XRAY_REPO/releases/download/$TARGET/$asset") || code=000
    if [ "$code" = 200 ]; then
        echo "    $asset: ok"
    else
        case " $REQUIRED_ARCHES " in
            *" $arch "*) die "$asset is missing in $TARGET (HTTP $code) — release not complete yet?" ;;
            *)           warn "$asset is missing in $TARGET (HTTP $code); arm/v7 builds won't work" ;;
        esac
    fi
done

# --- local build & config validation -------------------------------------------
if [ "$NO_TEST" = 1 ]; then
    warn "skipping the local build/test (--no-test)"
else
    command -v docker >/dev/null 2>&1 || die "docker not found (or use --no-test)"
    dk info >/dev/null 2>&1 || die "Docker is not running — start Docker Desktop (or use --no-test)"

    info "Building $TEST_IMAGE with Xray $TARGET ..."
    dk build -q --build-arg "XRAY_VERSION=$TARGET" -t "$TEST_IMAGE" . >/dev/null \
        || die "docker build failed"
    ver=$(dk run --rm --entrypoint /usr/local/bin/xray "$TEST_IMAGE" version | head -n 1)
    echo "    $ver"
    case "$ver" in *" ${TARGET#v} "*) ;; *) die "image reports '$ver', expected ${TARGET#v}" ;; esac

    # Sample links: `xray run -test` checks the schema only, nothing is dialed.
    srv='vless://11111111-1111-1111-1111-111111111111@example.com:443?type=xhttp&security=reality&sni=www.example.com&pbk=Z84J2IelR9ch3k8VtlVhhs5ycBUlXA7wHBWcBLqoiko&sid=1234&fp=chrome&path=%2Fx&mode=auto'
    rsrv='vless://22222222-2222-2222-2222-222222222222@portal.example.com:443?type=tcp&security=reality&sni=www.example.com&pbk=Z84J2IelR9ch3k8VtlVhhs5ycBUlXA7wHBWcBLqoiko&sid=1234&fp=chrome&flow=xtls-rprx-vision'
    # Swap the final `run_xray` (restart supervisor) for a one-shot `xray run -test`.
    test_cmd='sed "s#^run_xray\$#/usr/local/bin/xray run -test -c \"\$CONFIG_FILE\"; exit \$?#" /entrypoint.sh > /tmp/e.sh
              grep -q "run -test" /tmp/e.sh || { echo "TEST HOOK NOT FOUND (run_xray line changed?)"; exit 3; }
              timeout 60 sh /tmp/e.sh 2>&1'
    fail=0
    for svc in 'web:443:192.0.2.10:80,ssh:2222:192.0.2.10:22' 'web:192.0.2.10:80' 'lan:192.0.2.0/24:80;443;8000-9000'; do
        out=$(dk run --rm --cap-add NET_ADMIN \
            -e "SRV=$srv" -e "RSRV=$rsrv" -e "REVERSE_SERVICES=$svc" \
            -e SOCKS_PORT=1080 -e SOCKS_USER=u -e SOCKS_PASSWORD=p \
            -e "DNS_SERVERS=1.1.1.1,https://dns.google/dns-query" \
            --entrypoint sh "$TEST_IMAGE" -c "$test_cmd") || true
        if printf '%s' "$out" | grep -q 'Configuration OK'; then
            echo "    config test ($svc): OK"
        else
            echo "    config test ($svc): FAILED"
            printf '%s\n' "$out" | grep -vE '^\[INFO\]' | tail -n 15 | sed 's/^/      | /'
            fail=1
        fi
    done
    dk rmi -f "$TEST_IMAGE" >/dev/null 2>&1 || true
    [ "$fail" = 0 ] || die "Xray $TARGET rejects the generated config — fix entrypoint.sh first"
fi

if [ "$DRY_RUN" = 1 ]; then
    info "Dry run: $CURRENT -> $TARGET checks passed; nothing changed."
    exit 0
fi

# --- bump, commit, push -------------------------------------------------------
info "Bumping $CURRENT -> $TARGET ..."
cur_re=$(printf '%s' "${CURRENT#v}" | sed 's/\./\\./g')
sed -i "s/^ARG XRAY_VERSION=.*/ARG XRAY_VERSION=$TARGET/" Dockerfile
sed -i "s/^XRAY_VERSION=\"\${XRAY_VERSION:-v[^}]*}\"/XRAY_VERSION=\"\${XRAY_VERSION:-$TARGET}\"/" build.sh
sed -i "s/:$cur_re)/:${TARGET#v})/" README.md          # pin example in "Запуск на Mikrotik"
git diff --quiet Dockerfile && die "failed to update ARG XRAY_VERSION in Dockerfile"
git --no-pager diff --stat

if [ "$NO_TEST" = 1 ]; then
    tested="Local build/config test skipped (--no-test)."
else
    tested="Generated configs validated with xray run -test by update-xray.sh."
fi
git add Dockerfile build.sh README.md
git commit -q -m "Bump Xray-core to $TARGET" \
    -m "Previous: $CURRENT. Release: https://github.com/$XRAY_REPO/releases/tag/$TARGET" \
    -m "$tested"
SHA=$(git rev-parse HEAD)
info "Committed $(git rev-parse --short HEAD)"

if [ "$YES" != 1 ]; then
    printf 'Push to origin/main and publish the image with Xray %s? [y/N] ' "$TARGET"
    read -r ans
    case "$ans" in
        y|Y|yes|Yes) ;;
        *) info "Not pushed. The commit stays local: 'git push origin main' to publish, 'git reset --hard HEAD~1' to drop it."
           exit 0 ;;
    esac
fi
git push -q origin main
info "Pushed to main — CI builds and publishes the image."

# --- wait for CI ----------------------------------------------------------------
remote=$(git remote get-url origin)
case "$remote" in
    https://github.com/*|git@github.com:*) ;;
    *) info "origin is not GitHub ($remote) — no CI to wait for."; exit 0 ;;
esac
slug=$(printf '%s' "$remote" | sed -E 's#^(https://github\.com/|git@github\.com:)##; s#\.git$##')
slug_lc=$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]')
image="ghcr.io/$slug_lc"
actions="https://github.com/$slug/actions"

if [ "$NO_WAIT" = 1 ]; then
    info "Not waiting (--no-wait). Progress: $actions"
    exit 0
fi

auth=()
[ -n "${GITHUB_TOKEN:-}" ] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
# First "<key>": value in a GitHub API response (no jq on Windows hosts).
json_field() { grep -o "\"$1\": *\"\{0,1\}[^\",]*" | head -n 1 | sed -E 's/^"[^"]*": *"?//'; }

info "Waiting for the CI run (up to $((WAIT_TIMEOUT / 60)) min) ..."
start=$(date +%s); last=""; run_url=""
while :; do
    json=$(curl -fsS ${auth[@]+"${auth[@]}"} -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/$slug/actions/runs?head_sha=$SHA" 2>&1) || {
        warn "GitHub API request failed ($(printf '%s' "$json" | head -n 1)); check manually: $actions"
        exit 0
    }
    status=$(printf '%s' "$json" | json_field status || true)
    conclusion=$(printf '%s' "$json" | json_field conclusion || true)
    run_url=$(printf '%s' "$json" | json_field html_url || true)
    if [ -n "$status" ] && [ "$status" != "$last" ]; then
        echo "    run: $status${run_url:+  ($run_url)}"
        last="$status"
    fi
    if [ "$status" = completed ]; then
        if [ "$conclusion" = success ]; then
            info "Published: $image:${TARGET#v} and $image:latest"
            exit 0
        fi
        die "CI finished with '$conclusion': ${run_url:-$actions}"
    fi
    [ $(( $(date +%s) - start )) -lt "$WAIT_TIMEOUT" ] || die "CI still not finished after $((WAIT_TIMEOUT / 60)) min: ${run_url:-$actions}"
    sleep "$WAIT_INTERVAL"
done
