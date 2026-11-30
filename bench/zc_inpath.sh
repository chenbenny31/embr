#!/usr/bin/env bash
# zc_inpath.sh — does SEND_ZC pay for itself in embr's QUIC send path? One CSV row per transfer.
# Run it on the receiver; it starts every push on the sender over ssh.
#
#   SENDER=user@host SSH_KEY=~/.ssh/key bash bench/zc_inpath.sh       pre-flight, then the 50 runs
#   LOOPBACK=1 SMOKE=1 bash bench/zc_inpath.sh                        both ends here, every knob combination once:
#                                                                     a functional test, never a measurement
#
# Send API (the sender's EMBR_QUIC_EGRESS), all three from the same slot pool:
#   sendmsg     pool-sendmsg   sendmsg(2)
#   uring_copy  uring-copy     io_uring SEND, the kernel copies
#   send_zc     zc             io_uring SEND_ZC from the registered slab
# Batch cap: EMBR_QUIC_GSO_SEGS, the most packets one submission carries. What was really sent is in the
#   bytes-per-submission histogram.
# Slot policy: EMBR_QUIC_SLOT_ORDER, mru (the free slot released last) or rr (the one free the longest).
#
# Main matrix: 3 APIs x caps 1, 16, 48 x 5 rounds with mru. Control: uring_copy, cap 16, rr, once per round.
# The ten runs of a round are shuffled; the seed is recorded.
#
# embr sizes its pool from the cap (128 packets in whole slots: 128, 8 and 3 slots at caps 1, 16, 48), so the
# matrix changes the bytes per submission and the number of slots together. After the matrix, an extra set
# (extra.csv, not part of the 50 runs) runs EXTRA_SPECS, "api cap policy slots" each, EXTRA_ROUNDS times:
#   cap 48 with 8 slots, the pool of cap 16, on all three APIs: the cap without the smaller pool
#   sendmsg, cap 16, round robin over 8 and over 64 slots: sendmsg frees its slot at once, so most recent
#   first reuses one slot and round robin walks the whole pool; the reuse order with nothing else changed
#
# The window on the sender starts when the push is listening (its file is hashed by then) and ends when
# the push has exited, which is after its ring is drained. The pull is started at once on READY.
#
# Writes into $OUT: runs.csv (the matrix), preflight.csv (same columns), idle.csv, env.txt, status.txt,
# hist/<run_id>.txt (the run's histograms as the sender printed them), logs/. Addresses are not written.
#
# Knobs: EXTRA_SPECS EXTRA_ROUNDS (0: no extra set)
#        SENDER SSH_KEY SENDER_REPO SENDER_BUILD BUILD ROUNDS FILE_GB (0: sized after the pre-flight so
#        the fastest run lasts TARGET_S) MAX_FILE_GB PREFLIGHT_MB SEED OUT PORT SEND_CPU RUN_TIMEOUT
#        BUDGET_MIN (no round is started that would end after it) DIR SMOKE
# Needs on both hosts: an embr build, the QUIC cert of install.sh, /usr/bin/time, ss, taskset; tc and
# ethtool for the qdisc and ENA counters (NA without them).

set -uo pipefail

SELF=$(readlink -f "${BASH_SOURCE[0]}")
REPO=$(dirname "$(dirname "$SELF")")
BUILD="${BUILD:-$REPO/build}"
EMBR="$BUILD/embr"
CERT="${CERT:-$HOME/.config/embr/cert.pem}"
KEY="${KEY:-$HOME/.config/embr/key.pem}"
DIR="${DIR:-/dev/shm/embr-zcx}"
TICK=$(getconf CLK_TCK)

log() { echo "[zcx $(date -u +%H:%M:%S)] $*" >&2; }
die() { log "FATAL: $*"; [[ -n "${OUT:-}" && -d "${OUT:-}" ]] && echo "$(date -u +%H:%M:%S) STOPPED: $*" >> "$OUT/status.txt"; exit "${2:-1}"; }

# ── both hosts ──────────────────────────────────────────────────────────────────────────────

build_id() { # the deployed archive's checksum, or the commit
    if [[ -f "$REPO/BUILD_ID" ]]; then cat "$REPO/BUILD_ID"; return; fi
    local id; id=$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo unknown)
    [[ -n "$(git -C "$REPO" status --porcelain -- src bench CMakeLists.txt 2>/dev/null)" ]] && id+="-dirty"
    echo "$id"
}

peer_dev() { # the device that carries packets to whoever is on the other end of this ssh session
    if [[ -n "${SSH_CLIENT:-}" ]]; then ip -o route get "${SSH_CLIENT%% *}" | sed -n 's/.* dev \([^ ]*\).*/\1/p'
    else echo lo; fi
}

cpu_ticks() { awk 'NR == 1 { print $2 + $3 + $4 + $7 + $8, $7 + $8, $9; exit }' /proc/stat; } # busy irq steal

