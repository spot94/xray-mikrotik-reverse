#!/bin/sh
set -e

CONFIG_FILE="/etc/xray/config.json"

# SO_MARK put on every socket xray dials + the policy-routing table that sends
# marked traffic past tun0 (see setup_mark_bypass).
XRAY_MARK=255
BYPASS_TABLE=101

# =============================================================================
# Helper functions
# =============================================================================

url_decode() {
    local input="$1"
    local output=""
    local i=0
    local len=${#input}

    while [ $i -lt $len ]; do
        local char="${input:$i:1}"
        if [ "$char" = "%" ]; then
            local hex="${input:$((i+1)):2}"
            # Only decode a well-formed %HH; otherwise keep '%' literally.
            # The hex guard also removes any printf format-string risk.
            case "$hex" in
                [0-9A-Fa-f][0-9A-Fa-f])
                    output="${output}$(printf "\\x$hex")"
                    i=$((i+3))
                    ;;
                *)
                    output="${output}%"
                    i=$((i+1))
                    ;;
            esac
        elif [ "$char" = "+" ]; then
            output="${output} "
            i=$((i+1))
        else
            output="${output}${char}"
            i=$((i+1))
        fi
    done
    printf '%s' "$output"
}

log_info() {
    echo "[INFO] $1" >&2
}

log_error() {
    echo "[ERROR] $1" >&2
}

die() {
    log_error "$1"
    exit 1
}

