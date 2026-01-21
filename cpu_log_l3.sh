#!/bin/bash

DEFAULT_INTERVAL=0.5
MAX_LOG_FILES=30  # Số lượng file log tối đa giữ lại --> khoảng 3-4 ngày
MAX_SAMPLING_COUNT=100000
TIME_CHECK_OLD_LOGS=5  # Kiểm tra xóa log cũ sau mỗi 5 lần nén file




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

now_ms() {
    date "+%F %T.%3N"
}

# Xóa log cũ hơn LOG_RETENTION_DAYS
cleanup_old_logs() {
    local pattern="cpu_log_rrc_*.log.gz"

    # Lấy danh sách file
    mapfile -t files < <(find "$LOG_DIR" -name "$pattern" -type f 2>/dev/null)

    local file_count=${#files[@]}
    (( file_count <= MAX_LOG_FILES )) && return

    local files_to_delete=$((file_count - MAX_LOG_FILES))

    echo "$(now_ms) | Found $file_count log files (max: $MAX_LOG_FILES), deleting $files_to_delete oldest files..." >> "$LOG_FILE"

    # Tạo danh sách: <timestamp> <fullpath>
    mapfile -t sorted < <(
        for f in "${files[@]}"; do
            b=$(basename "$f")

            # Extract YYYYMMDDHHMMSS từ filename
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

# Tối ưu: đọc CPU info từ /proc thay vì top
get_system_info() {
    # Đọc CPU từ /proc/stat
    local cpu_line
    read -r cpu_line < <(grep '^cpu ' /proc/stat)
    read _ cpu_user cpu_nice cpu_sys cpu_idle _ <<< "$cpu_line"
    local cpu_total=$((cpu_user + cpu_nice + cpu_sys + cpu_idle))
    local cpu_busy=$((cpu_total - cpu_idle))
    local CPU_USED=$(awk "BEGIN {printf \"%.2f\", ($cpu_busy * 100.0) / $cpu_total}")
    
    # Đọc memory từ /proc/meminfo (nhanh hơn free)
    local mem_total mem_avail
    while IFS=: read -r key value; do
        case "$key" in
            MemTotal) mem_total=${value// kB/} ;;
            MemAvailable) mem_avail=${value// kB/} ;;
        esac
    done < /proc/meminfo
    
    local MEM_TOTAL=$((mem_total / 1024))
    local MEM_USED=$(( (mem_total - mem_avail) / 1024 ))
    
    echo "$CPU_USED $MEM_USED $MEM_TOTAL"
}

# Giữ nguyên như cũ
get_process_info() {
    ps -p "$1" -o pid=,comm=,%cpu=,rss= 2>/dev/null | \
    awk '{printf "%s %s %s %.2f", $1,$2,$3,$4/1024}'
}

# Giữ nguyên như cũ  
get_threads_info() {
    ps -T -p "$1" -o tid=,comm=,%cpu=,rss= 2>/dev/null | tail -n +2
}

echo "===== START THREAD MONITOR $(now_ms) =====" >> "$LOG_FILE"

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

    # Đọc system info (tối ưu)
    read SYS_CPU SYS_MEM_USED SYS_MEM_TOTAL <<< $(get_system_info)
    
    # Đọc process info 
    read pid pname pcpu pmem <<< $(get_process_info "$ROOT_PID")

    LEFT="$(pad_left "$TS | SYS cpu=${SYS_CPU}% mem=${SYS_MEM_USED}/${SYS_MEM_TOTAL}MB")"

    # Thu thập TẤT CẢ thông tin vào buffer trước
    LOG_BUFFER="$LEFT | PROCESS pid=$pid name=$pname cpu=${pcpu}% mem=${pmem}MB
"

    # Đọc threads info
    while read tid tname cpu rss; do
        mem_mb=$(awk "BEGIN {printf \"%.2f\", $rss/1024}")
        LOG_BUFFER+="$(pad_left " ") |   ├─ TID $tid name=$tname cpu=${cpu}% mem=${mem_mb}MB
"
    done < <(get_threads_info "$ROOT_PID")

    LOG_BUFFER+="$(pad_left " ") |----------------------------------------------
"
    flush_log_buffer
    
    ((SAMPLING_COUNT++))

    sleep "$INTERVAL"
done