# counters of one moment: "time busy irq steal proc_user proc_sys nic_bytes nic_packets qdisc_drops ena_bw_out ena_pps"
# CPU fields in clock ticks; interrupts and softirq are inside busy once. /proc/stat is read last at the
# start of a window and first at its end, so taking the other counters stays outside the window.
snap() { # <dev> <pid or -> <start|end>
    local dev=$1 pid=$2 edge=$3 cpu="" proc="0 0" now
    read_cpu() {
        now=$(date +%s.%N); cpu=$(cpu_ticks)
        [[ $pid != - && -r /proc/$pid/stat ]] && proc=$(awk '{ sub(/.*\) /, ""); print $12, $13 }' "/proc/$pid/stat")
    }
    [[ $edge == end ]] && read_cpu
    local bytes packets drops=NA bw=NA pps=NA
    bytes=$(< "/sys/class/net/$dev/statistics/tx_bytes"); packets=$(< "/sys/class/net/$dev/statistics/tx_packets")
    if command -v tc > /dev/null; then
        drops=$(tc -s qdisc show dev "$dev" root 2> /dev/null |
                awk '{ for (i = 1; i < NF; i++) if ($i == "(dropped") { gsub(",", "", $(i + 1)); s += $(i + 1) } } END { print s + 0 }')
    fi
    if command -v ethtool > /dev/null; then
        read -r bw pps < <(ethtool -S "$dev" 2> /dev/null |
            awk '$1 == "bw_out_allowance_exceeded:" { b = $2 } $1 == "pps_allowance_exceeded:" { p = $2 }
                 END { print (b == "" ? "NA" : b), (p == "" ? "NA" : p) }')
    fi
    [[ $edge == start ]] && read_cpu
    echo "$now $cpu $proc $bytes $packets $drops $bw $pps"
}

snap_delta() { # <start line> <end line> -> key=value words
    awk -v tick="$TICK" -v a="$1" -v b="$2" 'BEGIN {
        split(a, s, " "); split(b, e, " ")
        printf "window_s=%.3f busy_s=%.2f irq_s=%.2f steal_s=%.2f", e[1] - s[1], (e[2] - s[2]) / tick, (e[3] - s[3]) / tick, (e[4] - s[4]) / tick
        printf " nic_tx_bytes=%.0f nic_tx_packets=%.0f", e[7] - s[7], e[8] - s[8]
        printf " qdisc_drops=%s", (e[9] == "NA" ? "NA" : e[9] - s[9])
        printf " ena_bw_out=%s ena_pps=%s\n", (e[10] == "NA" ? "NA" : e[10] - s[10]), (e[11] == "NA" ? "NA" : e[11] - s[11]) }'
}

cmd_sender_check() { # one line the controller compares with its own
    [[ -x "$EMBR" ]] || { echo "CHECK error=no-embr-binary"; return 1; }
    [[ -f "$CERT" && -f "$KEY" ]] || { echo "CHECK error=no-quic-cert"; return 1; }
    [[ -x /usr/bin/time ]] || { echo "CHECK error=no-usr-bin-time"; return 1; }
    echo "CHECK build_id=$(build_id) dev=$(peer_dev) cpus=$(nproc) shm_free_kb=$(df -k --output=avail /dev/shm | tail -1 | tr -d ' ')"
}

cmd_sender_file() { # <name> <MiB>: one source file on tmpfs; any other source file there is removed first
    mkdir -p "$DIR"
    local f="$DIR/$1" bytes=$(( $2 * 1048576 )) other
    for other in "$DIR"/zcx-*.bin; do [[ -e $other && $other != "$f" ]] && rm -f "$other" "$DIR/.$(basename "$other").embr.hash" "$other.embr.hash"; done
    [[ -f "$f" && $(stat -c %s "$f") -eq $bytes ]] || head -c "$bytes" /dev/urandom > "$f"
    echo "FILE $f"
}

cmd_sender_idle() { # <seconds> <dev>: the host with no transfer running
    local a b; a=$(snap "$2" - start); sleep "$1"; b=$(snap "$2" - end)
    echo "IDLE $(snap_delta "$a" "$b")"
}

cmd_sender_run() { # <api> <cap> <policy> <file> <port> <cpu> <timeout s> <dev> <slots or ->: one push; prints READY, then SENDER
    local api=$1 cap=$2 policy=$3 file=$4 port=$5 cpu=$6 timeout=$7 dev=$8 slots=${9:--} mode
    local -a pool_env=(); [[ $slots != - ]] && pool_env=(EMBR_QUIC_ZC_SLOTS="$slots")
    case $api in sendmsg) mode=pool-sendmsg ;; uring_copy) mode=uring-copy ;; send_zc) mode=zc ;;
        *) echo "SENDER exit=64 reason=unknown-api"; return 64 ;; esac
    local tmp; tmp=$(mktemp -d)
    taskset -c "$cpu" /usr/bin/time -f '%U %S' -o "$tmp/time" \
        env EMBR_QUIC_STATS=1 EMBR_QUIC_EGRESS="$mode" EMBR_QUIC_GSO_SEGS="$cap" EMBR_QUIC_SLOT_ORDER="$policy" "${pool_env[@]}" \
        "$EMBR" push "$file" --port "$port" --transport quic --cert "$CERT" --key "$KEY" > /dev/null 2> "$tmp/err" &
    local timer=$! tries=0
    until [[ -n "$(ss -H -lnu "sport = :$port" 2> /dev/null)" ]]; do
        if ! kill -0 "$timer" 2> /dev/null || (( ++tries > 3600 )); then
            kill "$timer" 2> /dev/null; cat "$tmp/err" >&2; rm -rf "$tmp"
            echo "SENDER exit=70 reason=push-never-listened"; return 70
        fi
        sleep 0.05
    done
    local pid; pid=$(pgrep -P "$timer" | head -1)
    # the watchdog must not keep this command's output open: over ssh the session would last until its sleep ends
    ( exec > /dev/null 2>&1; sleep "$timeout"; kill "${pid:-$timer}" ) & local watchdog=$!
    local start end rc
    start=$(snap "$dev" "${pid:--}" start)
    echo READY
    wait "$timer"; rc=$?
    end=$(snap "$dev" - end)
    pkill -P "$watchdog" 2> /dev/null; kill "$watchdog" 2> /dev/null; wait "$watchdog" 2> /dev/null
    # the push's CPU inside the window: its total at exit less what it had spent when it began to listen
    local proc; proc=$(awk -v tick="$TICK" -v total="$(tail -1 "$tmp/time" 2> /dev/null)" -v ready="$(awk '{ print $5, $6 }' <<< "$start")" 'BEGIN {
        split(total, t, " "); split(ready, r, " "); printf "proc_user_s=%.2f proc_sys_s=%.2f", t[1] - r[1] / tick, t[2] - r[2] / tick }')
    echo "SENDER exit=$rc $(snap_delta "$start" "$end") $proc"
    cat "$tmp/err" >&2
    rm -rf "$tmp"
}