# Parse vless:// URL and output JSON outbound settings
# Args: $1=url $2=tag $3=reverse_tag (optional)
parse_vless_url() {
    local url="$1"
    local tag="$2"
    local reverse_tag="${3:-}"

    local raw="${url#vless://}"
    local uuid="${raw%%@*}"
    local rest="${raw#*@}"

    # Split off query (?) and fragment (#) BEFORE parsing host:port. Otherwise a
    # portless URL (no ":port") leaks the whole query string into the address.
    local query=""
    if [ "$rest" != "${rest#*\?}" ]; then
        local q="${rest#*\?}"
        query="${q%%\#*}"
    fi

    local remark=""
    if [ "$rest" != "${rest#*\#}" ]; then
        remark="${rest##*\#}"
    fi

    # Authority = host[:port], with query/fragment already stripped.
    local authority="${rest%%\?*}"
    authority="${authority%%\#*}"

    local host="${authority%%:*}"
    local port="443"
    if [ "$authority" != "${authority#*:}" ]; then
        port="${authority#*:}"
    fi
    # Fallback to 443 if port is missing/non-numeric (prevents jq --argjson failure)
    case "$port" in
        ''|*[!0-9]*) port=443 ;;
    esac

    # Parse query params
    local type_="tcp"
    local security="none"
    local sni=""
    local pbk=""
    local sid=""
    local fp="chrome"
    local path=""
    local host_header=""
    local flow=""
    local mode=""
    local spider_x=""
    local extra=""
    local finalmask=""

    local old_ifs="$IFS"
    IFS='&'
    for param in $query; do
        local key="${param%%=*}"
        local val="${param#*=}"
        val=$(url_decode "$val")
        case "$key" in
            type) type_="$val" ;;
            security) security="$val" ;;
            sni|serverName) sni="$val" ;;
            pbk|publicKey) pbk="$val" ;;
            sid|shortId) sid="$val" ;;
            fp|fingerprint) fp="$val" ;;
            path) path="$val" ;;
            host) host_header="$val" ;;
            flow) flow="$val" ;;
            mode) mode="$val" ;;
            spx|spiderX) spider_x="$val" ;;
            extra) extra="$val" ;;
            fm|finalmask) finalmask="$val" ;;
        esac
    done
    IFS="$old_ifs"

    # Build streamSettings with jq to avoid JSON escaping issues
    local stream_json
    stream_json=$(jq -n '{network: "tcp"}')

    # Transport settings
    case "$type_" in
        xhttp|splithttp)
            local xhttp_mode="${mode:-auto}"
            local xhttp_path="${path:-/}"
            local xhttp_json

            # Parse extra if present (query value already URL-decoded above)
            local extra_obj="null"
            if [ -n "$extra" ]; then
                if echo "$extra" | jq -e . >/dev/null 2>&1; then
                    extra_obj="$extra"
                fi
            fi

            if [ "$extra_obj" != "null" ]; then
                xhttp_json=$(jq -n \
                    --arg path "$xhttp_path" \
                    --arg host "$host_header" \
                    --arg mode "$xhttp_mode" \
                    --argjson extra "$extra_obj" \
                    '{
                        path: $path,
                        host: "",
                        mode: $mode,
                        scMaxConcurrentPosts: 10,
                        scMaxEachPostBytes: 1000000,
                        scMinPostsIntervalMs: 30,
                        extra: $extra
                    } | if $host != "" then .host = $host else . end')
            else
                xhttp_json=$(jq -n \
                    --arg path "$xhttp_path" \
                    --arg host "$host_header" \
                    --arg mode "$xhttp_mode" \
                    '{
                        path: $path,
                        host: "",
                        mode: $mode,
                        scMaxConcurrentPosts: 10,
                        scMaxEachPostBytes: 1000000,
                        scMinPostsIntervalMs: 30,
                        extra: {
                            scMaxEachPostBytes: "1000000",
                            scMinPostsIntervalMs: "30",
                            xPaddingBytes: "100-1000"
                        }
                    } | if $host != "" then .host = $host else . end')
            fi
            stream_json=$(echo "$stream_json" | jq --argjson x "$xhttp_json" '. + {network: "xhttp", xhttpSettings: $x}')
            ;;
        ws|websocket)
            local ws_json
            if [ -n "$host_header" ]; then
                ws_json=$(jq -n --arg path "$path" --arg host "$host_header" \
                    '{path: $path, headers: {Host: $host}}')
            else
                ws_json=$(jq -n --arg path "$path" '{path: $path}')
            fi
            stream_json=$(echo "$stream_json" | jq --argjson w "$ws_json" '. + {network: "ws", wsSettings: $w}')
            ;;
        grpc)
            local service_name="${path##*/}"
            local grpc_json
            grpc_json=$(jq -n --arg sn "$service_name" '{serviceName: $sn}')
            stream_json=$(echo "$stream_json" | jq --argjson g "$grpc_json" '. + {network: "grpc", grpcSettings: $g}')
            ;;
    esac

    # Security settings
    case "$security" in
        reality)
            local reality_json
            reality_json=$(jq -n \
                --arg serverName "$sni" \
                --arg publicKey "$pbk" \
                --arg fingerprint "$fp" \
                --arg shortId "$sid" \
                --arg spiderX "$spider_x" \
                '{
                    serverName: $serverName,
                    publicKey: $publicKey,
                    fingerprint: $fingerprint,
                    shortId: $shortId,
                    spiderX: $spiderX,
                    allowInsecure: false,
                    show: false
                }')
            stream_json=$(echo "$stream_json" | jq --argjson r "$reality_json" '. + {security: "reality", realitySettings: $r}')
            ;;
        tls)
            local tls_json
            tls_json=$(jq -n --arg serverName "$sni" --arg fingerprint "$fp" \
                '{serverName: $serverName, fingerprint: $fingerprint}')
            stream_json=$(echo "$stream_json" | jq --argjson t "$tls_json" '. + {security: "tls", tlsSettings: $t}')
            ;;
        *)
            stream_json=$(echo "$stream_json" | jq '. + {security: "none"}')
            ;;
    esac

    # Add finalmask if present (URL-encoded JSON)
    case "$security" in
        reality|tls)
            if [ -n "$finalmask" ]; then
                if echo "$finalmask" | jq -e . >/dev/null 2>&1; then
                    stream_json=$(echo "$stream_json" | jq --argjson f "$finalmask" '. + {finalmask: $f}')
                fi
            fi
            ;;
    esac

    # =========================================================================
    # Reverse bridge outbound and normal forward-proxy outbound differ in shape.
    #
    #  * VLESS Reverse Proxy (reverse_tag set): the bridge outbound MUST use the
    #    FLAT settings format (address/port/id directly in settings + reverse),
    #    NOT vnext/users — with vnext xray treats it as a plain forward proxy and
    #    never activates the reverse tunnel. Reverse also runs Mux internally, so
    #    NO "mux" block may be added here: a second mux corrupts the tunnel frames
    #    and the bridge fails with "common/mux: ... invalid domain name".
    #    Ref: https://xtls.github.io/en/document/level-2/vless_reverse.html
    #
    #  * Normal proxy outbound: classic vnext/users + Mux.
    # =========================================================================
    local settings_json user_json
    if [ -n "$reverse_tag" ]; then
        if [ -n "$flow" ]; then
            settings_json=$(jq -n --arg address "$host" --argjson port "$port" --arg id "$uuid" --arg flow "$flow" --arg tag "$reverse_tag" \
                '{address: $address, port: $port, id: $id, encryption: "none", flow: $flow, reverse: {tag: $tag}}')
        else
            settings_json=$(jq -n --arg address "$host" --argjson port "$port" --arg id "$uuid" --arg tag "$reverse_tag" \
                '{address: $address, port: $port, id: $id, encryption: "none", reverse: {tag: $tag}}')
        fi
        jq -n --arg tag "$tag" --argjson settings "$settings_json" --argjson stream "$stream_json" \
            '{
                tag: $tag,
                protocol: "vless",
                settings: $settings,
                streamSettings: $stream
            }'
    else
        if [ -n "$flow" ]; then
            user_json=$(jq -n --arg id "$uuid" --arg flow "$flow" '{id: $id, encryption: "none", security: "auto", flow: $flow, level: 8}')
        else
            user_json=$(jq -n --arg id "$uuid" '{id: $id, encryption: "none", security: "auto", level: 8}')
        fi
        settings_json=$(jq -n --arg address "$host" --argjson port "$port" --argjson user "$user_json" \
            '{vnext: [{address: $address, port: $port, users: [$user]}]}')
        jq -n --arg tag "$tag" --argjson settings "$settings_json" --argjson stream "$stream_json" \
            '{
                tag: $tag,
                protocol: "vless",
                settings: $settings,
                streamSettings: $stream,
                mux: { enabled: false, concurrency: -1, xudpConcurrency: 8, xudpProxyUDP443: "" }
            }'
    fi
}

