#!/usr/bin/env bash
# zc_crossover.sh — io_uring SEND_ZC against a copying send inside embr's QUIC sender.
# One CSV row per transfer. Run it on the receiver; it starts every push on the sender over ssh.
#
#   SENDER=user@host SSH_KEY=~/.ssh/key bash bench/zc_crossover.sh    probes, then the matrix
#   LOOPBACK=1 FILE_GB=1 REPS=1 bash bench/zc_crossover.sh            both ends here: a functional test, not a measurement
#
# Variants, the sender's EMBR_QUIC_EGRESS:
#   A  sendmsg      sendmsg(2)
#   B  uring-copy   io_uring SEND from the same slab and ring as D; the kernel copies
#   D  zc           io_uring SEND_ZC from the registered slab
# Cap: EMBR_QUIC_GSO_SEGS on the sender, the most packets one send carries. What a send really carried
# is measured: bytes_per_send = bytes the kernel accepted / sends it accepted.
#
# Order: caps shuffled within a repetition; the variants of one cap run next to each other, shuffled.
# A run that fails for a run reason (timeout, lost connection) gets its cap group repeated once.
# A run on the wrong path stops that variant: without B the matrix goes on with A and D, without D it ends.
#
# The measured window on the sender starts when the push is listening (its file is hashed by then) and
# ends when the push has exited, which is after its ring is drained. The pull is started at once on READY.
#
# Writes $OUT/runs.csv (probes, idle baselines and failed runs included), $OUT/env.txt (both hosts),
# $OUT/logs/ (each run's push and pull stderr and the sender's counters). Addresses are not written.
#
# Knobs: SENDER SSH_KEY SENDER_REPO SENDER_BUILD BUILD VARIANTS CAPS REPS FILE_GB PROBE_MB SEED OUT
#        PORT SEND_CPU RUN_TIMEOUT BUDGET_MIN (stop starting repetitions that would end after it) DIR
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
die() { log "FATAL: $*"; exit "${2:-1}"; }

# ── sender side (also run locally with LOOPBACK=1) ──────────────────────────────────────────

build_id() { # the deployed archive's checksum, or the commit
    if [[ -f "$REPO/BUILD_ID" ]]; then cat "$REPO/BUILD_ID"; return; fi
    local id; id=$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo unknown)
    [[ -n "$(git -C "$REPO" status --porcelain -- src bench CMakeLists.txt 2>/dev/null)" ]] && id+="-dirty"
    echo "$id"
}

sender_dev() { # the device that carries packets to whoever is on the other end of this ssh session
    if [[ -n "${SSH_CLIENT:-}" ]]; then ip -o route get "${SSH_CLIENT%% *}" | sed -n 's/.* dev \([^ ]*\).*/\1/p'
    else echo lo; fi
}

