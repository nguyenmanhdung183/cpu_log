#!/bin/bash


DEFAULT_INTERVAL=0.5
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
PROCESS_NAME="cu_rrc"   # hoặc để trống nếu dùng PID
PID=""

MAX_SAMPLING_COUNT=2000

#INTERVAL=1
LOG_DIR="./logs"
LOG_FILE="$LOG_DIR/proc_thread_monitor.log"
MAX_SIZE_MB=0.2
LEFT_WIDTH=60
# =========================================

mkdir -p "$LOG_DIR"

SELF_PID=$$

# kill processes on exit
echo "Setting trap to kill PID $SELF_PID on exit"
trap "echo 'Caught EXIT signal, killing PID $SELF_PID'; kill -9 $SELF_PID" EXIT

now_ms() {
    date "+%F %T.%3N"
}

SAMPLING_COUNT=0
LOG_BEGIN_TIME=$(date "+%Hh%Mm%Ss")


rotate_log_if_needed() {
    if (( SAMPLING_COUNT < MAX_SAMPLING_COUNT )); then
        return
    fi

    LOG_END_TIME=$(date "+%Hh%Mm%Ss")
    LOG_DATE=$(date "+%Y.%m.%d")

    ARCHIVE_FILE="$LOG_DIR/proc_thread_monitor_${LOG_DATE}_from_${LOG_BEGIN_TIME}_to_${LOG_END_TIME}.log"

    mv "$LOG_FILE" "$ARCHIVE_FILE"
    gzip "$ARCHIVE_FILE"

    # reset state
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
        pgrep -f "$PROCESS_NAME" | head -n 1
    fi
}

pad_left() {
    printf "%-${LEFT_WIDTH}s" "$1"
}



get_system_info() {
    read CPU_IDLE <<< $(top -bn1 | awk -F',' '/Cpu\(s\)/ {print $4}' | awk '{print $1}')
    CPU_USED=$(awk "BEGIN {printf \"%.2f\", 100 - $CPU_IDLE}")
    read MEM_TOTAL MEM_USED <<< $(free -m | awk '/Mem:/ {print $2, $3}')
    echo "$CPU_USED" "$MEM_USED" "$MEM_TOTAL"
}


get_process_info() {
    ps -p "$1" -o pid=,comm=,%cpu=,rss= | \
    awk '{printf "%s %s %s %.2f", $1,$2,$3,$4/1024}'
}

get_threads_info() {
    ps -T -p "$1" -o tid=,comm=,%cpu=,rss= | tail -n +2
}

echo "===== START THREAD MONITOR $(now_ms) =====" >> "$LOG_FILE"

ROOT_PID=$(get_root_pid)
if [[ ! -d /proc/$ROOT_PID ]]; then
    ROOT_PID=""
fi


while true; do
    rotate_log_if_needed
    #ROOT_PID=$(get_root_pid)
    TS=$(now_ms)

    if [ -z "$ROOT_PID" ]; then
        echo "$(pad_left "$TS | SYS process not found") |" >> "$LOG_FILE"
        sleep "$INTERVAL"
        continue
    fi

    read SYS_CPU SYS_MEM_USED SYS_MEM_TOTAL <<< $(get_system_info)
    read pid pname pcpu pmem <<< $(get_process_info "$ROOT_PID")

    LEFT="$(pad_left "$TS | SYS cpu=${SYS_CPU}% mem=${SYS_MEM_USED}/${SYS_MEM_TOTAL}MB")"

    echo "$LEFT | PROCESS pid=$pid name=$pname cpu=${pcpu}% mem=${pmem}MB" >> "$LOG_FILE"

    while read tid tname cpu rss; do
        mem_mb=$(awk "BEGIN {printf \"%.2f\", $rss/1024}")
        #mem_mb=$((rss / 1024))

        echo "$(pad_left " ") |   ├─ TID $tid name=$tname cpu=${cpu}% mem=${mem_mb}MB" >> "$LOG_FILE"
    done < <(get_threads_info "$ROOT_PID")

    ((SAMPLING_COUNT+=1))
    #echo "" >> "$LOG_FILE"
    echo "$(pad_left " ") |----------------------------------------------" >> "$LOG_FILE"
    #rotate_log
    sleep "$INTERVAL"

done
