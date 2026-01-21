#!/bin/bash

DEFAULT_INTERVAL=0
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
MAX_SAMPLING_COUNT=2000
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
    # Đọc CPU từ /proc/stat (nhanh hơn top nhiều)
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

# Buffer chỉ dùng cho một sample để đảm bảo atomic write
LOG_BUFFER=""

flush_log_buffer() {
    if [[ -n "$LOG_BUFFER" ]]; then
        echo -n "$LOG_BUFFER" >> "$LOG_FILE"
        LOG_BUFFER=""
    fi
}

DO_SLEEP=1
awk "BEGIN {exit !($INTERVAL > 0)}" || DO_SLEEP=0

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
    
    # Đọc process info (giữ nguyên)
    read pid pname pcpu pmem <<< $(get_process_info "$ROOT_PID")

    LEFT="$(pad_left "$TS | SYS cpu=${SYS_CPU}% mem=${SYS_MEM_USED}/${SYS_MEM_TOTAL}MB")"

    # Thu thập TẤT CẢ thông tin vào buffer trước
    LOG_BUFFER="$LEFT | PROCESS pid=$pid name=$pname cpu=${pcpu}% mem=${pmem}MB
"

    # Đọc threads info (giữ nguyên)
    while read tid tname cpu rss; do
        mem_mb=$(awk "BEGIN {printf \"%.2f\", $rss/1024}")
        LOG_BUFFER+="$(pad_left " ") |   ├─ TID $tid name=$tname cpu=${cpu}% mem=${mem_mb}MB
"
    done < <(get_threads_info "$ROOT_PID")

    LOG_BUFFER+="$(pad_left " ") |----------------------------------------------
"
    
    # Ghi TOÀN BỘ sample một lần (atomic) - giữ thứ tự thời gian
    flush_log_buffer
    
    ((SAMPLING_COUNT++))

    ((DO_SLEEP)) && sleep "$INTERVAL"

done