# counters of one moment: "time busy irq steal proc_user proc_sys nic_bytes nic_packets qdisc_drops ena_bw_out ena_pps"
# CPU fields in clock ticks. /proc/stat is read last at the start of a window and first at its end,
# so the cost of taking the other counters stays outside the window.
snap() { # <dev> <pid or -> <start|end>
    local dev=$1 pid=$2 edge=$3 cpu="" proc="0 0" now
    read_cpu() {
        now=$(date +%s.%N)
        cpu=$(awk 'NR == 1 { print $2 + $3 + $4 + $7 + $8, $7 + $8, $9; exit }' /proc/stat)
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
    echo "CHECK build_id=$(build_id) dev=$(sender_dev) cpus=$(nproc)"
}

cmd_sender_prepare() { # <file GiB> <probe MiB>: the two source files, on tmpfs
    mkdir -p "$DIR"
    local f="$DIR/zcx-$1g.bin" p="$DIR/zcx-probe.bin"
    [[ -f "$f" && $(stat -c %s "$f") -eq $(( $1 * 1073741824 )) ]] || head -c $(( $1 * 1073741824 )) /dev/urandom > "$f"
    [[ -f "$p" && $(stat -c %s "$p") -eq $(( $2 * 1048576 )) ]] || head -c $(( $2 * 1048576 )) /dev/urandom > "$p"
    echo "FILES $f $p"
}

cmd_sender_idle() { # <seconds> <dev>: the host with no transfer running
    local a b; a=$(snap "$2" - start); sleep "$1"; b=$(snap "$2" - end)
    echo "IDLE $(snap_delta "$a" "$b")"
}

cmd_sender_run() { # <variant> <cap> <file> <port> <cpu> <timeout s> <dev>: one push; prints READY, then SENDER and EGRESS
    local variant=$1 cap=$2 file=$3 port=$4 cpu=$5 timeout=$6 dev=$7 mode
    case $variant in A) mode=sendmsg ;; B) mode=uring-copy ;; D) mode=zc ;; *) echo "SENDER exit=64 reason=unknown-variant"; return 64 ;; esac
    local tmp; tmp=$(mktemp -d)
    taskset -c "$cpu" /usr/bin/time -f '%U %S' -o "$tmp/time" \
        env EMBR_QUIC_STATS=1 EMBR_QUIC_EGRESS="$mode" EMBR_QUIC_GSO_SEGS="$cap" \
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
    ( sleep "$timeout"; kill "${pid:-$timer}" 2> /dev/null ) & local watchdog=$!
    local start end rc
    start=$(snap "$dev" "${pid:--}" start)
    echo READY
    wait "$timer"; rc=$?
    end=$(snap "$dev" - end)
    kill "$watchdog" 2> /dev/null; wait "$watchdog" 2> /dev/null
    # the push's CPU inside the window: its total at exit less what it had spent when it began to listen
    local total; total=$(tail -1 "$tmp/time" 2> /dev/null)
    local proc; proc=$(awk -v tick="$TICK" -v total="$total" -v ready="$(awk '{ print $5, $6 }' <<< "$start")" 'BEGIN {
        split(total, t, " "); split(ready, r, " "); printf "proc_user_s=%.2f proc_sys_s=%.2f", t[1] - r[1] / tick, t[2] - r[2] / tick }')
    echo "SENDER exit=$rc $(snap_delta "$start" "$end") $proc"
    echo "EGRESS $(grep -a '^\[quic-egress\]' "$tmp/err" | tail -1)"
    cat "$tmp/err" >&2
    rm -rf "$tmp"
}

