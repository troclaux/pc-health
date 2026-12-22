#!/usr/bin/env bash
# PC health check for Linux. Read-only: it changes nothing except writing a report file.
#
#   sudo bash pc-health-linux.sh              full check (recommended)
#   bash pc-health-linux.sh                   works too, but skips checks that need root
#
# Usually takes under a minute; checks are cut off after about 3 minutes in total.
# Needs nothing installed. If smartmontools is already there, it is used too.
#
# Options:
#   --days N         how many days of logs to inspect (default 7)
#   --offline        skip the internet tests
#   --output FILE    where to save the report (default: the folder this script is in)
#
# Exit code: 0 = nothing serious, 1 = warnings, 2 = critical problems, 64 = bad usage

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    echo "This script needs bash 4 or newer." >&2
    exit 64
fi

export LC_ALL=C
export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

days=7
time_budget=180   # seconds for the whole run
offline=0
report=""
while [ $# -gt 0 ]; do
    case "$1" in
        --days)    days="${2:-}"; shift ;;
        --output)  report="${2:-}"; [ -n "$report" ] || { echo "--output needs a file" >&2; exit 64; }; shift ;;
        --offline) offline=1 ;;
        -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $1 (try --help)" >&2; exit 64 ;;
    esac
    shift
done
[[ "$days" =~ ^[1-9][0-9]*$ ]] || { echo "--days needs a positive number" >&2; exit 64; }
report="${report:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pc-health-$(uname -n)-$(date +%Y%m%d-%H%M%S).txt}"
: > "$report" || { echo "Cannot write $report (use --output)" >&2; exit 64; }

work_dir=$(mktemp -d) || exit 64
trap 'rm -r "$work_dir"' EXIT
kernel_log="$work_dir/kernel.log"
: > "$kernel_log"

if [ -t 1 ]; then
    red=$'\e[1;31m'; yellow=$'\e[1;33m'; cyan=$'\e[1;36m'; green=$'\e[1;32m'; reset=$'\e[0m'
else
    red=""; yellow=""; cyan=""; green=""; reset=""
fi

is_root=0; [ "$(id -u)" -eq 0 ] && is_root=1
is_wsl=0; grep -qi microsoft /proc/sys/kernel/osrelease && is_wsl=1
is_container=0
{ [ -f /.dockerenv ] || [ -f /run/.containerenv ] || [ -n "${container:-}" ]; } && is_container=1
has_systemd=0; [ -d /run/systemd/system ] && has_systemd=1

# ---------------------------------------------------------------- helpers

findings=()   # severity|tag|title|evidence|advice, separated by \x1f
skipped=()
declare -A tags

# limit SECONDS COMMAND...: run a command, but never past its limit or the total time budget
limit() {
    local seconds=$1 left=$((time_budget - SECONDS)) status
    shift
    [ $left -lt $seconds ] && seconds=$left
    [ $seconds -lt 1 ] && seconds=1    # 0 would mean "no limit"
    timeout "$seconds" "$@"
    status=$?
    # A file, because this often runs in a subshell. busybox reports 143 instead of 124
    [ $status -eq 124 ] || [ $status -eq 143 ] && echo "$1: stopped after $seconds s, results may be incomplete" >> "$work_dir/timeouts"
    return $status
}

have() { command -v "$1" >/dev/null 2>&1; }

# say TEXT [COLOR]: print to the screen (coloured) and to the report (plain)
say() {
    [ -n "$progress" ] && printf '\r\e[K'
    printf '%s%s%s\n' "${2:-}" "$1" "${2:+$reset}"
    printf '%s\n' "$1" >> "$report"
    printf '%s' "$progress"
}

# The progress bar stays on the last line; say() moves it down. Only drawn on a real terminal.
progress=""
step_number=0
step_count=0
# step DESCRIPTION FUNCTION: run one check, unless the time budget is used up
step() {
    step_number=$((step_number + 1))
    if [ $SECONDS -ge $time_budget ]; then skip "$1: the $time_budget s time limit was reached"; return; fi
    if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; then
        local percent=$((100 * (step_number - 1) / step_count)) bar
        printf -v bar '%*s' $((percent / 5)) ''
        printf -v bar '%-20s' "${bar// /#}"
        printf -v progress '[%s] %3d%%  Checking %s...' "${bar// /-}" "$percent" "$1"
        printf '\r\e[K%s' "$progress"
    fi
    "$2"
}
section() { say ""; say "== $1 ==" "$cyan"; }
detail() { local line; while IFS= read -r line; do say "  $line"; done <<< "$1"; }
skip() { skipped+=("$1"); }

# finding SEVERITY TAG TITLE EVIDENCE ADVICE
finding() {
    findings+=("$1"$'\x1f'"$2"$'\x1f'"$3"$'\x1f'"$4"$'\x1f'"$5")
    tags[$2]=1
    local color="$cyan"
    [ "$1" = CRITICAL ] && color="$red"
    [ "$1" = WARNING ] && color="$yellow"
    say "  [$1] $3" "$color"
}

# ---------------------------------------------------------------- checks

