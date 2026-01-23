#!/bin/bash


#co 3 option 
#1. lay theo top - frame 1(nhanh nhung ko chinh xac voi top)
#2. lay theo top - frame 2( cham 3s nhung chinh xac voi top)
#3. tu tinh toan ( mang tinh tuong doi nhung nhanh - vam the hien su tuong quan cac cpu )

READ_MODE=1



DEFAULT_INTERVAL=0.5
MAX_LOG_FILES=30
MAX_SAMPLING_COUNT=100000
TIME_CHECK_OLD_LOGS=5
INTERVAL="${1:-$DEFAULT_INTERVAL}"


case "$READ_MODE" in
    1)  ;;
    2) INTERVAL=0 ;;
    3)  ;;
    *) ;;
esac

if ! [[ "$INTERVAL" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    echo "Invalid interval: $INTERVAL"
    exit 1
fi

#######################
# DAEMONIZE
#######################
if [[ -z "$DAEMONIZED" ]]; then
    export DAEMONIZED=1
    exec setsid "$0" "$@" > /dev/null 2>&1 < /dev/null
fi

# ================= CONFIG =================
PROCESS_NAME="cu_rrc"
PID=""
LOG_DIR="./logs"
LOG_FILE="$LOG_DIR/cpu_log_rrc.log"
LEFT_WIDTH=60
# =========================================

mkdir -p "$LOG_DIR"
SELF_PID=$$
trap "kill -9 $SELF_PID 2>/dev/null" EXIT

SAMPLING_COUNT=0
LOG_BEGIN_TIME=$(date "+%Hh%Mm%Ss")
static_rotate_count=0

now_ms() {
    date "+%F %T.%3N"
}

cleanup_old_logs() {
    local pattern="cpu_log_rrc_*.log.gz"
    mapfile -t files < <(find "$LOG_DIR" -name "$pattern" -type f 2>/dev/null)
    local file_count=${#files[@]}
    (( file_count <= MAX_LOG_FILES )) && return
    local files_to_delete=$((file_count - MAX_LOG_FILES))
    echo "$(now_ms) | Found $file_count log files (max: $MAX_LOG_FILES), deleting $files_to_delete oldest files..." >> "$LOG_FILE"

    mapfile -t sorted < <(
        for f in "${files[@]}"; do
            b=$(basename "$f")
            if [[ $b =~ cpu_log_rrc_([0-9]{4})\.([0-9]{2})\.([0-9]{2})_from_([0-9]{2})h([0-9]{2})m([0-9]{2})s ]]; then
                ts="${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]}${BASH_REMATCH[4]}${BASH_REMATCH[5]}${BASH_REMATCH[6]}"
                echo "$ts $f"
            fi
        done | sort -n
    )

    local deleted_count=0
    for entry in "${sorted[@]}"; do
        (( deleted_count >= files_to_delete )) && break
        file="${entry#* }"
        filename=$(basename "$file")
        echo "$(now_ms) | Deleting old log: $filename" >> "$LOG_FILE"
        rm -f -- "$file"
        ((deleted_count++))
    done
    echo "$(now_ms) | Cleanup complete: deleted $deleted_count files, remaining: $((file_count - deleted_count)) files" >> "$LOG_FILE"
}

rotate_log_if_needed() {
    (( SAMPLING_COUNT < MAX_SAMPLING_COUNT )) && return
    local LOG_END_TIME=$(date "+%Hh%Mm%Ss")
    local LOG_DATE=$(date "+%Y.%m.%d")
    local ARCHIVE_FILE="$LOG_DIR/cpu_log_rrc_${LOG_DATE}_from_${LOG_BEGIN_TIME}_to_${LOG_END_TIME}.log"
    mv "$LOG_FILE" "$ARCHIVE_FILE"
    gzip "$ARCHIVE_FILE" &
    : > "$LOG_FILE"
    SAMPLING_COUNT=0
    LOG_BEGIN_TIME="$LOG_END_TIME"
    echo "===== NEW LOG START interval=${INTERVAL}s $(now_ms) =====" >> "$LOG_FILE"
    ((SAMPLING_COUNT++))
    
    static_rotate_count=$((static_rotate_count + 1))
    if (( static_rotate_count >= TIME_CHECK_OLD_LOGS )); then
        static_rotate_count=0
        cleanup_old_logs
    fi
}

get_root_pid() {
    if [ -n "$PID" ]; then
        echo "$PID"
    else
        pgrep -o -f "$PROCESS_NAME"
    fi
}

pad_left() {
    printf "%-${LEFT_WIDTH}s" "$1"
}

# CPU SYSTEM REALTIME từ /proc/stat (delta giữa 2 lần đọc)
get_system_info() {
    local cpu_file="/tmp/cpu_stat_$$"
    
    if [[ ! -f "$cpu_file" ]]; then
        grep '^cpu ' /proc/stat > "$cpu_file"
        cat /proc/meminfo | grep -E '^(MemTotal|MemAvailable):' > "$cpu_file.mem"
        echo "0 0 0"
        return
    fi
    
    # Đọc CPU mới
    local cpu_line new_cpu_user new_cpu_nice new_cpu_sys new_cpu_idle new_total
    read -r cpu_line < <(grep '^cpu ' /proc/stat)
    read _ new_cpu_user new_cpu_nice new_cpu_sys new_cpu_idle _ <<< "$cpu_line"
    new_total=$((new_cpu_user + new_cpu_nice + new_cpu_sys + new_cpu_idle))
    
    # Đọc CPU cũ
    read _ old_cpu_user old_cpu_nice old_cpu_sys old_cpu_idle _ < "$cpu_file"
    old_total=$((old_cpu_user + old_cpu_nice + old_cpu_sys + old_cpu_idle))
    
    # Tính delta realtime
    local delta_busy=$(( (new_cpu_user - old_cpu_user) + (new_cpu_nice - old_cpu_nice) + (new_cpu_sys - old_cpu_sys) ))
    local delta_total=$((new_total - old_total))
    local CPU_USED=$(awk "BEGIN {printf \"%.1f\", ($delta_busy * 100.0) / $delta_total}")
    
    # Memory
    local mem_total mem_avail
    while IFS=: read -r key value; do
        case "${key// /}" in
            MemTotal) mem_total=${value// kB/} ;;
            MemAvailable) mem_avail=${value// kB/} ;;
        esac
    done < "$cpu_file.mem"
    
    local MEM_TOTAL=$((mem_total / 1024))
    local MEM_USED=$(((mem_total - mem_avail) / 1024))
    
    # Update file
    grep '^cpu ' /proc/stat > "$cpu_file"
    cat /proc/meminfo | grep -E '^(MemTotal|MemAvailable):' > "$cpu_file.mem"
    
    echo "$CPU_USED $MEM_USED $MEM_TOTAL"
}

# get_process_info() {
#     ps -p "$1" -o pid=,comm=,%cpu=,rss= 2>/dev/null | \
#     awk '{printf "%s %s %s %.2f", $1,$2,$3,$4/1024}'
# }

get_process_info() {
    local pid=$1
    local stat_file="/tmp/proc_${pid}_$$"

    read -r _ _ _ _ _ _ _ _ _ _ _ _ utime stime _ < /proc/$pid/stat
    local total=$((utime + stime))

    if [[ ! -f "$stat_file" ]]; then
        echo "$total" > "$stat_file"
        echo "$pid $(basename "$(readlink /proc/$pid/exe)") 0.0 0.0"
        return
    fi

    local old_total=$(cat "$stat_file")
    echo "$total" > "$stat_file"

    local delta=$((total - old_total))
    local hz=$(getconf CLK_TCK)
    local cpu=$(awk "BEGIN {printf \"%.2f\", ($delta / $hz) / $INTERVAL * 100}")

    local rss=$(awk '{print $2*4096/1024/1024}' /proc/$pid/statm)

    echo "$pid $(basename "$(readlink /proc/$pid/exe)") $cpu $rss"
}

 # lay frame dau tien
get_threads_info_1() {
    local pid="$1"

    #LC_ALL=C top -b -H -p "$pid" -n 1 2>/dev/null \
    LC_ALL=C top -b -H -p "$pid" -n 1 2>/dev/null \
    | awk '
        # Bỏ toàn bộ header
        /^top -/ {next}
        /^Tasks:/ {next}
        /^%Cpu/ {next}
        /^KiB|^MiB|^GiB/ {next}
        $1 == "PID" {next}          # <<< FIX QUAN TRỌNG
        NF < 12 {next}

        {
            # FORMAT TOP (chuẩn):
            # PID USER PR NI VIRT RES SHR S %CPU %MEM TIME+ COMMAND
            tid = $1
            cpu = $9
            memp = $10
            name = $12

            # Lấy RSS (RES) từ cột 6 (KB)
            # RES có thể là 1234, 1234K, 12M, 1.2G
            res = $6

            # Chuẩn hoá RES → MB
            if (res ~ /G$/) {
                gsub(/G/, "", res)
                mem = res * 1024
            } else if (res ~ /M$/) {
                gsub(/M/, "", res)
                mem = res
            } else if (res ~ /K$/) {
                gsub(/K/, "", res)
                mem = res / 1024
            } else {
                mem = res / 1024
            }

            printf "%s %s %.2f %.3f\n", tid, name, cpu, mem
        }
    '
}


# lay frame 2
get_threads_info_2() {
    local pid="$1"

    LC_ALL=C top -b -H -p "$pid" -n 2 2>/dev/null \
    | awk '
        # Đếm frame dựa vào header PID
        $1 == "PID" {
            frame++
            next
        }

        # Chỉ lấy frame thứ 2
        frame != 2 { next }

        # Bỏ dòng rác
        NF < 12 { next }
        /^top -/ { next }
        /^Tasks:/ { next }
        /^%Cpu/ { next }
        /^KiB|^MiB|^GiB/ { next }

        {
            # FORMAT TOP:
            # PID USER PR NI VIRT RES SHR S %CPU %MEM TIME+ COMMAND
            tid  = $1
            cpu  = $9
            name = $12
            res  = $6

            # Chuẩn hoá RES → MB
            if (res ~ /G$/) {
                gsub(/G/, "", res); mem = res * 1024
            } else if (res ~ /M$/) {
                gsub(/M/, "", res); mem = res
            } else if (res ~ /K$/) {
                gsub(/K/, "", res); mem = res / 1024
            } else {
                mem = res / 1024
            }

            printf "%s %s %.2f %.3f\n", tid, name, cpu, mem
        }
    '
}


get_threads_info_3() {
    local pid="$1"
    local stat_dir="/tmp/thread_stat_$pid"
    local cpu_stat_file="/tmp/cpu_stat_global"

    mkdir -p "$stat_dir"

    # ---------- READ GLOBAL CPU ----------
    read cpu user nice system idle iowait irq softirq steal _ < /proc/stat
    local cpu_total=$((user + nice + system + idle + iowait + irq + softirq + steal))

    local old_cpu_total=0
    [[ -f "$cpu_stat_file" ]] && read old_cpu_total < "$cpu_stat_file"
    echo "$cpu_total" > "$cpu_stat_file"

    local delta_cpu=$((cpu_total - old_cpu_total))
    (( delta_cpu <= 0 )) && return

    local cpu_cores
    cpu_cores=$(nproc)

    # ---------- THREAD LOOP ----------
    for task in /proc/$pid/task/*; do
        tid=$(basename "$task")

        # stat format: pid (comm) state ... utime stime ...
        read _ comm _ _ _ _ _ _ _ _ _ _ utime stime _ < "$task/stat" 2>/dev/null || continue
        tname="${comm#(}"
        tname="${tname%)}"

        local thread_time=$((utime + stime))

        local stat_file="$stat_dir/$tid"
        local old_thread_time=0
        [[ -f "$stat_file" ]] && read old_thread_time < "$stat_file"
        echo "$thread_time" > "$stat_file"

        local delta_thread=$((thread_time - old_thread_time))
        (( delta_thread < 0 )) && delta_thread=0

        # CPU %
        tcpu=$(awk "BEGIN {printf \"%.2f\", ($delta_thread * 100 * $cpu_cores) / $delta_cpu}")

        # ---------- MEMORY (RSS) ----------
        if read size rss _ < "$task/statm" 2>/dev/null; then
            mem_mb=$(awk "BEGIN {printf \"%.3f\", $rss * 4096 / 1024 / 1024}")
        else
            mem_mb="0.000"
        fi

        printf "%s %s %s %s\n" "$tid" "$tname" "$tcpu" "$mem_mb"
    done
}

get_threads_info() {
    case "$READ_MODE" in
        1) get_threads_info_1 "$@" ;;
        2) get_threads_info_2 "$@" ;;
        3) get_threads_info_3 "$@" ;;
        *) get_threads_info_3 "$@" ;;
    esac
}

echo "===== START REALTIME CPU MONITOR $(now_ms) =====" >> "$LOG_FILE"

ROOT_PID=$(get_root_pid)
if [[ ! -d /proc/$ROOT_PID ]]; then
    ROOT_PID=""
fi

LOG_BUFFER=""

flush_log_buffer() {
    if [[ -n "$LOG_BUFFER" ]]; then
        echo -n "$LOG_BUFFER" >> "$LOG_FILE"
        LOG_BUFFER=""
    fi
}

while true; do
    rotate_log_if_needed
    TS=$(now_ms)

    if [ -z "$ROOT_PID" ] || [[ ! -d /proc/$ROOT_PID ]]; then
        ROOT_PID=$(get_root_pid)
        if [ -z "$ROOT_PID" ]; then
            #echo "$(pad_left "$TS | SYS process not found") |" >> "$LOG_FILE"
            sleep "$INTERVAL"
            continue
        fi
    fi

    # System realtime CPU
    read SYS_CPU SYS_MEM_USED SYS_MEM_TOTAL <<< $(get_system_info)
    
    # Process info (không có %CPU)

    read pid pname pcpu pmem <<< $(get_process_info "$ROOT_PID")

    LEFT="$(pad_left "$TS | SYS cpu=${SYS_CPU}% mem=${SYS_MEM_USED}/${SYS_MEM_TOTAL}MB")"

    LOG_BUFFER="$LEFT | PROCESS pid=$pid name=$pname cpu=${pcpu}% mem=${pmem}MB

"

    # Threads info (không có %CPU)
    while read tid tname tcpu mem_mb; do
        LOG_BUFFER+="$(pad_left " ") |   ├─ TID $tid name=$tname cpu=${tcpu}%  mem=${mem_mb}MB
"
    done < <(get_threads_info "$ROOT_PID")

    LOG_BUFFER+="$(pad_left " ") |----------------------------------------------
"
    flush_log_buffer
    
    ((SAMPLING_COUNT++))
    sleep "$INTERVAL"
done