cmd_env() { # <role>: this host, with no address in it
    local dev=${2:-$(sender_dev)} token type=not-ec2 zone=""
    token=$(curl -s -m 1 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token 2> /dev/null || true)
    if [[ -n $token ]]; then
        type=$(curl -s -m 1 -H "X-aws-ec2-metadata-token: $token" http://169.254.169.254/latest/meta-data/instance-type 2> /dev/null)
        zone=$(curl -s -m 1 -H "X-aws-ec2-metadata-token: $token" http://169.254.169.254/latest/meta-data/placement/availability-zone 2> /dev/null)
    fi
    echo "# $1"
    echo "build_id: $(build_id)"
    echo "embr_sha256: $(sha256sum "$EMBR" 2> /dev/null | cut -d' ' -f1)"
    echo "kernel: $(uname -r)"
    echo "distribution: $(. /etc/os-release 2> /dev/null; echo "${PRETTY_NAME:-unknown}")"
    echo "cpu: $(sed -n 's/^model name[^:]*: //p' /proc/cpuinfo | head -1)"
    echo "cpus: $(nproc) ($(lscpu 2> /dev/null | sed -n 's/^Thread(s) per core: *//p') threads per core, $(lscpu 2> /dev/null | sed -n 's/^Core(s) per socket: *//p') cores)"
    echo "instance: $type $zone"
    echo "memlock: $(ulimit -l) KiB"
    echo "optmem_max: $(sysctl -n net.core.optmem_max 2> /dev/null)  wmem_max: $(sysctl -n net.core.wmem_max 2> /dev/null)  rmem_max: $(sysctl -n net.core.rmem_max 2> /dev/null)"
    echo "liburing: $(pkg-config --modversion liburing 2> /dev/null || echo unknown)"
    echo "compiler: $(sed -n 's/^CMAKE_CXX_COMPILER:[A-Z]*=//p' "$BUILD/CMakeCache.txt" 2> /dev/null | xargs -r -I{} sh -c '{} --version | head -1')"
    echo "build_type: $(sed -n 's/^CMAKE_BUILD_TYPE:[A-Z]*=//p' "$BUILD/CMakeCache.txt" 2> /dev/null)  flags: $(sed -n 's/^CMAKE_CXX_FLAGS:[A-Z]*=//p' "$BUILD/CMakeCache.txt" 2> /dev/null) $(sed -n 's/^CMAKE_CXX_FLAGS_RELEASE:[A-Z]*=//p' "$BUILD/CMakeCache.txt" 2> /dev/null)"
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
    if [[ ${LOOPBACK:-0} == 1 ]]; then BUILD="$BUILD" DIR="$DIR" bash "$SELF" "$@"
    else ssh "${SSH_OPTS[@]}" "$SENDER" "BUILD='$SENDER_BUILD' DIR='$DIR' bash '$SENDER_REPO/bench/zc_crossover.sh' $*"; fi
}

kv() { sed -n "s/.*[ ]$1=\([^ ]*\).*/\1/p" <<< " $2" | head -1; } # kv <key> <line>

shuffled() { # <seed>: stdin lines in an order fixed by the seed
    awk -v seed="$1" 'BEGIN { srand(seed) } { a[NR] = $0 }
        END { for (i = NR; i > 1; i--) { j = int(rand() * i) + 1; t = a[i]; a[i] = a[j]; a[j] = t } for (i = 1; i <= NR; i++) print a[i] }'
}

CSV_HEADER="run_id,kind,rep,variant,attempt,seg_size,segs_per_send,bytes_per_send,file_bytes,duration_s,sender_window_s,bytes_sent,datagrams,sends,completed,send_errors,fallback,zc_notifs,zc_more,zc_copied,zc_fixed,zc_waits,zc_inflight,by_sendmsg,registered,mode,nic_tx_bytes,nic_tx_packets,qdisc_drops,ena_bw_out_exceeded,ena_pps_exceeded,proc_user_s,proc_sys_s,sys_busy_s,sys_irq_s,sys_steal_s,throughput_gbps,proc_cpu_s_per_gib,sys_cpu_s_per_gib,valid,invalid_reason,env_flags"

# sets RUN_VERDICT: ok | run:<reason> (worth one repeat) | path:<reason> (the variant is not what was asked for)
run_one() { # <kind> <rep> <variant> <cap> <attempt> <file> <file bytes>
    local kind=$1 rep=$2 variant=$3 cap=$4 attempt=$5 file=$6 file_bytes=$7
    SEQ=$(( SEQ + 1 ))
    local rid; rid=$(printf '%03d-%s-r%s-c%s-%s-a%s' "$SEQ" "$kind" "$rep" "$cap" "$variant" "$attempt")
    local l="$OUT/logs/$rid" out="$DIR/out.bin"
    rm -f "$out" "$DIR/.out.bin.embr.partial"
    on_sender sender-run "$variant" "$cap" "$file" "$PORT" "$SEND_CPU" "$RUN_TIMEOUT" "$SENDER_DEV" > "$l.sender" 2> "$l.push.err" &
    local job=$! tries=0 pull_rc=125 wall=0
    until grep -q '^READY' "$l.sender" 2> /dev/null; do
        if ! kill -0 "$job" 2> /dev/null || (( ++tries > 9000 )); then break; fi
        sleep 0.02
    done
    if grep -q '^READY' "$l.sender" 2> /dev/null; then
        EMBR_QUIC_STATS=1 /usr/bin/time -f '%e' -o "$l.pull.time" timeout "$RUN_TIMEOUT" \
            "$EMBR" pull "$SENDER_ADDR" --port "$PORT" --transport quic --out "$out" > /dev/null 2> "$l.pull.err"
        pull_rc=$?
        wall=$(tail -1 "$l.pull.time")
    fi
    wait "$job" 2> /dev/null
    rm -f "$out" "$DIR/.out.bin.embr.partial"
    [[ ${LOOPBACK:-0} == 1 ]] || sed -i "s/${SENDER_ADDR//./\\.}/SENDER/g" "$l.sender" "$l.push.err" "$l.pull.err" 2> /dev/null

    local s e; s=$(grep -a '^SENDER ' "$l.sender" | tail -1); e=$(grep -a '^EGRESS ' "$l.sender" | tail -1)
    local mode sends completed cbytes datagrams bytes notifs more copied fixed waits inflight by_sendmsg registered fallback
    mode=$(kv mode "$e"); sends=$(kv sends "$e"); completed=$(kv completed "$e"); cbytes=$(kv completed_bytes "$e")
    datagrams=$(kv datagrams "$e"); bytes=$(kv bytes "$e"); notifs=$(kv notifs "$e"); more=$(kv more "$e")
    copied=$(kv copied "$e"); fixed=$(kv fixed "$e"); waits=$(kv waits "$e"); inflight=$(kv inflight "$e")
    by_sendmsg=$(kv by_sendmsg "$e"); registered=$(kv registered "$e"); fallback=$(kv fallback "$e")

    local want reason="" flags=""
    case $variant in A) want=sendmsg ;; B) want=uring-copy ;; D) want=zc ;; esac
    if [[ $pull_rc -ne 0 ]]; then
        if grep -q -i -E 'hash|mismatch' "$l.pull.err" 2> /dev/null; then reason="path:hash-mismatch"
        elif [[ $pull_rc -eq 124 ]]; then reason="run:pull-timeout"
        elif [[ $pull_rc -eq 125 ]]; then reason="run:sender-not-ready"
        else reason="run:pull-exit-$pull_rc"; fi
    elif [[ $(kv exit "$s") != 0 ]]; then reason="run:push-exit-$(kv exit "$s")"
    elif [[ -z $mode ]]; then reason="run:no-egress-line"
    elif [[ $mode != "$want" ]]; then reason="path:ran-as-$mode"
    elif [[ $variant != A && ( ${by_sendmsg:-1} != 0 || ${fallback:-1} != 0 ) ]]; then reason="path:sendmsg-${by_sendmsg}-fallback-${fallback}"
    elif [[ $variant == B && ( ${notifs:-1} != 0 || ${more:-1} != 0 ) ]]; then reason="path:copying-send-got-notifs"
    elif [[ $variant == D && ${registered:-0} != 1 ]]; then reason="path:slab-not-registered"
    elif [[ $variant == D && ${fixed:-0} != "$sends" ]]; then reason="path:fixed-${fixed}-of-${sends}"
    elif [[ $variant == D && ( ${more:-0} != "${notifs:-1}" || ${inflight:-1} != 0 ) ]]; then reason="path:not-drained-more-${more}-notifs-${notifs}-inflight-${inflight}"
    fi
    RUN_VERDICT=${reason:-ok}

    local nic drops bw pps busy
    nic=$(kv nic_tx_bytes "$s"); drops=$(kv qdisc_drops "$s"); bw=$(kv ena_bw_out "$s"); pps=$(kv ena_pps "$s"); busy=$(kv busy_s "$s")
    [[ -n $bw && $bw != NA && $bw != 0 ]] && flags+="ena-bw-out;"
    [[ -n $pps && $pps != NA && $pps != 0 ]] && flags+="ena-pps;"
    [[ -n $drops && $drops != NA && $drops != 0 ]] && flags+="qdisc-drops;"
    [[ -n $nic && -n $cbytes ]] && (( nic < cbytes )) && flags+="nic-counted-less-than-sent;"
    awk -v st="$(kv steal_s "$s")" -v w="$(kv window_s "$s")" 'BEGIN { exit !(w > 0 && st / w > 0.01) }' && flags+="steal-over-1pct;"

    awk -v OFS=, -v rid="$rid" -v kind="$kind" -v rep="$rep" -v variant="$variant" -v attempt="$attempt" -v cap="$cap" \
        -v fb="$file_bytes" -v wall="$wall" -v win="$(kv window_s "$s")" -v cbytes="${cbytes:-0}" -v dg="${datagrams:-0}" -v pb="${bytes:-0}" \
        -v sends="${sends:-0}" -v completed="${completed:-0}" -v fallback="${fallback:-}" -v notifs="${notifs:-}" -v more="${more:-}" \
        -v copied="${copied:-}" -v fixed="${fixed:-}" -v waits="${waits:-}" -v inflight="${inflight:-}" -v bsm="${by_sendmsg:-}" \
        -v reg="${registered:-}" -v mode="${mode:-}" -v nic="${nic:-}" -v nicp="$(kv nic_tx_packets "$s")" -v drops="${drops:-}" \
        -v bw="${bw:-}" -v pps="${pps:-}" -v pu="$(kv proc_user_s "$s")" -v ps="$(kv proc_sys_s "$s")" -v busy="${busy:-}" \
        -v irq="$(kv irq_s "$s")" -v steal="$(kv steal_s "$s")" -v reason="$reason" -v flags="$flags" 'BEGIN {
        ok = (reason == ""); gib = fb / 1073741824
        print rid, kind, rep, variant, attempt, (dg > 0 ? sprintf("%.0f", pb / dg) : ""), cap,
              (completed > 0 ? sprintf("%.0f", cbytes / completed) : ""), fb, wall, win, cbytes, dg, sends, completed,
              sends - completed, fallback, notifs, more, copied, fixed, waits, inflight, bsm, reg, mode, nic, nicp, drops, bw, pps,
              pu, ps, busy, irq, steal, (ok && wall > 0 ? sprintf("%.3f", fb * 8 / wall / 1e9) : ""),
              (ok ? sprintf("%.4f", (pu + ps) / gib) : ""), (ok ? sprintf("%.4f", busy / gib) : ""), ok, reason, flags }' >> "$OUT/runs.csv"
    log "$rid: $(tail -1 "$OUT/runs.csv" | awk -F, '{ printf "%s Gbit/s, %s B/send, host %s CPU-s/GiB, %s", $37, $8, $39, ($40 == 1 ? "valid" : $41) }')"
}