cmd_env() { # <role>: this host, with no address in it
    local dev=${2:-$(peer_dev)} token type=not-ec2 zone=""
    token=$(curl -s -m 1 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token 2> /dev/null || true)
    if [[ -n $token ]]; then
        type=$(curl -s -m 1 -H "X-aws-ec2-metadata-token: $token" http://169.254.169.254/latest/meta-data/instance-type 2> /dev/null)
        zone=$(curl -s -m 1 -H "X-aws-ec2-metadata-token: $token" http://169.254.169.254/latest/meta-data/placement/availability-zone 2> /dev/null)
    fi
    local pc="$HOME/.local/ngtcp2/lib/pkgconfig:$HOME/.local/wolfssl/lib/pkgconfig:$HOME/.local/isa-l_crypto/lib/pkgconfig"
    echo "# $1"
    echo "build_id: $(build_id)"
    echo "embr_sha256: $(sha256sum "$EMBR" 2> /dev/null | cut -d' ' -f1)"
    echo "kernel: $(uname -r)"
    echo "kernel command line: $(sed -E 's/(root|UUID|PARTUUID|resume)=[^ ]*/\1=.../g' /proc/cmdline)"
    echo "iommu: $(ls /sys/kernel/iommu_groups 2> /dev/null | wc -l) groups; in the command line: $(grep -o -E '(intel_iommu|amd_iommu|iommu)[^ ]*' /proc/cmdline | tr '\n' ' ' | sed 's/^$/nothing/')"
    echo "distribution: $(. /etc/os-release 2> /dev/null; echo "${PRETTY_NAME:-unknown}")"
    echo "cpu: $(sed -n 's/^model name[^:]*: //p' /proc/cpuinfo | head -1)"
    echo "cpus: $(nproc) ($(lscpu 2> /dev/null | sed -n 's/^Thread(s) per core: *//p') threads per core, $(lscpu 2> /dev/null | sed -n 's/^Core(s) per socket: *//p') cores); L1d $(lscpu 2> /dev/null | sed -n 's/^L1d cache: *//p'), L2 $(lscpu 2> /dev/null | sed -n 's/^L2 cache: *//p'), L3 $(lscpu 2> /dev/null | sed -n 's/^L3 cache: *//p')"
    echo "memory: $(awk '/MemTotal/ { printf "%.1f GiB", $2 / 1048576 }' /proc/meminfo)"
    echo "instance: $type $zone"
    echo "memlock: $(ulimit -l) KiB"
    echo "sysctl: net.core.optmem_max=$(sysctl -n net.core.optmem_max 2> /dev/null) net.core.wmem_max=$(sysctl -n net.core.wmem_max 2> /dev/null) net.core.rmem_max=$(sysctl -n net.core.rmem_max 2> /dev/null) net.core.default_qdisc=$(sysctl -n net.core.default_qdisc 2> /dev/null)"
    echo "liburing: $(pkg-config --modversion liburing 2> /dev/null || echo unknown)  ngtcp2: $(PKG_CONFIG_PATH=$pc pkg-config --modversion libngtcp2 2> /dev/null || echo unknown)  wolfssl: $(PKG_CONFIG_PATH=$pc pkg-config --modversion wolfssl 2> /dev/null || echo unknown)  isa-l_crypto: $(PKG_CONFIG_PATH=$pc pkg-config --modversion libisal_crypto 2> /dev/null || echo none)"
    echo "compiler: $(sed -n 's/^CMAKE_CXX_COMPILER:[A-Z]*=//p' "$BUILD/CMakeCache.txt" 2> /dev/null | xargs -r -I{} sh -c '{} --version | head -1')"
    echo "build_type: $(sed -n 's/^CMAKE_BUILD_TYPE:[A-Z]*=//p' "$BUILD/CMakeCache.txt" 2> /dev/null)  flags: $(sed -n 's/^CMAKE_CXX_FLAGS:[A-Z]*=//p' "$BUILD/CMakeCache.txt" 2> /dev/null) $(sed -n 's/^CMAKE_CXX_FLAGS_RELEASE:[A-Z]*=//p' "$BUILD/CMakeCache.txt" 2> /dev/null)"
    if [[ -f "$HOME/src/ngtcp2/lib/ngtcp2_ppe.c" ]]; then # where the AEAD writes: the source this host built
        echo "ngtcp2 source $(git -C "$HOME/src/ngtcp2" describe --tags --always 2> /dev/null), ngtcp2_ppe_final: $(grep -n -A1 'rv = cc->encrypt(' "$HOME/src/ngtcp2/lib/ngtcp2_ppe.c" | tr -s ' \n' ' ')"
    fi
    echo "device: $dev  mtu: $(< "/sys/class/net/$dev/mtu")  qdisc: $(tc qdisc show dev "$dev" root 2> /dev/null | awk '{ print $2; exit }')"
    if command -v ethtool > /dev/null && [[ $dev != lo ]]; then
        ethtool -i "$dev" 2> /dev/null | grep -E '^(driver|version|firmware-version):' | sed 's/^/ethtool -i: /'
        echo "ethtool -k, on: $(ethtool -k "$dev" 2> /dev/null | sed -n 's/^\([a-z0-9-]*\): on.*/\1/p' | tr '\n' ' ')"
        echo "ethtool -k, off: $(ethtool -k "$dev" 2> /dev/null | sed -n 's/^\([a-z0-9-]*\): off.*/\1/p' | tr '\n' ' ')"
        echo "ethtool -l: $(ethtool -l "$dev" 2> /dev/null | grep -E '^Combined' | tr -s ' \t' ' ' | tr '\n' ';')"
    fi
    echo "interrupts of $dev (irq: cpus allowed):"
    awk -v dev="$dev" '$NF ~ dev { sub(":", "", $1); print $1 }' /proc/interrupts | while read -r irq; do
        echo "  $irq: $(cat "/proc/irq/$irq/smp_affinity_list" 2> /dev/null)"
    done
    cmd_softirq
}

cmd_softirq() { # where the network softirq work has landed so far, per CPU
    echo "softirq since boot, per CPU: $(awk 'NR == 1 { n = NF } $1 == "NET_TX:" || $1 == "NET_RX:" { printf "%s", $1; for (i = 2; i <= n + 1; i++) printf " %s", $i; printf "; " }' /proc/softirqs)"
}

# ── controller (the receiver) ───────────────────────────────────────────────────────────────

on_sender() {
    # no stdin: ssh would otherwise read the run list that the calling loop is reading
    if [[ ${LOOPBACK:-0} == 1 ]]; then BUILD="$BUILD" DIR="$DIR" bash "$SELF" "$@" < /dev/null
    else ssh -n "${SSH_OPTS[@]}" "$SENDER" "BUILD='$SENDER_BUILD' DIR='$DIR' bash '$SENDER_REPO/bench/zc_inpath.sh' $*"; fi
}

kv() { sed -n "s/.*[ ]$1=\([^ ]*\).*/\1/p" <<< " $2" | head -1; } # kv <key> <line>

shuffled() { # <seed>: stdin lines in an order fixed by the seed
    awk -v seed="$1" 'BEGIN { srand(seed) } { a[NR] = $0 }
        END { for (i = NR; i > 1; i--) { j = int(rand() * i) + 1; t = a[i]; a[i] = a[j]; a[j] = t } for (i = 1; i <= NR; i++) print a[i] }'
}

pctl() { # <p> <"bucket:count ..." in rising bucket order> -> the bucket holding that quantile; empty when no counts
    awk -v p="$1" 'BEGIN { RS = " " } /:/ { split($0, a, ":"); idx[++n] = a[1] + 0; cnt[n] = a[2] + 0; total += a[2] }
        END { if (total == 0) exit; need = p * total; for (i = 1; i <= n; i++) { cum += cnt[i]; if (cum >= need) { print idx[i]; exit } } }' <<< "$2"
}
scaled() { [[ -n $1 ]] && awk -v v="$1" -v m="$2" -v f="$3" 'BEGIN { printf f, v * m }'; } # scaled <value or empty> <factor> <format>

CSV_HEADER="run_id,round,api,batch_cap,slot_policy,pool_capacity,queue_depth,bytes_delivered,wall_s,goodput_gbps,submissions,bytes_per_submit_p10,bytes_per_submit_p50,bytes_per_submit_p90,zc_notifs,zc_copied,pool_peak_in_use,pool_exhausted,reuse_interval_p50,reuse_interval_p90,build_ns_per_byte_p50,build_ns_per_byte_p90,send_errors,sender_proc_user_s,sender_proc_sys_s,sender_sys_busy_s,sender_cpu_s_per_gib,receiver_cpu_s_per_gib,kind,attempt,valid,invalid_reason,env_flags,sender_proc_cpu_s_per_gib,sender_window_s,sender_irq_s,sender_steal_s,receiver_proc_user_s,receiver_proc_sys_s,receiver_sys_busy_s,datagrams,completed,completed_bytes,submit_calls,zc_more,zc_fixed,zc_inflight,registered,fallback,by_sendmsg,mode,nic_tx_bytes,qdisc_drops,ena_bw_out_exceeded,ena_pps_exceeded,send_errors_by_errno,build_samples"

# sets RUN_VERDICT: ok | run:<reason> (worth one repeat) | path:<reason> (not the path that was asked for)
# RUN_SLOTS: "-" for embr's own pool size, or the number of slots to ask for
RUN_SLOTS=-
run_one() { # <csv> <kind> <round> <api> <cap> <policy> <attempt> <file> <file bytes>
    local csv=$1 kind=$2 round=$3 api=$4 cap=$5 policy=$6 attempt=$7 file=$8 file_bytes=$9
    SEQ=$(( SEQ + 1 ))
    local rid; rid=$(printf '%03d-%s-r%s-%s-c%s-%s%s-a%s' "$SEQ" "$kind" "$round" "$api" "$cap" "$policy" "$([[ $RUN_SLOTS != - ]] && echo "-s$RUN_SLOTS")" "$attempt")
    local l="$OUT/logs/$rid" out="$DIR/out.bin"
    rm -f "$out" "$DIR/.out.bin.embr.partial"
    on_sender sender-run "$api" "$cap" "$policy" "$file" "$PORT" "$SEND_CPU" "$RUN_TIMEOUT" "$SENDER_DEV" "$RUN_SLOTS" > "$l.sender" 2> "$l.push.err" &
    local job=$! tries=0 pull_rc=125 wall=0 ruser=0 rsys=0 c0 c1 rbusy=0
    until grep -q '^READY' "$l.sender" 2> /dev/null; do
        if ! kill -0 "$job" 2> /dev/null || (( ++tries > 15000 )); then break; fi
        sleep 0.02
    done
    if grep -q '^READY' "$l.sender" 2> /dev/null; then
        c0=$(cpu_ticks)
        EMBR_QUIC_STATS=1 /usr/bin/time -f '%e %U %S' -o "$l.pull.time" timeout "$RUN_TIMEOUT" \
            "$EMBR" pull "$SENDER_ADDR" --port "$PORT" --transport quic --out "$out" < /dev/null > /dev/null 2> "$l.pull.err"
        pull_rc=$?
        c1=$(cpu_ticks)
        read -r wall ruser rsys <<< "$(tail -1 "$l.pull.time")"
        rbusy=$(awk -v a="${c0%% *}" -v b="${c1%% *}" -v tick="$TICK" 'BEGIN { printf "%.2f", (b - a) / tick }')
    fi
    wait "$job" 2> /dev/null
    rm -f "$out" "$DIR/.out.bin.embr.partial"
    [[ ${LOOPBACK:-0} == 1 ]] || sed -i "s/${SENDER_ADDR//./\\.}/SENDER/g" "$l.sender" "$l.push.err" "$l.pull.err" 2> /dev/null

    local s e; s=$(grep -a '^SENDER ' "$l.sender" | tail -1); e=$(grep -a '^\[quic-egress\]' "$l.push.err" | tail -1)
    grep -a -E '^\[quic-(egress|hist|errno)\]' "$l.push.err" > "$OUT/hist/$rid.txt" 2> /dev/null
    local h_bytes h_reuse h_build errs
    h_bytes=$(sed -n 's/^\[quic-hist\] send_bytes_div16 //p' "$l.push.err" | tail -1)
    h_reuse=$(sed -n 's/^\[quic-hist\] reuse_interval //p' "$l.push.err" | tail -1)
    h_build=$(sed -n 's/^\[quic-hist\] build_ns_per_byte_x100 //p' "$l.push.err" | tail -1)
    errs=$(sed -n 's/^\[quic-errno\] *//p' "$l.push.err" | tail -1)
    local mode sends completed cbytes datagrams notifs more copied fixed waits inflight by_sendmsg registered fallback order pool depth peak submits
    mode=$(kv mode "$e"); sends=$(kv sends "$e"); completed=$(kv completed "$e"); cbytes=$(kv completed_bytes "$e")
    datagrams=$(kv datagrams "$e"); notifs=$(kv notifs "$e"); more=$(kv more "$e"); copied=$(kv copied "$e")
    fixed=$(kv fixed "$e"); waits=$(kv waits "$e"); inflight=$(kv inflight "$e"); by_sendmsg=$(kv by_sendmsg "$e")
    registered=$(kv registered "$e"); fallback=$(kv fallback "$e"); order=$(kv order "$e"); pool=$(kv pool "$e")
    depth=$(kv queue_depth "$e"); peak=$(kv peak_inflight "$e"); submits=$(kv submit_calls "$e")

    local want reason="" flags=""
    case $api in sendmsg) want=pool-sendmsg ;; uring_copy) want=uring-copy ;; send_zc) want=zc ;; esac
    if [[ $pull_rc -ne 0 ]]; then
        if grep -q -i -E 'hash|mismatch' "$l.pull.err" 2> /dev/null; then reason="path:hash-mismatch"
        elif [[ $pull_rc -eq 124 ]]; then reason="run:pull-timeout"
        elif [[ $pull_rc -eq 125 ]]; then reason="run:sender-not-ready"
        else reason="run:pull-exit-$pull_rc"; fi
    elif [[ $(kv exit "$s") != 0 ]]; then reason="run:push-exit-$(kv exit "$s")"
    elif [[ -z $mode ]]; then reason="run:no-egress-line"
    elif [[ $mode != "$want" ]]; then reason="path:ran-as-$mode"
    elif [[ $order != "$policy" ]]; then reason="path:slot-order-$order"
    elif [[ $RUN_SLOTS != - && $pool != "$RUN_SLOTS" ]]; then reason="path:pool-of-$pool"
    elif [[ ${by_sendmsg:-1} != 0 || ${fallback:-1} != 0 ]]; then reason="path:outside-the-pool-${by_sendmsg}-fallback-${fallback}"
    elif [[ $api != send_zc && ( ${notifs:-1} != 0 || ${more:-1} != 0 ) ]]; then reason="path:copying-send-got-notifs"
    elif [[ $api == sendmsg && ${submits:-1} != 0 ]]; then reason="path:sendmsg-used-the-ring"
    elif [[ $api == send_zc && ${registered:-0} != 1 ]]; then reason="path:slab-not-registered"
    elif [[ $api == send_zc && ${fixed:-0} != "$sends" ]]; then reason="path:fixed-${fixed}-of-${sends}"
    elif [[ $api == send_zc && ( ${more:-0} != "${notifs:-1}" || ${inflight:-1} != 0 ) ]]; then reason="path:not-drained-more-${more}-notifs-${notifs}-inflight-${inflight}"
    fi
    RUN_VERDICT=${reason:-ok}

    local nic drops bw pps
    nic=$(kv nic_tx_bytes "$s"); drops=$(kv qdisc_drops "$s"); bw=$(kv ena_bw_out "$s"); pps=$(kv ena_pps "$s")
    [[ -n $bw && $bw != NA && $bw != 0 ]] && flags+="ena-bw-out;"
    [[ -n $pps && $pps != NA && $pps != 0 ]] && flags+="ena-pps;"
    [[ -n $drops && $drops != NA && $drops != 0 ]] && flags+="qdisc-drops;"
    [[ -n $nic && -n $cbytes ]] && (( nic < cbytes )) && flags+="nic-counted-less-than-sent;"
    awk -v st="$(kv steal_s "$s")" -v w="$(kv window_s "$s")" 'BEGIN { exit !(w > 0 && st / w > 0.01) }' && flags+="steal-over-1pct;"

    awk -v OFS=, -v rid="$rid" -v round="$round" -v api="$api" -v cap="$cap" -v policy="$policy" -v pool="${pool:-}" -v depth="${depth:-}" \
        -v fb="$file_bytes" -v wall="$wall" -v sends="${sends:-}" \
        -v b10="$(scaled "$(pctl 0.10 "$h_bytes")" 16 %d)" -v b50="$(scaled "$(pctl 0.50 "$h_bytes")" 16 %d)" -v b90="$(scaled "$(pctl 0.90 "$h_bytes")" 16 %d)" \
        -v notifs="${notifs:-}" -v copied="${copied:-}" -v peak="${peak:-}" -v waits="${waits:-}" \
        -v r50="$(pctl 0.50 "$h_reuse")" -v r90="$(pctl 0.90 "$h_reuse")" \
        -v t50="$(scaled "$(pctl 0.50 "$h_build")" 0.01 %.2f)" -v t90="$(scaled "$(pctl 0.90 "$h_build")" 0.01 %.2f)" \
        -v nerr="$(tr ' ' '\n' <<< "$errs" | awk -F: '{ s += $2 } END { print s + 0 }')" \
        -v pu="$(kv proc_user_s "$s")" -v ps="$(kv proc_sys_s "$s")" -v busy="$(kv busy_s "$s")" \
        -v kind="$kind" -v attempt="$attempt" -v reason="$reason" -v flags="$flags" \
        -v win="$(kv window_s "$s")" -v irq="$(kv irq_s "$s")" -v steal="$(kv steal_s "$s")" \
        -v ruser="$ruser" -v rsys="$rsys" -v rbusy="$rbusy" -v dg="${datagrams:-}" -v completed="${completed:-}" -v cbytes="${cbytes:-}" \
        -v submits="${submits:-}" -v more="${more:-}" -v fixed="${fixed:-}" -v inflight="${inflight:-}" -v reg="${registered:-}" \
        -v fallback="${fallback:-}" -v bsm="${by_sendmsg:-}" -v mode="${mode:-}" -v nic="${nic:-}" -v drops="${drops:-}" -v bw="${bw:-}" -v pps="${pps:-}" \
        -v errs="$(tr ' ' ';' <<< "$errs")" -v nbuild="$(tr ' ' '\n' <<< "$h_build" | awk -F: '{ s += $2 } END { print s + 0 }')" 'BEGIN {
        ok = (reason == ""); gib = fb / 1073741824
        print rid, round, api, cap, policy, pool, depth, (ok ? fb : 0), wall, (ok && wall > 0 ? sprintf("%.3f", fb * 8 / wall / 1e9) : ""),
              sends, b10, b50, b90, notifs, copied, peak, waits, r50, r90, t50, t90, nerr, pu, ps, busy,
              (ok ? sprintf("%.4f", busy / gib) : ""), (ok ? sprintf("%.4f", rbusy / gib) : ""),
              kind, attempt, ok, reason, flags, (ok ? sprintf("%.4f", (pu + ps) / gib) : ""), win, irq, steal, ruser, rsys, rbusy,
              dg, completed, cbytes, submits, more, fixed, inflight, reg, fallback, bsm, mode, nic, drops, bw, pps, errs, nbuild }' >> "$csv"
    log "$rid: $(tail -1 "$csv" | awk -F, '{ printf "%s Gbit/s, submit p50 %s B, sender host %s CPU-s/GiB, build p50 %s ns/B, reuse p50 %s, %s", $10, $13, $27, $21, $19, ($31 == 1 ? "valid" : $32) }')"
}