# Retry pacing for everything that waits on the network: 2,4,8,16,30,30... seconds.
RETRY_MAX_DELAY=30
next_delay() {
    local d=$(( $1 * 2 ))
    [ "$d" -gt "$RETRY_MAX_DELAY" ] && d=$RETRY_MAX_DELAY
    echo "$d"
}

# Sleep that a container stop can interrupt: a trapped TERM/INT is handled as soon
# as it arrives, instead of after a plain foreground sleep would have finished.
nap() {
    sleep "$1" &
    wait $! 2>/dev/null || true
}

# Pick the server URL at index $2 from a downloaded subscription file $1.
# Sets SUB_LINE on success, SUB_ERR on failure.
pick_sub_server() {
    local sub_data decoded line
    sub_data=$(cat "$1" 2>/dev/null)
    [ -n "$sub_data" ] || { SUB_ERR="subscription is empty"; return 1; }

    # Try base64 decode; if that doesn't look like a proxy URL, use the raw response
    decoded=$(printf '%s' "$sub_data" | base64 -d 2>/dev/null | tr -d '\r')
    case "$decoded" in
        vless://*|vmess://*|trojan://*|ss://*|socks://*) ;;
        *) decoded="$sub_data" ;;
    esac

    # Get line by index, clean whitespace and newlines
    line=$(printf '%s' "$decoded" | sed -n "$(($2 + 1))p" | tr -d ' \n\r\t')
    [ -n "$line" ] || { SUB_ERR="no server at index $2"; return 1; }
    SUB_LINE="$line"
}

# Download a subscription and pick the server URL at index $2 into SUB_LINE.
# Retries forever with backoff instead of exiting: at router boot the container
# often starts before the network/DNS is up, and RouterOS doesn't restart a
# container that exited. Not run in $(...) so a container stop interrupts it.
# Args: $1=sub_url $2=index
fetch_sub_server() {
    local sub_url="$1" idx="${2:-0}" attempt=0 delay=2 http_code reason
    local tmp_file="/tmp/subscription.txt" code_file="/tmp/subscription.code" err_file="/tmp/subscription.err"
    SUB_LINE=""
    while :; do
        attempt=$((attempt + 1))
        log_info "Downloading subscription from ${sub_url%%\?*} (attempt $attempt) ..."
        rm -f "$tmp_file" "$code_file" "$err_file"
        curl -sSL --connect-timeout 10 --max-time 60 -w "%{http_code}" -o "$tmp_file" \
            "$sub_url" >"$code_file" 2>"$err_file" &
        wait $! 2>/dev/null || true
        http_code=$(cat "$code_file" 2>/dev/null) || true

        if [ "$http_code" = "200" ]; then
            if pick_sub_server "$tmp_file" "$idx"; then
                rm -f "$tmp_file" "$code_file" "$err_file"
                return 0
            fi
            reason="$SUB_ERR"
        else
            reason="HTTP ${http_code:-000}"
            [ -s "$err_file" ] && reason="$reason ($(head -n 1 "$err_file"))"
            [ -s "$tmp_file" ] && reason="$reason, response: $(head -c 200 "$tmp_file" | tr '\n' ' ')"
        fi
        log_error "Subscription not loaded: $reason; retry in ${delay}s"
        nap "$delay"
        delay=$(next_delay "$delay")
    done
}

