#!/bin/bash

#co 3 option 
#1.lay theo top frame 1(nhanh nhung ko chinh xac voi top)
#2. lay theo top frame 2( cham 3s nhung chinh xac voi top)
#3. tu tinh toan ( mang tinh tuong doi nhung nhanh - vam the hien su tuong quan cac cpu )

READ_MODE=3

DEFAULT_INTERVAL=0.5
MAX_LOG_FILES=30
MAX_SAMPLING_COUNT=100000
TIME_CHECK_OLD_LOGS=5
INTERVAL="${1:-$DEFAULT_INTERVAL}"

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

# # Process info realtime (chỉ PID, tên, memory)
# get_process_info() {
#     ps -p "$1" -o pid=,comm=,rss= 2>/dev/null | \
#     awk '{printf "%s %s %.2f", $1,$2,$3/1024}'
# }

# # Thread info realtime (TID, tên, memory)
# get_threads_info() {
#     ps -T -p "$1" -o tid=,comm=,rss= 2>/dev/null | tail -n +2
# }

get_threads_info() {
    local root_pid=$1
    local task_dir="/proc/$root_pid/task"
    if [[ ! -d "$task_dir" ]]; then
        return
    fi
    
    # Lấy tất cả threads
    for tid_dir in "$task_dir"/*; do
        local tid=$(basename "$tid_dir")
        local stat_file="$tid_dir/stat"
        if [[ -r "$stat_file" ]]; then
            # Parse /proc/[tid]/stat: utime stime cutime cstime (field 14,15,16,17)
            read _ _ _ _ _ _ _ _ _ _ _ _ _ utime stime cutime cstime _ <<< $(cat "$stat_file")
            
            # Tên thread
            local tname=$(ps -T -p "$root_pid" -o comm= | sed -n "${tid}p" 2>/dev/null || echo "thread-$tid")
            
            # RSS memory
            local rss_kb=$(awk '/^VmRSS/ {print $2}' "$tid_dir/status" 2>/dev/null || echo "0")
            local mem_mb=$(awk "BEGIN {printf \"%.2f\", $rss_kb/1024}")
            
            printf "%s %s %.1f %.2f\n" "$tid" "$tname" "0.0" "$mem_mb"
        fi
    done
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
            echo "$(pad_left "$TS | SYS process not found") |" >> "$LOG_FILE"
            sleep "$INTERVAL"
            continue
        fi
    fi

    # System realtime CPU
    read SYS_CPU SYS_MEM_USED SYS_MEM_TOTAL <<< $(get_system_info)
    
    # Process info (không có %CPU)
    read pid pname pmem <<< $(get_process_info "$ROOT_PID")

    LEFT="$(pad_left "$TS | SYS cpu=${SYS_CPU}% mem=${SYS_MEM_USED}/${SYS_MEM_TOTAL}MB")"

    LOG_BUFFER="$LEFT | PROCESS pid=$pid name=$pname mem=${pmem}MB
"

    # Threads info (không có %CPU)
    while read tid tname mem_mb; do
        LOG_BUFFER+="$(pad_left " ") |   ├─ TID $tid name=$tname mem=${mem_mb}MB
"
    done < <(get_threads_info "$ROOT_PID")

    LOG_BUFFER+="$(pad_left " ") |----------------------------------------------
"
    flush_log_buffer
    
    ((SAMPLING_COUNT++))
    sleep "$INTERVAL"
done