idle_row() { # <round>: the sender host with nothing running, two seconds
    local i; i=$(on_sender sender-idle 2 "$SENDER_DEV" | grep '^IDLE ')
    echo "$1,$(kv window_s "$i"),$(kv busy_s "$i"),$(kv irq_s "$i"),$(kv steal_s "$i")" >> "$OUT/idle.csv"
}

drop_api() { # <api> <reason>
    log "$1 is off: $2"
    echo "$(date -u +%H:%M:%S) $1 off: $2" >> "$OUT/status.txt"
    [[ $1 == send_zc ]] && die "send_zc did not run as SEND_ZC from the registered slab ($2); see $OUT/logs" 3
    APIS=$(tr ' ' '\n' <<< "$APIS" | grep -v -x "$1" | tr '\n' ' ')
}

cmd_run() {
    APIS="${APIS:-sendmsg uring_copy send_zc}"; CAPS="${CAPS:-1 16 48}"; ROUNDS="${ROUNDS:-5}"
    FILE_GB="${FILE_GB:-0}"; MAX_FILE_GB="${MAX_FILE_GB:-8}"; TARGET_S="${TARGET_S:-15}"; PREFLIGHT_MB="${PREFLIGHT_MB:-1024}"
    SEED="${SEED:-$(date +%s)}"; OUT="${OUT:-$REPO/results/$(date -u +%Y-%m-%d)}"; PORT="${PORT:-10020}"; SEND_CPU="${SEND_CPU:-2}"
    RUN_TIMEOUT="${RUN_TIMEOUT:-240}"; BUDGET_MIN="${BUDGET_MIN:-0}"
    SENDER_REPO="${SENDER_REPO:-$REPO}"; SENDER_BUILD="${SENDER_BUILD:-$SENDER_REPO/build}"
    SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ControlMaster=auto -o ControlPersist=600
              -o "ControlPath=/tmp/zcx-%C" ${SSH_KEY:+-i "$SSH_KEY"})
    if [[ ${LOOPBACK:-0} == 1 ]]; then SENDER_ADDR=127.0.0.1
    else [[ -n "${SENDER:-}" ]] || die "SENDER=user@host, or LOOPBACK=1"; SENDER_ADDR="${SENDER_ADDR:-${SENDER#*@}}"; fi
    [[ -x "$EMBR" ]] || die "no embr binary in $BUILD"
    [[ -x /usr/bin/time ]] || die "/usr/bin/time is missing (package: time)"
    mkdir -p "$OUT/logs" "$OUT/hist" "$DIR"
    for f in runs.csv preflight.csv; do [[ -f "$OUT/$f" ]] || echo "$CSV_HEADER" > "$OUT/$f"; done
    [[ -f "$OUT/idle.csv" ]] || echo "round,window_s,sys_busy_s,sys_irq_s,sys_steal_s" > "$OUT/idle.csv"
    SEQ=$(( $(cat "$OUT/runs.csv" "$OUT/preflight.csv" | wc -l) - 2 ))
    local started; started=$(date +%s)

    local check; check=$(on_sender sender-check) || die "sender check failed: $check"
    [[ "$(kv build_id "$check")" == "$(build_id)" ]] || die "the two hosts run different builds: sender $(kv build_id "$check"), receiver $(build_id)"
    SENDER_DEV=$(kv dev "$check")
    { echo "date: $(date -u +%Y-%m-%dT%H:%MZ)  seed: $SEED  apis: $APIS  caps: $CAPS  rounds: $ROUNDS  sender cpu: $SEND_CPU  build sample: 1 batch in 16"
      echo "loopback: ${LOOPBACK:-0} (1 = both ends on one host: a functional test, not a measurement)"
      on_sender env sender; cmd_env receiver; } > "$OUT/env.txt"
    log "build $(build_id), sender device $SENDER_DEV, seed $SEED, results in $OUT"
    local file pre_bytes=$(( PREFLIGHT_MB * 1048576 )) api cap policy
    file=$(on_sender sender-file zcx-preflight.bin "$PREFLIGHT_MB" | sed -n 's/^FILE //p'); [[ -n $file ]] || die "the sender could not make its file"

    if [[ ${SMOKE:-0} == 1 ]]; then # every knob combination once
        for api in $APIS; do for cap in $CAPS; do for policy in mru rr; do
            run_one "$OUT/preflight.csv" smoke 0 "$api" "$cap" "$policy" 1 "$file" "$pre_bytes"
        done; done; done
        log "smoke: $(awk -F, 'NR > 1 { n++; v += $31 } END { printf "%d combinations, %d valid", n, v }' "$OUT/preflight.csv")"
        return
    fi

    # pre-flight: SEND_ZC at every cap (is it zero-copy here, does the cap change what is sent), then the
    # other paths at the smallest and largest cap and the control combination (are they the paths asked for)
    for cap in $CAPS; do
        run_one "$OUT/preflight.csv" preflight 0 send_zc "$cap" mru 1 "$file" "$pre_bytes"
        [[ $RUN_VERDICT == ok ]] || run_one "$OUT/preflight.csv" preflight 0 send_zc "$cap" mru 2 "$file" "$pre_bytes"
        [[ $RUN_VERDICT == ok ]] || drop_api send_zc "pre-flight at cap $cap: $RUN_VERDICT"
    done
    local low high; low=$(tr ' ' '\n' <<< "$CAPS" | sort -n | head -1); high=$(tr ' ' '\n' <<< "$CAPS" | sort -n | tail -1)
    local verdict; verdict=$(awk -F, -v low="$low" -v high="$high" 'NR > 1 && $3 == "send_zc" && $31 == 1 {
            notifs += $15; copied += $16; if ($4 == low) a = $13; if ($4 == high) b = $13 }
        END { if (notifs == 0) print "no SEND_ZC notification was counted";
              else if (copied > notifs / 2) printf "the kernel copied %d of %d SEND_ZC sends\n", copied, notifs;
              else if (b < 2 * a) printf "submissions do not grow with the cap: median %d B at cap %d, %d B at cap %d\n", a, low, b, high;
              else print "ok" }' "$OUT/preflight.csv")
    echo "$(date -u +%H:%M:%S) pre-flight, SEND_ZC: $(awk -F, 'NR > 1 && $3 == "send_zc" && $31 == 1 { printf "cap %s: %s of %s copied, submit p10/p50/p90 %s/%s/%s B, %s Gbit/s; ", $4, $16, $15, $12, $13, $14, $10 }' "$OUT/preflight.csv")" >> "$OUT/status.txt"
    if [[ $verdict != ok && ${LOOPBACK:-0} == 1 ]]; then log "pre-flight verdict on loopback (expected there, not a stop): $verdict"
    elif [[ $verdict != ok ]]; then die "pre-flight: $verdict; the 50 runs are not started" 2; fi
    for api in $APIS; do
        [[ $api == send_zc ]] && continue
        for cap in $low $high; do
            run_one "$OUT/preflight.csv" preflight 0 "$api" "$cap" mru 1 "$file" "$pre_bytes"
            [[ $RUN_VERDICT == ok ]] || run_one "$OUT/preflight.csv" preflight 0 "$api" "$cap" mru 2 "$file" "$pre_bytes"
            [[ $RUN_VERDICT == ok ]] || { drop_api "$api" "pre-flight at cap $cap: $RUN_VERDICT"; break; }
        done
    done
    local control=1
    if [[ " $APIS " == *" uring_copy "* ]]; then
        run_one "$OUT/preflight.csv" preflight 0 uring_copy 16 rr 1 "$file" "$pre_bytes"
        [[ $RUN_VERDICT == ok ]] || { control=0; echo "$(date -u +%H:%M:%S) control off: $RUN_VERDICT" >> "$OUT/status.txt"; }
    else control=0; fi

    # the transfer of the matrix: the same in every run, long enough for the fastest path
    if (( FILE_GB == 0 )); then
        FILE_GB=$(awk -F, -v t="$TARGET_S" -v max="$MAX_FILE_GB" 'NR > 1 && $31 == 1 && $10 > best { best = $10 }
            END { g = int(best * 1e9 / 8 * t / 1073741824) + 1; print (g > max ? max : (g < 1 ? 1 : g)) }' "$OUT/preflight.csv")
    fi
    file=$(on_sender sender-file "zcx-${FILE_GB}g.bin" $(( FILE_GB * 1024 )) | sed -n 's/^FILE //p'); [[ -n $file ]] || die "the sender could not make the $FILE_GB GiB file"
    local file_bytes=$(( FILE_GB * 1073741824 ))
    echo "$(date -u +%H:%M:%S) pre-flight passed; apis on: $APIS; control: $control; file: $FILE_GB GiB" >> "$OUT/status.txt"
    log "matrix: file $FILE_GB GiB, apis $APIS, control $control"

    local round round_s=0 rounds_done=0
    for (( round = 1; round <= ROUNDS; round++ )); do
        if (( BUDGET_MIN > 0 && rounds_done > 0 )); then
            local need=$(( round_s / rounds_done )) left=$(( started + BUDGET_MIN * 60 - $(date +%s) ))
            if (( need > left )); then
                echo "$(date -u +%H:%M:%S) time box: round $round needs about ${need}s, ${left}s left; stopped after $rounds_done rounds" >> "$OUT/status.txt"
                break
            fi
        fi
        local t0 list again=""; t0=$(date +%s)
        idle_row "$round"
        list=$( { for api in $APIS; do for cap in $CAPS; do echo "$api $cap mru"; done; done
                  (( control == 1 )) && echo "uring_copy 16 rr"; } | shuffled $(( SEED + round )) )
        while read -r api cap policy; do
            [[ " $APIS " == *" $api "* ]] || continue
            run_one "$OUT/runs.csv" run "$round" "$api" "$cap" "$policy" 1 "$file" "$file_bytes"
            case $RUN_VERDICT in
                run:*) again+="$api $cap $policy"$'\n' ;;
                path:*) drop_api "$api" "round $round cap $cap: $RUN_VERDICT" ;;
            esac
        done <<< "$list"
        while read -r api cap policy; do # a run that failed for a run reason is repeated once
            [[ -n $api && " $APIS " == *" $api "* ]] || continue
            run_one "$OUT/runs.csv" run "$round" "$api" "$cap" "$policy" 2 "$file" "$file_bytes"
        done <<< "$again"
        round_s=$(( round_s + $(date +%s) - t0 )); rounds_done=$(( rounds_done + 1 ))
        echo "$(date -u +%H:%M:%S) round $round done" >> "$OUT/status.txt"
    done
    # the extra set, after the 50 runs so that it cannot disturb them
    local extra_rounds=${EXTRA_ROUNDS:-5} slots
    local extra_specs=${EXTRA_SPECS:-"sendmsg 48 mru 8;uring_copy 48 mru 8;send_zc 48 mru 8;sendmsg 16 rr -;sendmsg 16 rr 64"}
    if (( extra_rounds > 0 )); then
        echo "$CSV_HEADER" > "$OUT/extra.csv"
        for (( round = 1; round <= extra_rounds; round++ )); do
            if (( BUDGET_MIN > 0 && rounds_done > 0 && started + BUDGET_MIN * 60 - $(date +%s) < round_s / rounds_done / 2 )); then
                echo "$(date -u +%H:%M:%S) time box: extra set stopped before round $round" >> "$OUT/status.txt"; break
            fi
            while read -r api cap policy slots; do
                [[ -n $api && " $APIS " == *" $api "* ]] || continue
                RUN_SLOTS=$slots
                run_one "$OUT/extra.csv" extra "$round" "$api" "$cap" "$policy" 1 "$file" "$file_bytes"
            done <<< "$(tr ';' '\n' <<< "$extra_specs" | shuffled $(( SEED + 100 + round )))"
            echo "$(date -u +%H:%M:%S) extra round $round done" >> "$OUT/status.txt"
        done
        echo "$(date -u +%H:%M:%S) extra set: $(awk -F, 'NR > 1 { n++; v += $31 } END { printf "%d runs, %d valid", n, v }' "$OUT/extra.csv")" >> "$OUT/status.txt"
    fi
    RUN_SLOTS=-
    { echo "# after the matrix"; echo "sender $(on_sender softirq)"; echo "receiver $(cmd_softirq)"; } >> "$OUT/env.txt"
    log "done: $(awk -F, 'NR > 1 { n++; v += $31 } END { printf "%d runs, %d valid", n, v }' "$OUT/runs.csv"); apis on: $APIS"
    echo "$(date -u +%H:%M:%S) finished: $(awk -F, 'NR > 1 { n++; v += $31 } END { printf "%d runs, %d valid", n, v }' "$OUT/runs.csv")" >> "$OUT/status.txt"
}

case "${1:-run}" in
    run) cmd_run ;;
    sender-check) cmd_sender_check ;;
    sender-file) shift; cmd_sender_file "$@" ;;
    sender-idle) shift; cmd_sender_idle "$@" ;;
    sender-run) shift; cmd_sender_run "$@" ;;
    env) shift; cmd_env "$@" ;;
    softirq) cmd_softirq ;;
    *) die "unknown command: $1" ;;
esac