check_system() {
    section "System"
    local os_name support_end uptime_days
    os_name=$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")
    support_end=$(. /etc/os-release 2>/dev/null; echo "${SUPPORT_END:-}")
    uptime_days=$(awk '{print int($1 / 86400)}' /proc/uptime)
    detail "OS:      $os_name"
    detail "Kernel:  $(uname -r) ($(uname -m))"
    detail "Machine: $(cat /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name 2>/dev/null | paste -sd' ')"
    detail "CPU:     $(awk -F': ' '/^(model name|Model)/ {print $2; exit}' /proc/cpuinfo) ($(nproc) threads)"
    detail "Uptime:  $uptime_days days"
    [ $is_wsl -eq 1 ] && detail "Running inside WSL: hardware is only visible from Windows, so run the Windows script too."
    [ $is_container -eq 1 ] && detail "Running inside a container: results describe the container, not the whole host."

    if [[ "$support_end" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && [[ "$support_end" < "$(date +%F)" ]]; then
        finding WARNING os-eol "This Linux release is out of support" "$os_name support ended $support_end" \
            "Upgrade to a supported release; you no longer get security fixes."
    fi
    if [ -f /var/run/reboot-required ]; then
        finding WARNING reboot "A reboot is pending" "/var/run/reboot-required exists" "Reboot to finish installing updates."
    elif [ $is_wsl -eq 0 ] && [ $is_container -eq 0 ] && [ -d /lib/modules ] && [ ! -d "/lib/modules/$(uname -r)" ]; then
        finding WARNING reboot "The running kernel is no longer installed" "/lib/modules/$(uname -r) is missing" \
            "Reboot. Until then, newly plugged devices may not work because their drivers cannot load."
    fi
}

read_cpu() { awk '/^cpu / {total=0; for (field=2; field<=9; field++) total+=$field; print total, $5, $6, $9}' /proc/stat; }
read_disks() { awk '{print $3, $4+$8, $7+$11, $13}' /proc/diskstats 2>/dev/null; }

check_performance() {
    section "CPU and disk activity (sampling a few seconds)"
    local cpu_before cpu_after busy iowait steal top_output top_processes load cores start_ms elapsed_ms
    read_disks > "$work_dir/disks_before"
    cpu_before=$(read_cpu)
    start_ms=$(date +%s%3N)
    top_output=$(COLUMNS=200 limit 15 top -b -n 2 -d 4 2>/dev/null)
    [ -n "$top_output" ] || sleep 4
    cpu_after=$(read_cpu)
    read_disks > "$work_dir/disks_after"
    elapsed_ms=$(( $(date +%s%3N) - start_ms ))

    read -r busy iowait steal < <(echo "$cpu_before $cpu_after" | awk '{
        total=$5-$1; if (total<=0) total=1
        printf "%d %d %d\n", 100*(total-($6-$2)-($7-$3))/total, 100*($7-$3)/total, 100*($8-$4)/total}')
    load=$(cut -d' ' -f1-3 /proc/loadavg)
    cores=$(nproc)
    detail "CPU busy ${busy}%, waiting for disk ${iowait}%, load average $load on $cores threads"

    # Second block of top = usage during the sample, not since the process started
    top_processes=$(awk '/^ *PID / {block++; next} block==2 && $1 ~ /^[0-9]+$/ && $12 != "top" && $9+0 >= 1 {
        printf "%s%% %s (pid %s)\n", $9, $12, $1; if (++shown==5) exit}' <<< "$top_output")
    [ -n "$top_processes" ] && detail "Top CPU (100% = one thread):" && detail "$top_processes"

    if [ "$busy" -ge 90 ]; then
        finding WARNING cpu "CPU is saturated (${busy}% busy)" "Top: $(head -3 <<< "$top_processes" | paste -sd, | sed 's/,/, /g')" \
            "Close or investigate the top process; if it is expected work, the CPU is the bottleneck."
    elif awk -v load_average="${load%% *}" -v cores="$cores" 'BEGIN {exit !(load_average > cores*2)}'; then
        finding WARNING load "Load average is more than twice the CPU threads" "load $load, $cores threads, CPU ${busy}% busy" \
            "List waiting processes with: ps -eo state,pid,comm | grep ^D . If some appear, check the disk or network share they use; otherwise close the busiest programs."
    fi
    [ "$iowait" -ge 25 ] && finding WARNING disk-slow "CPU spends ${iowait}% of the time waiting for the disk" "iowait ${iowait}%" \
        "Find the process doing the I/O (sudo iotop) and check disk health."
    [ "$steal" -ge 10 ] && finding WARNING steal "The hypervisor is withholding CPU (${steal}% steal)" "steal ${steal}%" \
        "The VM host is overloaded or the VM ran out of CPU credits; resize or move it."

    local disk await util
    while read -r disk await util; do
        [ -e "/sys/block/$disk" ] || continue
        detail "Disk $disk: ${await} ms per operation, ${util}% busy"
        [ "$await" -ge 100 ] && finding WARNING disk-slow "Disk $disk is responding slowly" "average ${await} ms per operation, ${util}% busy" \
            "See what is using it with: sudo iotop (if available). If nothing is, check disk health and back up. Normal is ~1 ms for an SSD and ~10-20 ms for a hard disk."
    done < <(awk -v elapsed="$elapsed_ms" 'NR==FNR {ops[$1]=$2; wait[$1]=$3; active[$1]=$4; next}
        $1 !~ /^(loop|ram|zram|dm-|sr|fd|md)/ && $2-ops[$1] >= 20 {
            printf "%s %d %d\n", $1, ($3-wait[$1])/($2-ops[$1]), 100*($4-active[$1])/elapsed}' \
        "$work_dir/disks_before" "$work_dir/disks_after")

    local stuck zombies
    stuck=$(limit 5 ps -eo state=,comm= 2>/dev/null | awk '$1 ~ /^D/ {print $2}')
    zombies=$(limit 5 ps -eo state= 2>/dev/null | grep -c '^Z')
    [ "$(grep -c . <<< "$stuck")" -ge 3 ] && finding WARNING disk-slow "Several processes are stuck waiting for I/O" \
        "$(sort <<< "$stuck" | uniq -c | sort -rn | head -5 | awk '{print $2" x"$1}' | paste -sd' ')" \
        "Run: findmnt -t nfs,nfs4,cifs . Unmount or reconnect any share whose server is down; if there is none, check disk health and back up."
    [ "$zombies" -ge 20 ] && finding INFO zombies "$zombies zombie processes" "ps shows $zombies in state Z" \
        "Harmless individually, but their parent program has a bug; restart it."
}

check_memory() {
    section "Memory"
    local total available swap_total swap_free available_percent swap_used_percent top_memory full_pressure
    read -r total available swap_total swap_free < <(awk '
        /^MemTotal:/ {total=$2} /^MemAvailable:/ {available=$2} /^SwapTotal:/ {swap=$2} /^SwapFree:/ {free=$2}
        END {print total, available, swap, free}' /proc/meminfo)
    available_percent=$((100 * available / total))
    swap_used_percent=0; [ "$swap_total" -gt 0 ] && swap_used_percent=$((100 * (swap_total - swap_free) / swap_total))
    detail "RAM $((total / 1024)) MB, available $((available / 1024)) MB (${available_percent}%); swap $((swap_total / 1024)) MB, ${swap_used_percent}% used"
    top_memory=$(limit 5 ps -eo rss=,comm= 2>/dev/null | awk '{rss=$1; $1=""; sub(/^ /, ""); sum[$0]+=rss}
        END {for (name in sum) printf "%d MB %s\n", sum[name]/1024, name}' | sort -rn | head -5)
    detail "Top memory (all processes with the same name added up):"; detail "$top_memory"

    [ "$total" -lt 3900000 ] && finding INFO small-ram "This computer has little RAM" "$((total / 1024)) MB" \
        "For desktop use, upgrade to 8 GB if the model allows it. Nothing to do on a server or for light use."

    local evidence
    evidence="${available_percent}% available, swap ${swap_used_percent}% used. Top: $(head -3 <<< "$top_memory" | paste -sd, | sed 's/,/, /g')"
    if [ "$available_percent" -lt 5 ]; then
        finding CRITICAL memory "Memory is almost exhausted" "$evidence" "Close the top program or add RAM; the system may freeze or kill programs."
    elif [ "$available_percent" -lt 12 ]; then
        finding WARNING memory "Memory is running low" "$evidence" "Close the top program or add RAM."
    elif [ "$swap_used_percent" -ge 80 ]; then
        finding INFO swap "Swap is nearly full" "$evidence" "Close or restart the top program to release memory. If it keeps happening, add RAM."
    fi

    if [ -r /proc/pressure/memory ]; then
        full_pressure=$(sed -n 's/^full .*avg60=\([0-9]*\).*/\1/p' /proc/pressure/memory 2>/dev/null)
        [ "${full_pressure:-0}" -ge 5 ] && finding WARNING memory "Programs are stalling because of memory shortage" \
            "all tasks stalled ${full_pressure}% of the last minute" "Close programs or add RAM."
    fi

    local counter errors=0
    for counter in /sys/devices/system/edac/mc/mc*/[cu]e_count; do
        [ -r "$counter" ] && errors=$((errors + $(cat "$counter")))
    done
    [ "$errors" -gt 0 ] && finding CRITICAL hardware "ECC memory errors detected" "$errors errors since boot" \
        "A RAM module is probably failing. Run memtest86+ and replace it."
}

check_disk_space() {
    section "Disk space"
    local filesystem type blocks used available percent mount free_gb full_mounts=()
    while read -r filesystem type blocks used available percent mount; do
        case "$type" in tmpfs|devtmpfs|squashfs|efivarfs|iso9660|udf|ramfs|fuse.*) continue ;; esac
        [ "$type" = overlay ] && [ "$mount" != / ] && continue
        case "$mount" in /usr/lib/wsl*|/usr/lib/modules/*|/mnt/wslg*|/init|/snap/*|/etc/*) continue ;; esac
        percent=${percent%\%}
        [[ "$percent" =~ ^[0-9]+$ ]] || continue
        free_gb=$((available / 1048576))
        detail "$mount ($type): ${percent}% used, ${free_gb} GB free"
        if [ "$percent" -ge 95 ] && [ "$free_gb" -lt 20 ]; then
            finding CRITICAL disk-full "$mount is almost full" "${percent}% used, ${free_gb} GB free" \
                "Free space now: programs, updates and logins can fail when it reaches 100%."
            full_mounts+=("$mount")
        elif [ "$percent" -ge 85 ] && [ "$free_gb" -lt 50 ]; then
            finding WARNING disk-full "$mount is getting full" "${percent}% used, ${free_gb} GB free" "Clean up or grow the disk."
            full_mounts+=("$mount")
        fi
    done < <(limit 15 df -PTk 2>/dev/null | tail -n +2)

    for mount in "${full_mounts[@]}"; do
        [[ "$mount" == /mnt/[a-z] ]] && continue    # Windows drives seen from WSL are too slow to scan
        detail "Largest folders in $mount (scan limited to 15 s):"
        detail "$(limit 15 du -xk --max-depth=2 "$mount" 2>/dev/null | sort -rn | sed -n '2,9p' | awk '{size=$1; $1=""; printf "%6.1f GB %s\n", size/1048576, $0}')"
    done

    while read -r filesystem type blocks used available percent mount; do
        percent=${percent%\%}
        [[ "$percent" =~ ^[0-9]+$ ]] && [ "$percent" -ge 90 ] || continue
        case "$type" in squashfs|iso9660|udf|9p|vfat|efivarfs|fuse.*) continue ;; esac
        case "$mount" in /proc/*|/sys/*|/snap/*) continue ;; esac
        finding CRITICAL inodes "$mount is running out of inodes" "${percent}% of inodes used" \
            "Too many small files: you get 'No space left' even with free GB. Look for huge cache, mail or session folders."
    done < <(limit 15 df -PTi 2>/dev/null | tail -n +2)

    if [ $is_container -eq 0 ]; then
        while read -r filesystem mount type used blocks; do
            case "$type" in ext[234]|xfs|btrfs) ;; *) continue ;; esac
            case "$mount" in /|/home|/var) ;; *) continue ;; esac
            [[ ",$used," == *,ro,* ]] && finding CRITICAL disk-fail "$mount is mounted read-only" "$filesystem $type $used" \
                "Back up, then run fsck from a live USB. Linux does this to protect data after filesystem errors."
        done < /proc/mounts
    fi
}

check_disk_health() {
    section "Disk health"
    local error_file count device_args device output problems
    for error_file in /sys/fs/ext4/*/errors_count; do
        [ -r "$error_file" ] || continue
        count=$(cat "$error_file")
        [ "$count" -gt 0 ] && finding CRITICAL disk-fail "Filesystem errors recorded on $(basename "$(dirname "$error_file")")" \
            "$count ext4 errors" "Back up, then run fsck on the unmounted filesystem."
    done
    if grep -Eq '\[[U_]*_[U_]*\]' /proc/mdstat 2>/dev/null; then
        finding CRITICAL disk-fail "A software RAID array is degraded" "$(grep -E '^md|\[[U_]*_' /proc/mdstat | paste -sd' ')" \
            "Replace the missing disk; another failure can lose data."
    fi
    if have zpool; then
        output=$(limit 15 zpool status -x 2>/dev/null)
        [ -n "$output" ] && ! grep -Eq 'all pools are healthy|no pools available' <<< "$output" &&
            finding CRITICAL disk-fail "A ZFS pool has problems" "$(head -5 <<< "$output" | paste -sd' ')" "Run: zpool status -v"
    fi

    if [ $is_wsl -eq 1 ] || [ $is_container -eq 1 ]; then detail "Physical disks are not visible here."; return; fi

    # Virtual machines often report their disks as spinning, so only trust this on real hardware
    if [ "$(systemd-detect-virt 2>/dev/null)" = none ] && have lsblk && have findmnt &&
        lsblk -nso TYPE,ROTA "$(findmnt -no SOURCE / | sed 's/\[.*//')" 2>/dev/null | grep -Eq 'disk +1'; then
        finding WARNING slow-hdd "The system runs from a mechanical hard disk" "the disk holding / is rotational" \
            "Moving the system to an SSD is usually the biggest speed-up for an old computer."
    fi
    if ! have smartctl; then
        # Most desktops already run udisks, which knows whether a disk predicts its failure
        output=$(have udisksctl && limit 10 udisksctl dump 2>/dev/null | grep -E '^ *(SmartFailing|SmartCriticalWarning):')
        if grep -Eq 'SmartFailing: *true|SmartCriticalWarning: *[^ ]' <<< "$output"; then
            finding CRITICAL disk-fail "A disk reports that it is failing" "$(sort -u <<< "$output" | paste -sd' ' | tr -s ' ')" \
                "Back up immediately. See which disk with: udisksctl dump"
        elif [ -n "$output" ]; then
            detail "SMART (basic check through udisks): no disk reports a failure"
        fi
        skip "Detailed disk SMART data: smartctl is not on this computer (optional)"
        return
    fi
    if [ $is_root -eq 0 ]; then skip "Disk SMART health: needs root"; return; fi

    # smartctl is worth running even when the kernel log is clean: disks often know first
    local readable=0
    while read -r device_args; do
        device=${device_args%% *}
        # shellcheck disable=SC2086  # device_args is "/dev/sda -d scsi" and must split
        output=$(limit 10 smartctl -H -A $device_args 2>/dev/null)
        grep -Eq 'overall-health|SMART Health Status' <<< "$output" || { skip "SMART for $device: not supported by the disk or its adapter"; continue; }
        readable=1
        if grep -Eq 'overall-health.*FAILED|SMART Health Status: *[^O ]' <<< "$output"; then
            finding CRITICAL disk-fail "Disk $device reports that it is failing" "SMART health check: FAILED" "Back up immediately and replace the disk."
        fi
        problems=$(awk '
            $2 ~ /^(Reallocated_Sector_Ct|Current_Pending_Sector|Offline_Uncorrectable)$/ && $10+0 > 0 {print $2 "=" $10+0}
            /^Media and Data Integrity Errors:/ {gsub(/,/, "", $NF); if ($NF+0 > 0) print "media_errors=" $NF}
            /^Critical Warning:/ && $NF != "0x00" {print "critical_warning=" $NF}
            /^Percentage Used:/ && $NF+0 >= 90 {print "wear=" $NF}' <<< "$output" | paste -sd' ')
        if [ -n "$problems" ]; then
            finding CRITICAL disk-fail "Disk $device shows damage or wear" "$problems" "Back up now and plan to replace the disk."
        else
            detail "$device: no SMART problems"
        fi
    done < <(limit 10 smartctl --scan 2>/dev/null | sed 's/ *#.*//')
    [ $readable -eq 0 ] && detail "No disk gave readable SMART data."
}

check_temperature() {
    section "Temperature and power"
    local input base value critical label chip count=0 hottest=0 reading
    for input in /sys/class/hwmon/hwmon*/temp*_input; do
        value=$(cat "$input" 2>/dev/null) || continue
        [[ "$value" =~ ^[0-9]+$ ]] || continue
        value=$((value / 1000))
        [ "$value" -ge 5 ] && [ "$value" -le 130 ] || continue    # disconnected sensors report nonsense
        base=${input%_input}
        chip=$(cat "$(dirname "$input")/name" 2>/dev/null)
        label="$chip $(cat "${base}_label" 2>/dev/null || basename "$base")"
        critical=$(cat "${base}_crit" 2>/dev/null)
        [[ "$critical" =~ ^[0-9]+$ ]] && [ "$critical" -ge 50000 ] && [ "$critical" -le 130000 ] && critical=$((critical / 1000)) || critical=100
        count=$((count + 1))
        [ "$value" -gt "$hottest" ] && { hottest=$value; reading="$label"; }
        [ "$value" -ge $((critical - 5)) ] && finding CRITICAL heat "$label is overheating" "${value} C (limit ${critical} C)" \
            "Clean fans and vents, check that fans spin, renew thermal paste."
    done
    if [ $count -gt 0 ]; then detail "$count sensors, hottest: $reading at $hottest C"
    else detail "No temperature sensors visible."; fi

    local throttle_file throttles=0
    for throttle_file in /sys/devices/system/cpu/cpu*/thermal_throttle/core_throttle_count; do
        [ -r "$throttle_file" ] && throttles=$((throttles + $(cat "$throttle_file")))
    done
    [ $throttles -ge 1000 ] && finding WARNING heat "The CPU has slowed itself down because of heat" "$throttles throttle events since boot" \
        "Improve cooling: clean fans and vents, renew thermal paste."

    local battery full design health
    for battery in /sys/class/power_supply/*; do
        [ $is_wsl -eq 0 ] && [ "$(cat "$battery/type" 2>/dev/null)" = Battery ] || continue    # WSL shows a fake battery
        [ "$(cat "$battery/scope" 2>/dev/null)" = Device ] && continue    # wireless mouse, headset...
        full=$(cat "$battery/energy_full" 2>/dev/null || cat "$battery/charge_full" 2>/dev/null)
        design=$(cat "$battery/energy_full_design" 2>/dev/null || cat "$battery/charge_full_design" 2>/dev/null)
        [ "${full:-0}" -gt 0 ] && [ "${design:-0}" -gt 0 ] || continue
        health=$((100 * full / design))
        detail "Battery $(basename "$battery"): ${health}% of original capacity, $(cat "$battery/cycle_count" 2>/dev/null || echo '?') cycles"
        [ $health -lt 60 ] && finding WARNING battery "The battery is worn out" "holds ${health}% of its original capacity" "Replace the battery."
    done

    if have nvidia-smi; then
        local gpu_line gpu_temperature
        while IFS= read -r gpu_line; do
            detail "GPU: $gpu_line"
            gpu_temperature=$(awk -F', ' '{print $2}' <<< "$gpu_line")
            [[ "$gpu_temperature" =~ ^[0-9]+$ ]] && [ "$gpu_temperature" -ge 88 ] &&
                finding WARNING heat "The GPU is very hot" "$gpu_temperature C" "Clean the GPU fans and improve case airflow."
        done < <(limit 15 nvidia-smi --query-gpu=name,temperature.gpu,utilization.gpu,memory.used,memory.total --format=csv,noheader 2>/dev/null | grep ', ')
    fi
}

# match SEVERITY TAG MINIMUM TITLE REGEX ADVICE: turn kernel log lines into a finding
match() {
    local lines count
    lines=$(grep -E -- "$5" "$kernel_log" | grep -Ev 'dev (sr|fd|loop)[0-9]')
    count=$(grep -c . <<< "$lines")
    [ "$count" -ge "$3" ] && finding "$1" "$2" "$4" "$count log lines, last: $(tail -1 <<< "$lines" | cut -c1-220)" "$6"
}

check_kernel_log() {
    section "Kernel log (last $days days)"
    if [ $has_systemd -eq 1 ] && have journalctl; then
        limit 15 journalctl -q --no-pager -o short-iso _TRANSPORT=kernel --since "$days days ago" > "$kernel_log" 2>/dev/null
    fi
    [ -s "$kernel_log" ] || limit 10 dmesg > "$kernel_log" 2>/dev/null
    if [ ! -s "$kernel_log" ]; then
        skip "Kernel log (disk, memory, driver and crash messages): not readable, try with sudo"
        detail "Not readable."
        return
    fi
    detail "$(wc -l < "$kernel_log") lines inspected"

    match CRITICAL disk-fail 1 "Disk or filesystem errors in the kernel log" \
        'I/O error, dev|Buffer I/O error|critical medium error|Medium Error|ata[0-9.]+: .*(failed command|exception Emask)|nvme.*(timeout, (aborting|reset)|controller is down)|EXT4-fs error|XFS .*(corruption|metadata I/O error)|BTRFS (error|critical)' \
        "Back up first. Then check SMART, cables and (for USB disks) the port."
    match CRITICAL hardware 1 "The CPU, RAM or motherboard reported hardware errors" \
        'mce: \[Hardware Error\]|Machine check events logged|EDAC .*[0-9]+ (CE|UE) ' \
        "Test RAM with memtest86+, undo any overclock/XMP, check cooling and power supply."
    match WARNING pcie 5 "PCIe devices are reporting link errors" 'PCIe Bus Error' \
        "Reseat the card or SSD and update the BIOS. Corrected errors alone are often harmless."
    match CRITICAL oom 1 "Linux killed programs because memory ran out" 'Killed process [0-9]+' \
        "The named program (or another big one) needs more RAM than is available: limit it, or add RAM or swap."
    match CRITICAL kernel-crash 1 "The kernel itself crashed (oops)" 'kernel BUG at|Oops: |BUG: (unable to handle|kernel NULL)' \
        "Usually a faulty driver or RAM. Update the kernel and drivers, then run memtest86+."
    match WARNING hang 1 "The system froze temporarily" 'blocked for more than [0-9]+ seconds|soft lockup|hard LOCKUP|rcu.*detected.*stall' \
        "1) Check disk health and back up; 2) install kernel and firmware updates; 3) on a VM, ask whether the host is overloaded."
    match WARNING gpu 1 "The graphics card or its driver failed" 'NVRM: Xid|amdgpu.*(ring .* timeout|GPU reset)|GPU HANG' \
        "Update or roll back the GPU driver; check GPU temperature and power cables."
    match WARNING heat 1 "The kernel logged overheating" 'temperature above threshold|critical temperature reached' "Improve cooling."
    match WARNING power 1 "Power supply voltage is too low" '[Uu]nder-?voltage detected' "Use a stronger power supply or a better cable."
    match WARNING usb 3 "A USB device is failing to connect" 'usb .*(device descriptor read.*error|unable to enumerate|over-current)' \
        "Try another cable, port or powered hub."
    match WARNING net-link 1 "The network card driver stalled" 'NETDEV WATCHDOG' "Update the network driver or firmware; try another cable or port."
    match WARNING net-link 10 "The network cable link keeps dropping" '[Ll]ink is [Dd]own' "Replace the cable, then try another switch port."
    match INFO firmware 1 "Some device firmware could not be loaded" 'Direct firmware load for .* failed|failed to load firmware' \
        "Only matters if a device (Wi-Fi, Bluetooth, GPU) misbehaves; then install linux-firmware."

    local crashers
    crashers=$(grep -oE '[^ ]+\[[0-9]+\]: segfault at' "$kernel_log" | sed 's/\[.*//' | sort | uniq -c | sort -rn | head -5)
    [ -n "$crashers" ] && finding WARNING app-crash "Programs are crashing (segfault)" "$(awk '{print $2" x"$1}' <<< "$crashers" | paste -sd' ')" \
        "One program: update or reinstall it. Many different programs: suspect bad RAM."
}

check_unclean_shutdowns() {
    # WSL and containers are always stopped abruptly, so this would only be noise there
    [ $has_systemd -eq 1 ] && [ $is_wsl -eq 0 ] && [ $is_container -eq 0 ] || return
    local boot last_time cutoff unclean=0 last_unclean="" boot_log
    cutoff=$(date -d "$days days ago" +%s)
    for boot in -1 -2 -3 -4 -5 -6 -7 -8 -9 -10; do
        boot_log=$(limit 15 journalctl -q --no-pager -b "$boot" -n 80 -o short-unix 2>/dev/null)
        [ -n "$boot_log" ] || break
        last_time=$(tail -1 <<< "$boot_log" | cut -d. -f1)
        [[ "$last_time" =~ ^[0-9]+$ ]] && [ "$last_time" -ge "$cutoff" ] || break
        if ! grep -Eqi 'Journal stopped|systemd-shutdown|Reached target.*(reboot|power|shutdown|halt)|Shutting down' <<< "$boot_log"; then
            unclean=$((unclean + 1))
            last_unclean="${last_unclean:-$(date -d "@$last_time" '+%F %T')}"
        fi
    done
    [ $unclean -gt 0 ] && finding WARNING unclean "The computer stopped without shutting down properly" "$unclean time(s), most recent $last_unclean" \
        "If nobody cut the power or held the button: 1) check the power cable, outlet and charger; 2) clean the fans and watch temperatures under load; 3) test the RAM with memtest86+."
}

check_services() {
    section "Services"
    if [ $has_systemd -eq 0 ]; then detail "systemd is not running here."; return; fi
    local failed looping boot_seconds
    failed=$(limit 10 systemctl --failed --plain --no-legend 2>/dev/null | awk '{print $1}' | paste -sd' ')
    [ -n "$failed" ] && finding WARNING service "System services have failed" "$failed" "See why with: systemctl status NAME ; journalctl -u NAME -n 50"
    if [ $is_root -eq 0 ]; then
        failed=$(limit 10 systemctl --user --failed --plain --no-legend 2>/dev/null | awk '{print $1}' | paste -sd' ')
        [ -n "$failed" ] && finding INFO user-service "User services have failed" "$failed" "See why with: systemctl --user status NAME"
    fi
    looping=$(limit 15 systemctl show '*.service' -p Id -p NRestarts 2>/dev/null | awk -F= '
        /^Id=/ {name=$2} /^NRestarts=/ {restarts=$2} /^$/ {if (restarts>=5) print name" x"restarts; name=""; restarts=0}
        END {if (restarts>=5) print name" x"restarts}' | paste -sd' ')
    [ -n "$looping" ] && finding WARNING service "Services keep crashing and restarting" "$looping" "Read their logs: journalctl -u NAME -n 100"

    boot_seconds=$(limit 10 systemctl show -p UserspaceTimestampMonotonic -p FinishTimestampMonotonic 2>/dev/null | awk -F= '
        /^User/ {start=$2} /^Finish/ {finish=$2} END {if (finish>start) print int((finish-start)/1000000)}')
    [ -n "$boot_seconds" ] && detail "Services took $boot_seconds s to start at boot"
    [ "${boot_seconds:-0}" -ge 90 ] && finding INFO slow-boot "Startup is slow" \
        "${boot_seconds} s; slowest: $(limit 10 systemd-analyze blame --no-pager 2>/dev/null | head -3 | sed 's/^ *//' | paste -sd, | sed 's/,/, /g')" \
        "Disable services you do not need, or fix the ones that time out."

    if have docker; then
        local containers
        containers=$( { limit 10 docker ps --filter health=unhealthy --format '{{.Names}} (unhealthy)'
                        limit 10 docker ps --filter status=restarting --format '{{.Names}} (restarting)'; } 2>/dev/null | paste -sd' ')
        [ -n "$containers" ] && finding WARNING docker "Docker containers are unhealthy" "$containers" "Read their logs: docker logs --tail 100 NAME"
    fi
    detail "Service check done."
}

check_network() {
    section "Network"
    local interface gateway counters errors packets signal
    for interface in /sys/class/net/*; do
        [ -e "$interface/device" ] || continue    # physical cards only
        counters=$(cat "$interface/statistics/rx_errors" "$interface/statistics/tx_errors" "$interface/statistics/rx_packets" "$interface/statistics/tx_packets" 2>/dev/null | paste -sd' ')
        read -r errors packets < <(awk '{print $1+$2, $3+$4}' <<< "$counters")
        detail "$(basename "$interface"): $(cat "$interface/operstate" 2>/dev/null), $errors errors in $packets packets"
        [ "${errors:-0}" -ge 100 ] && [ $((errors * 1000)) -ge "$packets" ] && finding WARNING net-link \
            "Network card $(basename "$interface") has many transmission errors" "$errors errors in $packets packets" "Replace the cable, then try another port."
    done
    signal=$(awk 'NR>2 {print int($4)}' /proc/net/wireless 2>/dev/null | head -1)
    if [ -n "$signal" ] && [ "$signal" -lt 0 ]; then
        detail "Wi-Fi signal: $signal dBm"
        [ "$signal" -le -75 ] && finding WARNING wifi "Wi-Fi signal is weak" "$signal dBm (good is above -67)" "Move closer to the router or use a cable."
    fi

    # Default route from /proc so it works without the ip command (address is little-endian hex)
    gateway=$(awk '$2=="00000000" && $3!="00000000" {print $3; exit}' /proc/net/route 2>/dev/null)
    [ -n "$gateway" ] && gateway=$(printf '%d.%d.%d.%d' "0x${gateway:6:2}" "0x${gateway:4:2}" "0x${gateway:2:2}" "0x${gateway:0:2}")
    detail "Gateway: ${gateway:-none}; DNS: $(awk '/^nameserver/ {print $2}' /etc/resolv.conf 2>/dev/null | paste -sd' ')"
    if [ $offline -eq 1 ]; then skip "Internet tests: --offline was used"; return; fi

    local ip_ok=0 dns_ok=0 web_ok=0 headers="" gateway_ok=0 loss
    if [ -n "$gateway" ] && have ping; then
        loss=$(timeout 15 ping -n -c 10 -i 0.2 -W 1 "$gateway" 2>/dev/null | sed -n 's/.* \([0-9]*\)[.0-9]*% packet loss.*/\1/p')
        if [ -n "$loss" ] && [ "$loss" -lt 100 ]; then
            gateway_ok=1
            detail "Gateway packet loss: ${loss}%"
            [ "$loss" -ge 20 ] && finding WARNING net-link "Packets are being lost on the local network" "${loss}% lost to $gateway" \
                "1) Test with a network cable next to the router; 2) if that fixes it, the problem is Wi-Fi: move closer or change channel; 3) if not, change the cable, then restart or replace the router. The internet provider is not the cause."
        fi
    fi
    timeout 5 bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' 2>/dev/null && ip_ok=1
    timeout 10 getent hosts www.google.com >/dev/null 2>&1 && dns_ok=1
    if have curl; then
        headers=$(curl -sI -m 10 https://www.google.com/generate_204 2>/dev/null)
    elif have wget; then
        headers=$(wget -S -T 10 -t 1 -O /dev/null https://www.google.com/generate_204 2>&1)
    else
        skip "Web access test: neither curl nor wget is installed"
        web_ok=$dns_ok
    fi
    grep -q 'HTTP/[0-9.]* 204' <<< "$headers" && web_ok=1
    detail "Internet by IP: $ip_ok, DNS: $dns_ok, HTTPS: $web_ok (1 = works)"

    if [ $web_ok -eq 1 ]; then
        :
    elif [ -z "$gateway" ] && [ $ip_ok -eq 0 ]; then
        finding CRITICAL network "Not connected to any network" "no default gateway" "Check cable, Wi-Fi and DHCP."
    elif [ $ip_ok -eq 1 ] && [ $dns_ok -eq 0 ]; then
        finding CRITICAL network "DNS is broken: the internet works but names do not resolve" "1.1.1.1 reachable, www.google.com does not resolve" \
            "Change the DNS server (for example 1.1.1.1) or check VPN software."
    elif [ $ip_ok -eq 0 ] && [ $gateway_ok -eq 1 ]; then
        finding CRITICAL network "The router answers but the internet does not" "gateway $gateway replies, 1.1.1.1 and HTTPS fail" \
            "Restart the router or contact the provider; on a company network, check firewall and proxy."
    elif [ $ip_ok -eq 0 ]; then
        finding CRITICAL network "No internet and the router does not answer" "gateway $gateway, 1.1.1.1 and HTTPS all fail" "Check cable or Wi-Fi, then restart the router."
    else
        finding WARNING network "Secure websites do not load although the connection works" "HTTPS request to www.google.com failed" \
            "Check proxy, firewall, antivirus and the system clock."
    fi

    local server_date offset
    server_date=$(sed -n 's/^ *[Dd]ate: //p' <<< "$headers" | tr -d '\r' | head -1)
    if [ -n "$server_date" ] && server_date=$(date -d "$server_date" +%s 2>/dev/null); then
        offset=$(( $(date +%s) - server_date )); offset=${offset#-}
        detail "Clock difference from the internet: $offset s"
        [ $offset -ge 120 ] && finding WARNING clock "The system clock is wrong" "off by $offset seconds" \
            "Enable time sync: sudo timedatectl set-ntp true. If it returns after power-off, replace the motherboard battery."
    fi
}

check_updates_and_security() {
    section "Updates and security"
    local simulated pending=0 security=0 broken
    if have apt-get; then
        simulated=$(limit 20 apt-get -s -o Debug::NoLocking=true upgrade 2>/dev/null | grep '^Inst')
        pending=$(grep -c . <<< "$simulated"); security=$(grep -ci 'security' <<< "$simulated")
        broken=$(limit 10 dpkg --audit 2>/dev/null | grep '^ ' | awk '{print $1}' | paste -sd' ')
        [ -n "$broken" ] && finding WARNING packages "Some packages are half-installed" "$broken" "Run: sudo dpkg --configure -a && sudo apt-get -f install"
    elif have dnf; then
        pending=$(limit 20 dnf -q -C check-update 2>/dev/null | awk 'NF==3 && $1 ~ /\./' | grep -c .)
    elif have pacman; then
        pending=$(limit 10 pacman -Qu 2>/dev/null | grep -c .)
    elif have zypper; then
        pending=$(limit 20 zypper -q --no-refresh list-updates 2>/dev/null | grep -c '^v ')
    else
        skip "Pending updates: no supported package manager found"
    fi
    detail "Pending updates: $pending ($security marked as security), from the last downloaded package list"
    if [ "$security" -gt 0 ]; then
        finding WARNING updates "Security updates are waiting" "$security security updates, $pending in total" "Install updates with your package manager."
    elif [ "$pending" -ge 50 ]; then
        finding INFO updates "Many updates are waiting" "$pending packages" "Install updates with your package manager."
    fi

    local root_accounts
    root_accounts=$(awk -F: '$3==0 && $1!="root" {print $1}' /etc/passwd | paste -sd' ')
    [ -n "$root_accounts" ] && finding CRITICAL security "Extra accounts have full root powers" "$root_accounts" "If you did not create them, treat the system as compromised."

    if [ $has_systemd -eq 1 ] && have journalctl; then
        local failed_logins
        failed_logins=$(limit 20 journalctl -q --no-pager -t sshd -t sshd-session --since "$days days ago" 2>/dev/null | grep -cE 'Failed password|Invalid user')
        [ "$failed_logins" -ge 100 ] && finding WARNING security "Someone is trying to guess SSH passwords" "$failed_logins failed attempts in $days days" \
            "Allow only SSH keys, restrict port 22 in the firewall, or install fail2ban."
    fi
    if have sshd && pgrep -x sshd >/dev/null 2>&1; then
        if [ $is_root -eq 1 ]; then
            local ssh_config
            ssh_config=$(limit 5 sshd -T 2>/dev/null)
            grep -qi '^permitrootlogin yes' <<< "$ssh_config" && grep -qi '^passwordauthentication yes' <<< "$ssh_config" &&
                finding WARNING security "SSH lets root log in with a password" "PermitRootLogin yes, PasswordAuthentication yes" "Set PermitRootLogin to prohibit-password."
        else
            skip "SSH server settings: needs root"
        fi
    fi
    if have ss; then
        detail "Ports open to other machines: $(ss -Hltn 2>/dev/null | awk '$4 !~ /^(127\.|\[::1\]|\[::ffff:127\.)/ {sub(/.*:/, "", $4); print $4}' | sort -nu | paste -sd' ')"
    fi
}

# ---------------------------------------------------------------- conclusions

cause_number=0
cause() {
    cause_number=$((cause_number + 1))
    say "$cause_number. $1" "$yellow"
    say "   Why: $2"
    say "   Start with: $3"
}
tagged() { local tag; for tag in "$@"; do [ -n "${tags[$tag]:-}" ] && return 0; done; return 1; }

show_conclusions() {
    say ""
    say "============================================================"
    say "LIKELY PROBLEMS"
    say "============================================================"

    # Root causes that explain several symptoms at once
    if tagged disk-fail; then
        cause "A disk or its filesystem is probably failing. BACK UP FIRST." \
            "disk errors were found$(tagged disk-slow hang && echo ', which also explains the slowness or freezes')$(tagged unclean && echo '; unexpected shutdowns can be a cause or a result')." \
            "copy important files to another disk today. Only then test or replace the disk."
    fi
    if tagged hardware || { tagged kernel-crash && tagged app-crash; }; then
        cause "Faulty hardware is likely: RAM first, then CPU, motherboard or power supply." \
            "hardware errors, or crashes in both the kernel and programs, were logged." \
            "undo any overclock, then run memtest86+ overnight. If it finds errors, test the RAM modules one at a time."
    fi
    if tagged heat; then
        cause "The computer is overheating." "high temperatures or heat slowdowns were found$(tagged unclean && echo ', and heat can also cause the sudden shutdowns')." \
            "turn it off, clean the dust from fans and vents, and check that every fan spins. Then run this script again."
    fi
    if tagged oom memory; then
        cause "There is not enough memory for what is running." "$(tagged oom && echo 'Linux had to kill programs' || echo 'little memory is available')$(tagged disk-slow && echo '; swapping also makes the disk slow')." \
            "close or limit the program using the most memory, named in the findings below. If you need it open, add RAM."
    fi
    if tagged slow-hdd; then
        cause "The system disk is a mechanical hard disk, a very common cause of a slow computer." "every program start waits for a spinning disk; an SSD is many times faster." \
            "back up, then clone the system to an SSD or reinstall it there."
    fi
    if tagged small-ram && ! tagged oom memory; then
        cause "There may be too little RAM for desktop use." "less than 4 GB is installed." \
            "check the maximum RAM of this model and upgrade to 8 GB if possible; meanwhile keep few browser tabs open."
    fi
    if tagged cpu; then
        cause "A program is using all of the CPU." "the CPU was saturated during the test; the finding below names the program." \
            "restart that program. If it goes back to 100%, update or remove it."
    fi
    if tagged disk-full inodes; then
        cause "A disk is full or nearly full." "see the usage below$(tagged service packages && echo '; this can also be why services or package installs fail')." \
            "empty the trash, then delete or move your own large files (downloads, videos, old backups). The disk space section above shows where the space went. Do not delete system folders such as /usr or /var."
    fi
    if tagged disk-slow && ! tagged disk-fail memory oom; then
        cause "Storage is the bottleneck." "the disk is slow without error messages: heavy use, an old hard disk, or a network share." \
            "find out which program is using the disk and pause it, then run this script again."
    fi
    if tagged unclean && ! tagged disk-fail hardware heat kernel-crash; then
        cause "Sudden power loss or a hard freeze." "there were unclean shutdowns but no hardware errors in the log." \
            "ask whether someone cut the power or held the power button. If not, try another outlet and charger or power supply."
    fi
    if tagged network net-link wifi; then
        cause "There is a network connection problem." "see the network findings below." \
            "restart the router, then test with a cable instead of Wi-Fi."
    fi
    [ $cause_number -eq 0 ] && say "No underlying hardware or resource problem was detected." "$green"

    local severity entry found_severity tag title evidence advice color critical_count=0 warning_count=0
    say ""
    say "ALL FINDINGS (${#findings[@]}), most serious first"
    for severity in CRITICAL WARNING INFO; do
        for entry in "${findings[@]}"; do
            IFS=$'\x1f' read -r -d '' found_severity tag title evidence advice <<< "$entry"
            [ "$found_severity" = "$severity" ] || continue
            color="$cyan"
            [ "$severity" = CRITICAL ] && { color="$red"; critical_count=$((critical_count + 1)); }
            [ "$severity" = WARNING ] && { color="$yellow"; warning_count=$((warning_count + 1)); }
            say ""
            say "[$severity] $title" "$color"
            say "   Evidence: $evidence"
            say "   Do this:  ${advice%$'\n'}"
        done
    done
    [ ${#findings[@]} -eq 0 ] && say "None."

    if [ ${#skipped[@]} -gt 0 ]; then
        say ""
        say "NOT CHECKED (problems here would not show up above)"
        for entry in "${skipped[@]}"; do say " - $entry"; done
    fi
    say ""
    say "Report saved to $report"
    [ $critical_count -gt 0 ] && exit 2
    [ $warning_count -gt 0 ] && exit 1
    exit 0
}

say "PC health check - $(uname -n) - $(date '+%F %T')"
[ $is_root -eq 0 ] && say "Not running as root: some checks will be skipped. For everything: sudo bash $0" "$yellow"
have ps && have top || skip "Programs using the most CPU and memory: ps or top is not on this computer"
steps=(
    "system" check_system
    "CPU and disk activity" check_performance
    "memory" check_memory
    "disk space" check_disk_space
    "disk health" check_disk_health
    "temperature and power" check_temperature
    "kernel log" check_kernel_log
    "unexpected shutdowns" check_unclean_shutdowns
    "services" check_services
    "network" check_network
    "updates and security" check_updates_and_security
)
step_count=$((${#steps[@]} / 2))
for ((position = 0; position < ${#steps[@]}; position += 2)); do
    step "${steps[position]}" "${steps[position + 1]}"
done
[ -n "$progress" ] && printf '\r\e[K'
progress=""
[ -f "$work_dir/timeouts" ] && while IFS= read -r stopped; do skip "$stopped"; done < <(sort -u "$work_dir/timeouts")
show_conclusions
