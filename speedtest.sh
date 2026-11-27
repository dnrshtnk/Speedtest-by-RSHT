#!/bin/sh

# Small outbound network speed test. Requires curl, awk, and mktemp.
set -u
set -f
LC_ALL=C
export LC_ALL

BASE_URL=https://speed.cloudflare.com
size_mb=5
runs=2
streams=1
mode=both
ip_version=auto
upload_file=
work_dir=
target=cloudflare
peer_host=
peer_port=5201
peer_seconds=5
interactive=0
[ "$#" -eq 0 ] && interactive=1

usage() {
    cat <<'EOF'
Usage: sh speedtest.sh [options]

With no options, choose a test from the menu.

Options:
      --cloudflare     Run the original Cloudflare test directly
      --server         Prepare and run an iperf3 server
      --stop-server    Stop the server and remove its UFW rule
      --install-fail2ban  Install and start Fail2ban
      --peer HOST      Test against an iperf3 server directly
      --port PORT      iperf3 port (default: 5201)
      --seconds N      Seconds per direction for iperf3 (1-30; default: 5)
      --streams N      Parallel connections (1-8; default: 1)
  -s, --size MB        Payload per transfer in MiB (1-100; default: 5)
  -n, --runs N         Transfers per direction (1-5; default: 2)
      --download-only  Skip upload
      --upload-only    Skip download
  -4, --ipv4           Use IPv4
  -6, --ipv6           Use IPv6
  -h, --help           Show this help

Cloudflare uses about 20 MiB with one stream; four streams use about 80 MiB.
Peer mode requires iperf3 on both machines and a listening iperf3 server.
EOF
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

as_root() {
    if [ "$(id -u)" -eq 0 ]; then "$@"; else
        command -v sudo >/dev/null 2>&1 || die 'root or sudo is required'
        sudo "$@"
    fi
}

ensure_iperf() {
    command -v iperf3 >/dev/null 2>&1 && return
    printf 'Installing iperf3...\n'
    if command -v apt-get >/dev/null 2>&1; then
        as_root apt-get update && as_root apt-get install -y iperf3 || die 'iperf3 installation failed'
    elif command -v dnf >/dev/null 2>&1; then
        as_root dnf install -y iperf3 || die 'iperf3 installation failed'
    elif command -v yum >/dev/null 2>&1; then
        as_root yum install -y iperf3 || die 'iperf3 installation failed'
    elif command -v apk >/dev/null 2>&1; then
        as_root apk add iperf3 || die 'iperf3 installation failed'
    else
        die 'install iperf3 manually: package manager not supported'
    fi
    command -v iperf3 >/dev/null 2>&1 || die 'iperf3 is unavailable after installation'
}

install_fail2ban() {
    if command -v fail2ban-client >/dev/null 2>&1; then
        printf 'Fail2ban is already installed.\n'
    elif command -v apt-get >/dev/null 2>&1; then
        as_root apt-get update && as_root apt-get install -y fail2ban || die 'Fail2ban installation failed'
    elif command -v dnf >/dev/null 2>&1; then
        as_root dnf install -y fail2ban || die 'Fail2ban installation failed; check package repositories'
    elif command -v yum >/dev/null 2>&1; then
        as_root yum install -y fail2ban || die 'Fail2ban installation failed; check package repositories'
    elif command -v apk >/dev/null 2>&1; then
        as_root apk add fail2ban || die 'Fail2ban installation failed'
    else
        die 'install Fail2ban manually: package manager not supported'
    fi
    command -v fail2ban-client >/dev/null 2>&1 || die 'fail2ban-client is unavailable after installation'
    config_path=/etc/fail2ban/jail.d/99-speedtest-rsht.local
    if as_root test -e "$config_path"; then
        die "configuration $config_path already exists; review it before changing it manually"
    fi
    as_root mkdir -p /etc/fail2ban/jail.d || die 'cannot create Fail2ban configuration directory'
    if [ ! -f /var/log/auth.log ] && [ ! -f /var/log/secure ] && [ -d /run/systemd/system ]; then
        ssh_backend='backend = systemd'
    else
        ssh_backend=''
    fi
    printf '[sshd]\nenabled = true\nmaxretry = 3\nfindtime = 10m\nbantime = 300m\n%s\n' "$ssh_backend" | \
        as_root tee "$config_path" >/dev/null || die 'cannot write Fail2ban configuration'
    as_root fail2ban-client -t || die "Fail2ban configuration is invalid; review or remove $config_path before restarting the service"
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        as_root systemctl enable fail2ban && as_root systemctl restart fail2ban || die 'failed to enable or restart Fail2ban; check its configuration and logs'
        as_root systemctl is-active --quiet fail2ban || die 'Fail2ban service is not active'
    elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
        as_root rc-update add fail2ban default || die 'failed to enable Fail2ban'
        if as_root rc-service fail2ban status >/dev/null 2>&1; then
            as_root rc-service fail2ban restart || die 'failed to restart Fail2ban; check its configuration and logs'
        else
            as_root rc-service fail2ban start || die 'failed to start Fail2ban; check its configuration and logs'
        fi
    else
        die 'Fail2ban is installed but the service manager is unsupported; start it manually'
    fi
    as_root fail2ban-client status || die 'Fail2ban service is running but its client status check failed'
    as_root fail2ban-client status sshd || die 'sshd jail is not active; check Fail2ban configuration and logs'
    for setting in maxretry findtime bantime; do
        actual=$(as_root fail2ban-client get sshd "$setting") || die "cannot check sshd $setting"
        case $setting in maxretry) expected=3 ;; findtime) expected=600 ;; bantime) expected=18000 ;; esac
        [ "$actual" = "$expected" ] || die "sshd $setting is $actual, expected $expected; check other Fail2ban configuration files"
    done
    printf 'SSH protection active: 3 failures within 10 minutes, ban for 300 minutes.\n'
}