idle_row() { # <rep>: the sender host with nothing running, two seconds
    local i; i=$(on_sender sender-idle 2 "$SENDER_DEV" | grep '^IDLE ')
    SEQ=$(( SEQ + 1 ))
    printf '%03d-idle-r%s,idle,%s,-,1,,,,0,,%s,,,,,,,,,,,,,,,,%s,%s,%s,%s,%s,,,%s,%s,%s,,,,1,,\n' "$SEQ" "$1" "$1" "$(kv window_s "$i")" \
        "$(kv nic_tx_bytes "$i")" "$(kv nic_tx_packets "$i")" "$(kv qdisc_drops "$i")" "$(kv ena_bw_out "$i")" "$(kv ena_pps "$i")" \
        "$(kv busy_s "$i")" "$(kv irq_s "$i")" "$(kv steal_s "$i")" >> "$OUT/runs.csv"
}

drop_variant() { # <variant> <reason>: the comparison that needs it stops
    log "variant $1 is off: $2"
    echo "$(date -u +%H:%M:%S) variant $1 off: $2" >> "$OUT/status.txt"
    [[ $1 == D ]] && die "D did not run as SEND_ZC from the registered slab ($2): nothing to compare; see $OUT/logs" 3
    ENABLED=$(tr ' ' '\n' <<< "$ENABLED" | grep -v -x "$1" | tr '\n' ' ')
}