# Parse one REVERSE_SERVICES entry into rsvc_* globals. Supported forms:
#   name:destPort:ip:port  -> mode "port"   : port-routed redirect (multi-service)
#   name:ip:port           -> mode "single" : catch-all redirect (single service)
#   name:cidr[:ports]      -> mode "cidr"   : catch-all, NO redirect — freedom just
#                             forwards to whatever dest the portal set, finalRules
#                             restrict it to the allowed CIDR (+ optional ports).
# A "/" in the first field after the name selects CIDR mode.
parse_reverse_svc() {
    local svc="$1"
    rsvc_mode=""; rsvc_name=""; rsvc_ip=""; rsvc_port=""; rsvc_destport=""; rsvc_cidr=""; rsvc_ports=""
    rsvc_name="${svc%%:*}"
    [ -z "$rsvc_name" ] && die "REVERSE_SERVICES entry '$svc': empty name"
    local r="${svc#*:}"
    [ "$r" = "$svc" ] && die "REVERSE_SERVICES entry '$svc': expected name:ip:port, name:destPort:ip:port, or name:cidr[:ports]"
    local f1="${r%%:*}"
    case "$f1" in
        */*)  # CIDR mode: name:cidr[:ports]. Ports list uses ';' (the ',' is the
              # entry separator), e.g. name:10.0.0.0/24:80;443;8000-9000
            rsvc_mode="cidr"
            rsvc_cidr="$f1"
            case "$r" in
                *:*) rsvc_ports=$(printf '%s' "${r#*:}" | tr ';' ',') ;;
                *)   rsvc_ports="" ;;
            esac
            case "$rsvc_ports" in *:*) die "REVERSE_SERVICES entry '$svc': too many fields (expected name:cidr[:ports])" ;; esac
            ;;
        *)    # redirect mode
            case "$r" in
                *:*:*)  # name:destPort:ip:port
                    rsvc_mode="port"
                    rsvc_destport="$f1"
                    local rr="${r#*:}"
                    rsvc_ip="${rr%%:*}"
                    rsvc_port="${rr#*:}"
                    case "$rsvc_port"     in *:*)         die "REVERSE_SERVICES entry '$svc': too many fields (expected name:destPort:ip:port)" ;; esac
                    case "$rsvc_destport" in ''|*[!0-9]*) die "REVERSE_SERVICES entry '$svc': destPort must be numeric" ;; esac
                    ;;
                *:*)    # name:ip:port
                    rsvc_mode="single"
                    rsvc_ip="$f1"
                    rsvc_port="${r#*:}"
                    ;;
                *)  die "REVERSE_SERVICES entry '$svc': expected name:ip:port, name:destPort:ip:port, or name:cidr[:ports]" ;;
            esac
            [ -z "$rsvc_ip" ] && die "REVERSE_SERVICES entry '$svc': empty ip"
            case "$rsvc_port" in ''|*[!0-9]*) die "REVERSE_SERVICES entry '$svc': port must be numeric" ;; esac
            ;;
    esac
}

# Extract the host (domain or IPv4) from a vless:// URL.
url_host() {
    local rest="${1#vless://}"; rest="${rest#*@}"
    local hp="${rest%%\?*}"; hp="${hp%%\#*}"
    printf '%s' "${hp%%:*}"
}

# True if the process has CAP_NET_ADMIN (bit 12 of CapEff). SO_MARK requires it.
has_net_admin() {
    local capeff
    capeff=$(awk '/^CapEff:/{print $2}' /proc/self/status 2>/dev/null)
    [ -n "$capeff" ] && [ $(( 0x$capeff >> 12 & 1 )) -eq 1 ]
}

# Policy routing for xray's own sockets: everything carrying XRAY_MARK is routed
# by BYPASS_TABLE (physical default gw + on-link subnets), so it can never enter
# tun0 — whatever IP the server resolves to now or later (DNS change, CDN,
# round-robin). The static /32 excludes in setup_tun_routing remain as a fallback
# for when this is unavailable. Idempotent across container restarts.
# Args: $1=default gw $2=default interface
setup_mark_bypass() {
    [ "$XRAY_MARK_ENABLED" = 1 ] || return 1
    while ip rule del fwmark "$XRAY_MARK" table "$BYPASS_TABLE" priority 100 2>/dev/null; do :; done
    ip route flush table "$BYPASS_TABLE" 2>/dev/null || true
    ip route replace default via "$1" dev "$2" table "$BYPASS_TABLE" 2>/dev/null || return 1
    # On-link subnets (veth etc.), so marked traffic to a neighbour isn't hairpinned via gw.
    ip route show scope link 2>/dev/null | while read -r dst _ dev _; do
        [ "$dst" = default ] || [ "$dev" = tun0 ] && continue
        ip route replace "$dst" dev "$dev" table "$BYPASS_TABLE" 2>/dev/null || true
    done
    ip rule add fwmark "$XRAY_MARK" table "$BYPASS_TABLE" priority 100 2>/dev/null || return 1
}

# Wire OS routing so traffic actually enters the TUN inbound, WITHOUT looping the
# encrypted uplink back into it. Called after xray is started. All-or-nothing: on
# any problem it changes nothing, so SOCKS/reverse keep working and TUN just stays
# inert (a broken tun route must never take down the working paths).
#   1. keep xray's own uplink out of tun0, otherwise it re-enters tun0 -> loop ->
#      everything dies: its sockets are fwmarked and policy-routed past tun0
#      (setup_mark_bypass), plus the server/portal/DNS IPs are excluded statically;
#   2. pull the rest into tun0 via 0.0.0.0/1 + 128.0.0.0/1 (more specific than the
#      default route, so they win without having to remove it).
# Returns 1 on a transient failure (no default route / DNS / tun0 yet — worth a
# retry; every step is idempotent and the capture routes come last) and 2 on a
# permanent one (no 'ip', ip_forward can't be enabled).
setup_tun_routing() {
    command -v ip >/dev/null 2>&1 || { log_error "TUN routing: no 'ip' tool"; return 2; }

    # transparent proxy forwards packets from the LAN interface into tun0; without
    # ip_forward=1 the captured packets would be silently dropped. Bail before adding
    # any route so we degrade to SOCKS-only instead of blackholing the LAN.
    { echo 1 > /proc/sys/net/ipv4/ip_forward; } 2>/dev/null || true
    [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" = "1" ] \
        || { log_error "TUN routing: ip_forward is not 1 (cannot forward LAN into tun0)"; return 2; }

    local def_gw def_if
    def_gw=$(ip route show default 2>/dev/null | awk '/^default/{print $3; exit}')
    def_if=$(ip route show default 2>/dev/null | awk '/^default/{print $5; exit}')
    [ -n "$def_gw" ] && [ -n "$def_if" ] || { log_error "TUN routing: no default route"; return 1; }

    local ips="" h ip dns_ips
    for h in $VPN_HOST $REVERSE_HOST; do
        case "$h" in
            *[!0-9.]*) ip=$(getent ahostsv4 "$h" 2>/dev/null | awk '{print $1}' | sort -u) ;;
            *)         ip="$h" ;;
        esac
        [ -n "$ip" ] || { log_error "TUN routing: cannot resolve '$h'"; return 1; }
        ips="$ips $ip"
    done
    # DNS servers xray talks to directly must bypass the tunnel too, otherwise the
    # bootstrap resolution can deadlock (it would need the not-yet-up tunnel).
    # The system resolver (/etc/resolv.conf) is ALWAYS involved: xray resolves the
    # server domain for its own dials through it (unmarked Go resolver sockets),
    # and with DNS_SERVERS unset it's also xray's DNS ("localhost"). Loopback
    # resolvers (e.g. Docker's 127.0.0.11) never touch routing and are skipped.
    dns_ips=$( {
        awk '$1 == "nameserver" {print $2}' /etc/resolv.conf 2>/dev/null
        printf '%s' "$DNS_SERVERS" | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}'
    } | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | grep -v '^127\.' | sort -u)
    ips=$(printf '%s\n' $ips $dns_ips | sort -u | tr '\n' ' ')
    ips="${ips% }"

    local i=0
    while [ "$i" -lt 40 ]; do ip link show tun0 >/dev/null 2>&1 && break; sleep 0.25; i=$((i + 1)); done
    ip link show tun0 >/dev/null 2>&1 || { log_error "TUN routing: tun0 never came up"; return 1; }

    for ip in $ips; do
        ip route replace "$ip/32" via "$def_gw" dev "$def_if" 2>/dev/null \
            || { log_error "TUN routing: exclude $ip failed"; return 1; }
    done
    # Not fatal: without it we still have the static excludes above (as before),
    # only a later change of the server IP would no longer be covered.
    local mark_state="on"
    setup_mark_bypass "$def_gw" "$def_if" || {
        mark_state="off"
        log_error "TUN routing: fwmark bypass unavailable; relying on static excludes (a server IP change would loop)"
    }
    # Keep LAN / private-range traffic OFF the tunnel. The 0/1+128/1 capture below is
    # greedy: without these, replies to LAN clients (SOCKS/TUN return path) and reverse
    # deliveries to local services get swallowed into tun0 and lost. Only public
    # destinations should be proxied; private ranges route back via the physical gw.
    for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
        ip route replace "$net" via "$def_gw" dev "$def_if" 2>/dev/null \
            || { log_error "TUN routing: bypass $net failed"; return 1; }
    done
    # Extra user-defined bypass routes (split tunneling): destinations listed in
    # EXCLUDE_ROUTES leave via the physical gw instead of the tunnel. Accepts IPs
    # and CIDRs, comma-separated (e.g. "1.1.1.1,192.0.2.0/24").
    for net in $(printf '%s' "$EXCLUDE_ROUTES" | tr ',' ' '); do
        ip route replace "$net" via "$def_gw" dev "$def_if" 2>/dev/null \
            || { log_error "TUN routing: bypass $net (EXCLUDE_ROUTES) failed"; return 1; }
    done
    ip route replace 0.0.0.0/1   dev tun0 2>/dev/null || { log_error "TUN routing: 0.0.0.0/1 failed"; return 1; }
    ip route replace 128.0.0.0/1 dev tun0 2>/dev/null || { log_error "TUN routing: 128.0.0.0/1 failed"; return 1; }
    log_info "TUN routing active (0.0.0.0/1+128.0.0.0/1 -> tun0; xray fwmark bypass: ${mark_state}; bypass via ${def_if}: private ranges,${ips}${EXCLUDE_ROUTES:+, $EXCLUDE_ROUTES})"
}

# Run setup_tun_routing until it succeeds (meant for the background, next to a
# running xray): at boot the default route / DNS may come up only later, and a
# one-shot attempt would leave TUN off until a manual restart. Permanent failures
# stop the loop. SOCKS/reverse don't depend on it and work meanwhile.
tun_routing_loop() {
    local delay=2 rc
    while :; do
        rc=0
        setup_tun_routing || rc=$?
        [ "$rc" -eq 0 ] && return 0
        if [ "$rc" -eq 2 ]; then
            log_error "TUN transparent proxy inactive (SOCKS/reverse unaffected)"
            return 0
        fi
        log_error "TUN routing not ready yet; retry in ${delay}s (SOCKS/reverse unaffected)"
        sleep "$delay"
        delay=$(next_delay "$delay")
    done
}

# TERM/INT handler while xray runs. Every command must succeed: under set -e a
# failing kill (e.g. the TUN loop already finished) would abort the script here.
stop_requested() {
    STOPPING=1
    [ -z "$TUN_PID" ] || kill "$TUN_PID" 2>/dev/null || true
    [ -z "$XRAY_PID" ] || kill -TERM "$XRAY_PID" 2>/dev/null || true
}

# Run xray and keep it running: restart it with backoff if it ever exits on its
# own (the backoff resets after a minute of uptime), re-applying TUN routing each
# time since a new tun0 loses the old routes. A container stop (TERM/INT) is
# forwarded to xray for a clean shutdown and ends the loop.
run_xray() {
    local delay=2 rc started
    XRAY_PID=""
    TUN_PID=""
    STOPPING=0
    trap stop_requested TERM INT
    while :; do
        log_info "Starting Xray-Core..."
        started=$(date +%s)
        /usr/local/bin/xray run -c "$CONFIG_FILE" &
        XRAY_PID=$!
        tun_routing_loop &
        TUN_PID=$!

        rc=0
        wait "$XRAY_PID" || rc=$?
        if [ "$STOPPING" = 1 ]; then
            # the signal interrupted wait; let xray finish its clean shutdown
            wait "$XRAY_PID" 2>/dev/null || true
            log_info "Stopped"
            return 0
        fi
        kill "$TUN_PID" 2>/dev/null || true
        XRAY_PID=""
        TUN_PID=""

        [ $(( $(date +%s) - started )) -ge 60 ] && delay=2
        log_error "Xray exited (code $rc); restarting in ${delay}s"
        nap "$delay"
        [ "$STOPPING" = 1 ] && return 0
        delay=$(next_delay "$delay")
    done
}

# =============================================================================
# Validate environment
# =============================================================================

# Container stop while still waiting for the network (subscription retries):
# nothing is running yet, just leave. Replaced once xray is started.
trap 'log_info "Stop requested"; exit 0' TERM INT

[ -z "$SUB" ] && [ -z "$SRV" ] && die "Either SUB or SRV must be set"

SERVER_INDEX="${SERVER_INDEX:-0}"
LOG_LEVEL="${LOG_LEVEL:-warning}"
DNS_SERVERS="${DNS_SERVERS:-}"
EXCLUDE_ROUTES="${EXCLUDE_ROUTES:-}"
ACCESS_LOG="${ACCESS_LOG:-}"

# =============================================================================
# Resolve VPN server URL
# =============================================================================

VPN_URL=""
if [ -n "$SRV" ]; then
    VPN_URL=$(printf '%s' "$SRV" | tr -d ' \n\r\t')
else
    fetch_sub_server "$SUB" "$SERVER_INDEX"
    VPN_URL="$SUB_LINE"
fi

log_info "VPN server: ${VPN_URL%%\?*}"
VPN_HOST=$(url_host "$VPN_URL")

# =============================================================================
# Resolve reverse server URL (optional)
# =============================================================================

REVERSE_URL=""
REVERSE_HOST=""
if [ -n "$RSRV" ]; then
    REVERSE_URL=$(printf '%s' "$RSRV" | tr -d ' \n\r\t')
elif [ -n "$RSUB" ]; then
    fetch_sub_server "$RSUB" "0"
    REVERSE_URL="$SUB_LINE"
fi

if [ -n "$REVERSE_URL" ]; then
    log_info "Reverse portal: ${REVERSE_URL%%\?*}"
    REVERSE_HOST=$(url_host "$REVERSE_URL")
    [ -z "$REVERSE_SERVICES" ] && die "REVERSE_SERVICES must be set when reverse is enabled"

    # Validate every entry up front (parse_reverse_svc dies on malformed specs).
    # Catch-all forms (single redirect / CIDR) can't be combined with others,
    # since a catch-all rule would swallow the traffic of any sibling.
    old_ifs="$IFS"
    IFS=','
    _rsvc_count=0
    for svc in $REVERSE_SERVICES; do _rsvc_count=$((_rsvc_count + 1)); done
    for svc in $REVERSE_SERVICES; do
        parse_reverse_svc "$svc"
        if [ "$_rsvc_count" -gt 1 ] && [ "$rsvc_mode" != "port" ]; then
            die "REVERSE_SERVICES: '$svc' is a catch-all ($rsvc_mode) entry; with multiple services every entry must use name:destPort:ip:port"
        fi
    done
    IFS="$old_ifs"
fi

# =============================================================================
# Build outbounds
# =============================================================================

OUTBOUNDS="[]"

# VPN outbound
VPN_OUT=$(parse_vless_url "$VPN_URL" "proxy")
OUTBOUNDS=$(echo "$OUTBOUNDS" | jq --argjson o "$VPN_OUT" '. + [$o]')

# Reverse outbound (if enabled)
if [ -n "$REVERSE_URL" ]; then
    REV_OUT=$(parse_vless_url "$REVERSE_URL" "portal-reverse" "from-portal")
    OUTBOUNDS=$(echo "$OUTBOUNDS" | jq --argjson o "$REV_OUT" '. + [$o]')
fi

# Direct outbound
OUTBOUNDS=$(echo "$OUTBOUNDS" | jq '. + [{tag:"direct",protocol:"freedom"}]')

# Local service outbounds from REVERSE_SERVICES (forms: see parse_reverse_svc)
if [ -n "$REVERSE_URL" ] && [ -n "$REVERSE_SERVICES" ]; then
    old_ifs="$IFS"
    IFS=','
    for svc in $REVERSE_SERVICES; do
        parse_reverse_svc "$svc"
        if [ "$rsvc_mode" = "cidr" ]; then
            # CIDR: no redirect — forward to the dest the portal set; finalRules
            # restrict egress to the allowed subnet (and ports, if given).
            if [ -n "$rsvc_ports" ]; then
                local_out=$(jq -n --arg tag "to-${rsvc_name}" --arg ip "$rsvc_cidr" --arg port "$rsvc_ports" \
                    '{tag:$tag, protocol:"freedom", settings:{ finalRules:[ {action:"allow", network:"tcp", ip:[$ip], port:$port}, {action:"block"} ] }}')
            else
                local_out=$(jq -n --arg tag "to-${rsvc_name}" --arg ip "$rsvc_cidr" \
                    '{tag:$tag, protocol:"freedom", settings:{ finalRules:[ {action:"allow", network:"tcp", ip:[$ip]}, {action:"block"} ] }}')
            fi
        else
            # single | port: redirect to the fixed local ip:port
            local_out=$(jq -n --arg tag "to-${rsvc_name}" --arg redirect "${rsvc_ip}:${rsvc_port}" --arg ip "${rsvc_ip}/32" --arg port "$rsvc_port" \
                '{tag:$tag, protocol:"freedom", settings:{ redirect:$redirect, finalRules:[ {action:"allow", network:"tcp", ip:[$ip], port:$port}, {action:"block"} ] }}')
        fi
        OUTBOUNDS=$(echo "$OUTBOUNDS" | jq --argjson o "$local_out" '. + [$o]')
    done
    IFS="$old_ifs"
fi

# Mark every socket xray dials (sockopt.mark -> SO_MARK) so setup_mark_bypass can
# policy-route xray's own traffic past tun0. SO_MARK needs CAP_NET_ADMIN (which
# TUN needs anyway); without it every dial would fail, so only mark when we have it.
if has_net_admin; then
    XRAY_MARK_ENABLED=1
    OUTBOUNDS=$(echo "$OUTBOUNDS" | jq --argjson m "$XRAY_MARK" \
        'map(.streamSettings = ((.streamSettings // {}) | .sockopt = ((.sockopt // {}) + {mark: $m})))')
else
    XRAY_MARK_ENABLED=0
    log_error "No CAP_NET_ADMIN: xray sockets left unmarked (fwmark bypass off)"
fi

# =============================================================================
# Build inbounds
# =============================================================================

INBOUNDS="[]"

# TUN inbound (always enabled)
TUN_IN=$(jq -n '{
    tag: "tun-in",
    protocol: "tun",
    settings: {
        name: "tun0",
        mtu: 9000,
        gateway: ["172.19.0.1/30"]
    }
}')
INBOUNDS=$(echo "$INBOUNDS" | jq --argjson i "$TUN_IN" '. + [$i]')

# SOCKS inbound (optional)
SOCKS_PORT="${SOCKS_PORT:-}"
if [ -n "$SOCKS_PORT" ]; then
    # Validate before jq --argjson, which would otherwise crash cryptically.
    case "$SOCKS_PORT" in
        ''|*[!0-9]*) die "SOCKS_PORT must be numeric (1-65535), got: $SOCKS_PORT" ;;
    esac
    if [ "$SOCKS_PORT" -lt 1 ] || [ "$SOCKS_PORT" -gt 65535 ]; then
        die "SOCKS_PORT out of range (1-65535): $SOCKS_PORT"
    fi
    if [ -n "$SOCKS_USER" ] && [ -n "$SOCKS_PASSWORD" ]; then
        SOCKS_IN=$(jq -n \
            --argjson port "$SOCKS_PORT" \
            --arg user "$SOCKS_USER" \
            --arg pass "$SOCKS_PASSWORD" \
            '{
                tag: "socks-in",
                port: $port,
                protocol: "socks",
                settings: {
                    auth: "password",
                    accounts: [{user: $user, pass: $pass}],
                    udp: true,
                    userLevel: 8
                },
                sniffing: { enabled: true, destOverride: ["http", "tls", "quic"] }
            }')
    else
        SOCKS_IN=$(jq -n --argjson port "$SOCKS_PORT" '{
            tag: "socks-in",
            port: $port,
            protocol: "socks",
            settings: { auth: "noauth", udp: true, userLevel: 8 },
            sniffing: { enabled: true, destOverride: ["http", "tls", "quic"] }
        }')
    fi
    INBOUNDS=$(echo "$INBOUNDS" | jq --argjson i "$SOCKS_IN" '. + [$i]')
fi

# =============================================================================
# Build routing
# =============================================================================

ROUTING_RULES="[]"

# Reverse traffic -> local services. "port" entries match by destPort (so several
# services share one tunnel); "single"/"cidr" entries are catch-all (no port match).
if [ -n "$REVERSE_URL" ] && [ -n "$REVERSE_SERVICES" ]; then
    old_ifs="$IFS"
    IFS=','
    for svc in $REVERSE_SERVICES; do
        parse_reverse_svc "$svc"
        if [ "$rsvc_mode" = "port" ]; then
            rule=$(jq -n --arg port "$rsvc_destport" --arg out "to-${rsvc_name}" \
                '{type:"field", inboundTag:["from-portal"], port:$port, outboundTag:$out}')
        else
            rule=$(jq -n --arg out "to-${rsvc_name}" \
                '{type:"field", inboundTag:["from-portal"], outboundTag:$out}')
        fi
        ROUTING_RULES=$(echo "$ROUTING_RULES" | jq --argjson r "$rule" '. + [$r]')
    done
    IFS="$old_ifs"
fi

# DNS bypass rule — plain-IP DNS servers resolve directly, not through the tunnel.
# Derived from DNS_SERVERS (no hardcoded resolver). Must precede the proxy
# catch-all below, otherwise the tun-in/socks-in rule matches first.
# Default (no DNS_SERVERS) uses the container's own DNS via Xray "localhost",
# which bypasses routing entirely and needs no rule here.
if [ -n "$DNS_SERVERS" ]; then
    DNS_DIRECT_IPS="[]"
    old_ifs="$IFS"
    IFS=','
    for dns_srv in $DNS_SERVERS; do
        dns_srv=$(printf '%s' "$dns_srv" | tr -d ' ')
        case "$dns_srv" in
            *://*) continue ;;           # DoH/DoT/tcp — leave to routing/tunnel
        esac
        dns_ip="${dns_srv%%:*}"          # strip optional :port
        case "$dns_ip" in
            *[!0-9.]*) : ;;              # not a bare IPv4 -> skip
            *.*.*.*) DNS_DIRECT_IPS=$(echo "$DNS_DIRECT_IPS" | jq --arg ip "$dns_ip" '. + [$ip]') ;;
        esac
    done
    IFS="$old_ifs"

    if [ "$(echo "$DNS_DIRECT_IPS" | jq 'length')" -gt 0 ]; then
        DNS_DIRECT_RULE=$(jq -n --argjson ips "$DNS_DIRECT_IPS" '{
            type: "field",
            ip: $ips,
            port: "53",
            outboundTag: "direct"
        }')
        ROUTING_RULES=$(echo "$ROUTING_RULES" | jq --argjson r "$DNS_DIRECT_RULE" '. + [$r]')
    fi
fi

# Local inbounds -> proxy
LOCAL_TAGS='["tun-in"]'
[ -n "$SOCKS_PORT" ] && LOCAL_TAGS=$(echo "$LOCAL_TAGS" | jq '. + ["socks-in"]')

PROXY_RULE=$(jq -n --argjson tags "$LOCAL_TAGS" '{
    type: "field",
    inboundTag: $tags,
    outboundTag: "proxy"
}')
ROUTING_RULES=$(echo "$ROUTING_RULES" | jq --argjson r "$PROXY_RULE" '. + [$r]')

# =============================================================================
# Assemble final config
# =============================================================================

# Logs go to stdout (error: "") so they show up in the container log (Mikrotik:
# logging=yes) instead of piling up as files on the router's flash. The access
# log writes a line per connection at ANY loglevel, so it's off unless asked for.
case "$ACCESS_LOG" in
    1|true|yes|on) XRAY_ACCESS_LOG="" ;;      # "" = stdout
    *)             XRAY_ACCESS_LOG="none" ;;
esac

CONFIG=$(jq -n \
    --arg loglevel "$LOG_LEVEL" \
    --arg access "$XRAY_ACCESS_LOG" \
    --argjson inbounds "$INBOUNDS" \
    --argjson outbounds "$OUTBOUNDS" \
    --argjson rules "$ROUTING_RULES" \
    '{
        log: { loglevel: $loglevel, access: $access, error: "" },
        inbounds: $inbounds,
        outbounds: $outbounds,
        routing: { domainStrategy: "IPIfNonMatch", rules: $rules },
        policy: {
            levels: {
                "0": { statsUserDownlink: true, statsUserUplink: true },
                "8": { connIdle: 300, downlinkOnly: 1, handshake: 4, uplinkOnly: 1 }
            },
            system: {
                statsInboundDownlink: true,
                statsInboundUplink: true,
                statsOutboundDownlink: true,
                statsOutboundUplink: true
            }
        }
    }'
)

# DNS: explicit DNS_SERVERS override, otherwise defer to the container's own
# DNS configuration (/etc/resolv.conf, set by the container runtime).
# Xray "localhost" resolves via the system resolver.
if [ -n "$DNS_SERVERS" ]; then
    CONFIG=$(echo "$CONFIG" | jq --arg servers "$DNS_SERVERS" '
        .dns = {
            queryStrategy: "UseIPv4",
            servers: ($servers | split(","))
        }'
    )
else
    CONFIG=$(echo "$CONFIG" | jq '
        .dns = {
            queryStrategy: "UseIPv4",
            servers: ["localhost"]
        }'
    )
fi

echo "$CONFIG" > "$CONFIG_FILE"

log_info "Config written to $CONFIG_FILE"

# =============================================================================
# Start Xray
# =============================================================================

run_xray