cleanup() {
    if [ -n "$upload_file" ]; then
        rm -f "$upload_file"
    fi
    if [ -n "$work_dir" ]; then
        set +f
        rm -f "$work_dir"/*
        rmdir "$work_dir"
    fi
}
trap cleanup 0
trap 'exit 130' 2
trap 'exit 143' 15

while [ "$#" -gt 0 ]; do
    case $1 in
        -s|--size)
            [ "$#" -ge 2 ] || die "$1 needs a value"
            size_mb=$2
            shift 2
            ;;
        -n|--runs)
            [ "$#" -ge 2 ] || die "$1 needs a value"
            runs=$2
            shift 2
            ;;
        --cloudflare) target=cloudflare; shift ;;
        --server) target=server; shift ;;
        --stop-server) target=stop; shift ;;
        --install-fail2ban) target=fail2ban; shift ;;
        --peer)
            [ "$#" -ge 2 ] || die "$1 needs a host"
            target=peer
            peer_host=$2
            shift 2
            ;;
        --port)
            [ "$#" -ge 2 ] || die "$1 needs a value"
            peer_port=$2
            shift 2
            ;;
        --seconds)
            [ "$#" -ge 2 ] || die "$1 needs a value"
            peer_seconds=$2
            shift 2
            ;;
        --streams)
            [ "$#" -ge 2 ] || die "$1 needs a value"
            streams=$2
            shift 2
            ;;
        --download-only) mode=download; shift ;;
        --upload-only) mode=upload; shift ;;
        -4|--ipv4) ip_version=4; shift ;;
        -6|--ipv6) ip_version=6; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1 (try --help)" ;;
    esac
done

if [ "$interactive" -eq 1 ]; then
    printf 'Choose an action:\n  1) Cloudflare\n  2) Second server: test with iperf3\n  3) First server: start iperf3 server\n  4) First server: stop iperf3 and close UFW port\n  5) Install and start Fail2ban\nChoice [1/2/3/4/5]: '
    IFS= read -r choice || die 'no choice entered'
    case $choice in
        1) target=cloudflare ;;
        2) target=peer ;;
        3) target=server ;;
        4) target=stop ;;
        5) target=fail2ban ;;
        *) die 'choose 1, 2, 3, 4 or 5' ;;
    esac
    if [ "$target" != server ] && [ "$target" != stop ] && [ "$target" != fail2ban ]; then
    printf 'Connection mode:\n  1) One stream\n  2) Multiple streams (4 by default)\nChoice [1/2]: '
    IFS= read -r choice || die 'no connection mode entered'
    case $choice in
        1) streams=1 ;;
        2)
            printf 'Number of streams [4]: '
            IFS= read -r streams || die 'no stream count entered'
            [ -n "$streams" ] || streams=4
            ;;
        *) die 'choose 1 or 2' ;;
    esac
    if [ "$target" = peer ]; then
        printf 'Other server IP or domain: '
        IFS= read -r peer_host || die 'no server entered'
    fi
    fi
fi

if [ "$target" = fail2ban ]; then
    install_fail2ban
    exit 0
fi

case $streams in ''|*[!0-9]*) die 'streams must be an integer from 1 to 8' ;; esac
[ "$streams" -ge 1 ] && [ "$streams" -le 8 ] || die 'streams must be from 1 to 8'

if [ "$target" = peer ] || [ "$target" = server ] || [ "$target" = stop ]; then
    case $peer_port in ''|*[!0-9]*) die 'port must be from 1 to 65535' ;; esac
    [ "$peer_port" -ge 1 ] && [ "$peer_port" -le 65535 ] || die 'port must be from 1 to 65535'
    if [ "$target" = peer ]; then
    case $peer_host in
        ''|-*|*[!A-Za-z0-9.:-]*) die 'enter a valid IP address or domain' ;;
    esac
    case $peer_seconds in ''|*[!0-9]*) die 'seconds must be from 1 to 30' ;; esac
    [ "$peer_seconds" -ge 1 ] && [ "$peer_seconds" -le 30 ] || die 'seconds must be from 1 to 30'
    fi
    if [ "$target" = stop ]; then
        as_root sh -c '
            state=/run/speedtest-rsht
            [ -d "$state" ] || { echo "No server managed by this script. Older versions must be stopped manually."; exit 0; }
            if [ -f "$state/pid" ]; then
                read -r pid < "$state/pid"
                case $pid in ""|*[!0-9]*) echo "Invalid PID" >&2; exit 1;; esac
                if kill -0 "$pid" 2>/dev/null; then
                    [ -f "$state/start" ] || { echo "Missing process identity" >&2; exit 1; }
                    saved=$(cat "$state/start")
                    current=$(awk "{print \$22}" "/proc/$pid/stat") || exit 1
                    [ "$saved" = "$current" ] || { echo "PID was reused; refusing to stop it" >&2; exit 1; }
                    cmd=$(tr "\000" " " < "/proc/$pid/cmdline") || exit 1
                    case $cmd in *iperf3*"-s -p "*) kill "$pid" || exit 1;; *) echo "PID belongs to another process; refusing to stop it" >&2; exit 1;; esac
                fi
                rm -f "$state/pid"
            fi
            rm -f "$state/start"
            if [ -f "$state/ufw-port" ]; then
                read -r port < "$state/ufw-port"
                case $port in ""|*[!0-9]*) echo "Invalid saved port" >&2; exit 1;; esac
                ufw --force delete allow "$port/tcp" comment speedtest-rsht || exit 1
                rm -f "$state/ufw-port"
            fi
            rm -f "$state/server.log"
            rmdir "$state" || exit 1
            echo "Server stopped; its UFW rule removed if present."
        ' || die 'could not stop server or remove its rule'
        exit 0
    fi
    ensure_iperf
    if [ "$target" = server ]; then
        as_root mkdir /run/speedtest-rsht || die 'server state already exists; stop it first with --stop-server'
        if command -v ufw >/dev/null 2>&1; then
            ufw_status=$(as_root ufw status) || die 'cannot check UFW status'
            printf '%s\n' "$ufw_status"
            case $ufw_status in
                *'Status: active'*)
                    printf 'Allowing incoming TCP port %s in UFW...\n' "$peer_port"
                    rule_result=$(as_root ufw allow "$peer_port/tcp" comment speedtest-rsht) || die 'cannot open UFW port; run --stop-server to clean up'
                    printf '%s\n' "$rule_result"
                    case $rule_result in
                        *'Skipping adding existing rule'*) printf 'Existing rule retained; it will not be deleted.\n' ;;
                        *) printf '%s\n' "$peer_port" | as_root tee /run/speedtest-rsht/ufw-port >/dev/null ;;
                    esac
                    ;;
                *'Status: inactive'*) printf 'UFW is inactive.\n' ;;
                *) die 'cannot determine UFW status' ;;
            esac
        else
            printf 'UFW is not installed; check other firewalls and provider rules.\n'
        fi
        printf 'Starting iperf3 on TCP port %s in the background.\n' "$peer_port"
        as_root sh -c 'iperf3 -s -p "$1" > /run/speedtest-rsht/server.log 2>&1 & echo $! > /run/speedtest-rsht/pid' sh "$peer_port" || die 'cannot start server'
        sleep 1
        as_root sh -c 'read -r pid < /run/speedtest-rsht/pid; kill -0 "$pid" 2>/dev/null' || die 'server failed to start; check /run/speedtest-rsht/server.log and run --stop-server'
        as_root sh -c 'read -r pid < /run/speedtest-rsht/pid; awk "{print \$22}" "/proc/$pid/stat" > /run/speedtest-rsht/start' || die 'cannot record server identity'
        printf 'Stop the server and remove its rule with menu option 4 or --stop-server.\n'
        exit 0
    fi

    peer_request() {
        case $ip_version in
            4) iperf3 -4 "$@" ;;
            6) iperf3 -6 "$@" ;;
            *) iperf3 "$@" ;;
        esac
    }

    printf 'Peer: %s:%s (TCP, %s stream(s), %s seconds per direction)\n' \
        "$peer_host" "$peer_port" "$streams" "$peer_seconds"
    if [ "$mode" != download ]; then
        printf '\nUpload (this server -> peer):\n'
        if [ "$streams" -eq 1 ]; then
            peer_request -c "$peer_host" -p "$peer_port" -t "$peer_seconds" -i 0 -f m || \
                die 'peer upload failed; check iperf3 -s and TCP port on the other server'
        else
            peer_request -c "$peer_host" -p "$peer_port" -t "$peer_seconds" -i 0 -f m -P "$streams" || \
                die 'peer upload failed; check iperf3 -s and TCP port on the other server'
        fi
    fi
    if [ "$mode" != upload ]; then
        printf '\nDownload (peer -> this server):\n'
        if [ "$streams" -eq 1 ]; then
            peer_request -c "$peer_host" -p "$peer_port" -t "$peer_seconds" -i 0 -f m -R || \
                die 'peer download failed; check iperf3 -s and TCP port on the other server'
        else
            peer_request -c "$peer_host" -p "$peer_port" -t "$peer_seconds" -i 0 -f m -P "$streams" -R || \
                die 'peer download failed; check iperf3 -s and TCP port on the other server'
        fi
    fi
    exit 0
fi

case $size_mb in ''|*[!0-9]*) die 'size must be an integer from 1 to 100' ;; esac
case $runs in ''|*[!0-9]*) die 'runs must be an integer from 1 to 5' ;; esac
[ "$size_mb" -ge 1 ] && [ "$size_mb" -le 100 ] || die 'size must be from 1 to 100 MiB'
[ "$runs" -ge 1 ] && [ "$runs" -le 5 ] || die 'runs must be from 1 to 5'

command -v curl >/dev/null 2>&1 || die 'curl is required'
command -v awk >/dev/null 2>&1 || die 'awk is required'
if [ "$mode" != download ] || [ "$streams" -gt 1 ]; then
    command -v mktemp >/dev/null 2>&1 || die 'mktemp is required for upload'
fi

curl_request() {
    case $ip_version in
        4) curl -4 "$@" ;;
        6) curl -6 "$@" ;;
        *) curl "$@" ;;
    esac
}

sum() {
    awk -v a="$1" -v b="$2" 'BEGIN { printf "%.6f", a + b }'
}

# Run one round of parallel transfers. Throughput uses all bytes divided by
# the longest request time, so early-finished streams are not overcounted.
parallel_round() {
    p_direction=$1
    p_run=$2
    p_pids=
    p_stream=1
    while [ "$p_stream" -le "$streams" ]; do
        p_file="$work_dir/$p_direction-$p_run-$p_stream"
        if [ "$p_direction" = download ]; then
            curl_request -fsS --connect-timeout 10 --max-time 60 \
                -o /dev/null -w '%{size_download} %{time_total}' \
                "$BASE_URL/__down?bytes=$bytes" > "$p_file" &
        else
            curl_request -fsS --connect-timeout 10 --max-time 60 \
                -o /dev/null -w '%{size_upload} %{time_total}' \
                -H 'Content-Type: application/octet-stream' \
                --data-binary "@$upload_file" "$BASE_URL/__up" > "$p_file" &
        fi
        p_pids="$p_pids $!"
        p_stream=$((p_stream + 1))
    done

    p_failed=0
    for p_pid in $p_pids; do
        wait "$p_pid" || p_failed=1
    done
    [ "$p_failed" -eq 0 ] || die "$p_direction run $p_run failed"

    p_total=0
    p_max=0
    p_stream=1
    while [ "$p_stream" -le "$streams" ]; do
        p_file="$work_dir/$p_direction-$p_run-$p_stream"
        p_result=$(cat "$p_file") || die 'cannot read transfer result'
        set -- $p_result
        [ "$#" -eq 2 ] || die "invalid $p_direction response"
        awk -v got="$1" -v expected="$bytes" -v duration="$2" \
            'BEGIN { exit !(got >= expected && duration > 0) }' || \
            die "$p_direction run $p_run returned too little data"
        p_total=$((p_total + $1))
        p_max=$(awk -v a="$p_max" -v b="$2" 'BEGIN { if (a > b) print a; else print b }')
        p_stream=$((p_stream + 1))
    done
    parallel_rate=$(awk -v bytes="$p_total" -v seconds="$p_max" \
        'BEGIN { printf "%.6f", bytes * 8 / seconds / 1000000 }')
}

bytes=$((size_mb * 1048576))
printf 'Target: Cloudflare (%s)\n' "$BASE_URL"
printf 'Payload: %s MiB x %s stream(s) x %s run(s) per direction\n' \
    "$size_mb" "$streams" "$runs"

latency_sum=0
i=1
while [ "$i" -le 3 ]; do
    result=$(curl_request -fsS --connect-timeout 10 --max-time 60 \
        -o /dev/null -w '%{time_starttransfer}' \
        "$BASE_URL/cdn-cgi/trace") || die 'latency request failed'
    latency_sum=$(sum "$latency_sum" "$result")
    i=$((i + 1))
done
awk -v total="$latency_sum" 'BEGIN { printf "HTTP latency: %.1f ms (3-request average)\n", total / 3 * 1000 }'

if [ "$streams" -gt 1 ]; then
    work_dir=$(mktemp -d "${TMPDIR:-/tmp}/speedtest.XXXXXXXX") || \
        die 'cannot create temporary result directory'
fi

if [ "$mode" != upload ]; then
    download_sum=0
    i=1
    while [ "$i" -le "$runs" ]; do
        if [ "$streams" -eq 1 ]; then
            result=$(curl_request -fsS --connect-timeout 10 --max-time 60 \
                -o /dev/null -w '%{size_download} %{speed_download}' \
                "$BASE_URL/__down?bytes=$bytes") || die "download run $i failed"
            set -- $result
            [ "$#" -eq 2 ] || die 'invalid download response'
            awk -v got="$1" -v expected="$bytes" -v speed="$2" \
                'BEGIN { exit !(got >= expected && speed > 0) }' || die "download run $i returned too little data"
            download_sum=$(sum "$download_sum" "$2")
        else
            parallel_round download "$i"
            download_sum=$(sum "$download_sum" "$parallel_rate")
        fi
        i=$((i + 1))
    done
    if [ "$streams" -eq 1 ]; then
        awk -v total="$download_sum" -v n="$runs" \
            'BEGIN { printf "Download: %.2f Mbps (%d-run average)\n", total / n * 8 / 1000000, n }'
    else
        awk -v total="$download_sum" -v n="$runs" \
            'BEGIN { printf "Download: %.2f Mbps (%d-run average, parallel)\n", total / n, n }'
    fi
fi

if [ "$mode" != download ]; then
    upload_file=$(mktemp "${TMPDIR:-/tmp}/speedtest.XXXXXXXX") || die 'cannot create temporary upload file'
    awk -v mib="$size_mb" 'BEGIN {
        block = sprintf("%1024s", "")
        gsub(/ /, "0", block)
        for (i = 0; i < mib * 1024; i++) printf "%s", block
    }' > "$upload_file" || die 'cannot prepare upload payload'
    upload_sum=0
    i=1
    while [ "$i" -le "$runs" ]; do
        if [ "$streams" -eq 1 ]; then
            result=$(curl_request -fsS --connect-timeout 10 --max-time 60 \
                -o /dev/null -w '%{size_upload} %{speed_upload}' \
                -H 'Content-Type: application/octet-stream' \
                --data-binary "@$upload_file" "$BASE_URL/__up") || die "upload run $i failed"
            set -- $result
            [ "$#" -eq 2 ] || die 'invalid upload response'
            awk -v got="$1" -v expected="$bytes" -v speed="$2" \
                'BEGIN { exit !(got >= expected && speed > 0) }' || die "upload run $i sent too little data"
            upload_sum=$(sum "$upload_sum" "$2")
        else
            parallel_round upload "$i"
            upload_sum=$(sum "$upload_sum" "$parallel_rate")
        fi
        i=$((i + 1))
    done
    if [ "$streams" -eq 1 ]; then
        awk -v total="$upload_sum" -v n="$runs" \
            'BEGIN { printf "Upload: %.2f Mbps (%d-run average)\n", total / n * 8 / 1000000, n }'
    else
        awk -v total="$upload_sum" -v n="$runs" \
            'BEGIN { printf "Upload: %.2f Mbps (%d-run average, parallel)\n", total / n, n }'
    fi
fi