cmd_run() {
    VARIANTS="${VARIANTS:-A B D}"; CAPS="${CAPS:-1 4 16 48}"; REPS="${REPS:-5}"
    FILE_GB="${FILE_GB:-2}"; PROBE_MB="${PROBE_MB:-256}"; SEED="${SEED:-$(date +%s)}"
    OUT="${OUT:-$REPO/results/$(date -u +%Y-%m-%d)}"; PORT="${PORT:-10020}"; SEND_CPU="${SEND_CPU:-2}"
    RUN_TIMEOUT="${RUN_TIMEOUT:-120}"; BUDGET_MIN="${BUDGET_MIN:-0}"
    SENDER_REPO="${SENDER_REPO:-$REPO}"; SENDER_BUILD="${SENDER_BUILD:-$SENDER_REPO/build}"
    SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ControlMaster=auto -o ControlPersist=600
              -o "ControlPath=/tmp/zcx-%C" ${SSH_KEY:+-i "$SSH_KEY"})
    if [[ ${LOOPBACK:-0} == 1 ]]; then SENDER_ADDR=127.0.0.1
    else [[ -n "${SENDER:-}" ]] || die "SENDER=user@host, or LOOPBACK=1"; SENDER_ADDR="${SENDER_ADDR:-${SENDER#*@}}"; fi
    [[ -x "$EMBR" ]] || die "no embr binary in $BUILD"
    [[ -x /usr/bin/time ]] || die "/usr/bin/time is missing (package: time)"
    mkdir -p "$OUT/logs" "$DIR"
    [[ -f "$OUT/runs.csv" ]] || echo "$CSV_HEADER" > "$OUT/runs.csv"
    SEQ=$(( $(wc -l < "$OUT/runs.csv") - 1 )); ENABLED="$VARIANTS"
    local started; started=$(date +%s)

    local check; check=$(on_sender sender-check) || die "sender check failed: $check"
    [[ "$(kv build_id "$check")" == "$(build_id)" ]] || die "the two hosts run different builds: sender $(kv build_id "$check"), receiver $(build_id)"
    SENDER_DEV=$(kv dev "$check")
    { echo "date: $(date -u +%Y-%m-%dT%H:%MZ)  seed: $SEED  variants: $VARIANTS  caps: $CAPS  repetitions: $REPS  file: $FILE_GB GiB  sender cpu: $SEND_CPU"
      echo "loopback: ${LOOPBACK:-0} (1 = both ends on one host: a functional test, not a measurement)"
      on_sender env sender; cmd_env receiver; } > "$OUT/env.txt"
    local files file probe; files=$(on_sender sender-prepare "$FILE_GB" "$PROBE_MB") || die "sender could not make its files"
    read -r _ file probe <<< "$files"
    local file_bytes=$(( FILE_GB * 1073741824 )) probe_bytes=$(( PROBE_MB * 1048576 ))
    log "build $(build_id), sender device $SENDER_DEV, seed $SEED, results in $OUT"

    # probes: every variant with one packet per send and with the largest cap, on a small file
    local low high cap variant; low=$(tr ' ' '\n' <<< "$CAPS" | sort -n | head -1); high=$(tr ' ' '\n' <<< "$CAPS" | sort -n | tail -1)
    for cap in $low $high; do
        for variant in $ENABLED; do
            run_one probe 0 "$variant" "$cap" 1 "$probe" "$probe_bytes"
            [[ $RUN_VERDICT == ok ]] || { run_one probe 0 "$variant" "$cap" 2 "$probe" "$probe_bytes"; }
            [[ $RUN_VERDICT == ok ]] || { drop_variant "$variant" "probe at cap $cap: $RUN_VERDICT"; continue; }
            local per; per=$(tail -1 "$OUT/runs.csv" | awk -F, '{ printf "%.1f", $13 / $14 }')
            if (( high > 1 )) && [[ $cap == "$high" ]] && awk -v p="$per" 'BEGIN { exit !(p < 1.5) }'; then
                die "probe: cap $high gave $per packets per send for $variant; GSO or the ACK clock is limiting, look before measuring" 2
            fi
        done
    done
    [[ " $ENABLED " == *" D "* && $(wc -w <<< "$ENABLED") -ge 2 ]] || die "nothing left to compare D with (variants on: $ENABLED)" 2
    echo "$(date -u +%H:%M:%S) probes passed, variants on: $ENABLED" >> "$OUT/status.txt"

    local rep group_s=0 groups=0 n_caps; n_caps=$(wc -w <<< "$CAPS")
    for (( rep = 1; rep <= REPS; rep++ )); do
        if (( BUDGET_MIN > 0 && groups > 0 )); then
            local need=$(( group_s / groups * n_caps )) left=$(( started + BUDGET_MIN * 60 - $(date +%s) ))
            if (( need > left )); then
                log "time box: repetition $rep needs about ${need}s, ${left}s left; stopping after $(( rep - 1 )) whole repetitions"
                echo "$(date -u +%H:%M:%S) time box reached before repetition $rep" >> "$OUT/status.txt"; break
            fi
        fi
        idle_row "$rep"
        for cap in $(tr ' ' '\n' <<< "$CAPS" | shuffled $(( SEED + rep ))); do
            local t0 attempt again; t0=$(date +%s)
            for attempt in 1 2; do
                again=0
                for variant in $(tr ' ' '\n' <<< "$ENABLED" | shuffled $(( SEED + rep * 1000 + cap * 10 + attempt ))); do
                    run_one run "$rep" "$variant" "$cap" "$attempt" "$file" "$file_bytes"
                    case $RUN_VERDICT in
                        ok) ;;
                        run:*) again=1 ;;
                        path:*) drop_variant "$variant" "repetition $rep cap $cap: $RUN_VERDICT" ;;
                    esac
                done
                (( again == 1 )) || break
                (( attempt == 1 )) && log "repetition $rep cap $cap: a run failed, the group runs once more"
            done
            group_s=$(( group_s + $(date +%s) - t0 )); groups=$(( groups + 1 ))
        done
        echo "$(date -u +%H:%M:%S) repetition $rep done" >> "$OUT/status.txt"
    done
    { echo "# after the matrix"; echo "sender $(on_sender softirq)"; echo "receiver $(cmd_softirq)"; } >> "$OUT/env.txt"
    log "done: $(awk -F, 'NR > 1 && $2 == "run" { n++; v += $40 } END { printf "%d runs, %d valid", n, v }' "$OUT/runs.csv"); variants on: $ENABLED"
}

case "${1:-run}" in
    run) cmd_run ;;
    sender-check) cmd_sender_check ;;
    sender-prepare) shift; cmd_sender_prepare "$@" ;;
    sender-idle) shift; cmd_sender_idle "$@" ;;
    sender-run) shift; cmd_sender_run "$@" ;;
    env) shift; cmd_env "$@" ;;
    softirq) cmd_softirq ;;
    *) die "unknown command: $1" ;;
esac
