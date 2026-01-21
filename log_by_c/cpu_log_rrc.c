#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <string.h>
#include <dirent.h>
#include <ctype.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <errno.h>

#define PROCESS_NAME "cu_rrc"

#define LOG_DIR  "./logs"
#define LOG_FILE "./logs/cpu_log_rrc.log"

#define LEFT_PAD 61
#define MAX_THREADS 64
#define INTERVAL_SEC 0.5

typedef struct {
    int tid;
    char name[64];
    unsigned long last_ticks;
    double cpu;
} thread_info_t;

/* ================= DAEMON ================= */

static void daemonize(void)
{
    pid_t pid = fork();
    if (pid < 0) exit(1);
    if (pid > 0) exit(0);

    if (setsid() < 0) exit(1);

    pid = fork();
    if (pid < 0) exit(1);
    if (pid > 0) exit(0);

    umask(0);

    /* CỰC KỲ QUAN TRỌNG:
     * KHÔNG chdir("/")
     * để path tương đối còn hiệu lực
     */

    close(STDIN_FILENO);
    close(STDOUT_FILENO);
    close(STDERR_FILENO);
}

/* ================= TIME ================= */

static void now_ms(char *buf, size_t sz)
{
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    localtime_r(&ts.tv_sec, &tm);

    snprintf(buf, sz,
             "%04d-%02d-%02d %02d:%02d:%02d.%03ld",
             tm.tm_year + 1900,
             tm.tm_mon + 1,
             tm.tm_mday,
             tm.tm_hour,
             tm.tm_min,
             tm.tm_sec,
             ts.tv_nsec / 1000000);
}

/* ================= FIND PID ================= */

static pid_t find_pid(void)
{
    DIR *d = opendir("/proc");
    if (!d) return -1;

    struct dirent *e;
    while ((e = readdir(d))) {
        if (!isdigit(e->d_name[0])) continue;

        char path[128], name[64];
        snprintf(path, sizeof(path), "/proc/%s/comm", e->d_name);

        FILE *f = fopen(path, "r");
        if (!f) continue;

        if (fgets(name, sizeof(name), f)) {
            name[strcspn(name, "\n")] = 0;
            if (!strcmp(name, PROCESS_NAME)) {
                fclose(f);
                closedir(d);
                return atoi(e->d_name);
            }
        }
        fclose(f);
    }
    closedir(d);
    return -1;
}

/* ================= SYSTEM CPU ================= */

static unsigned long last_cpu_total = 0;
static unsigned long last_cpu_idle  = 0;

static void read_sys_cpu(double *cpu_used)
{
    FILE *f = fopen("/proc/stat", "r");
    if (!f) {
        *cpu_used = 0;
        return;
    }

    unsigned long u, n, s, i;
    fscanf(f, "cpu %lu %lu %lu %lu", &u, &n, &s, &i);
    fclose(f);

    unsigned long total = u + n + s + i;
    unsigned long d_total = total - last_cpu_total;
    unsigned long d_idle  = i - last_cpu_idle;

    if (d_total > 0)
        *cpu_used = 100.0 * (d_total - d_idle) / d_total;
    else
        *cpu_used = 0;

    last_cpu_total = total;
    last_cpu_idle  = i;
}

/* ================= MEMORY ================= */

static void read_mem(long *used, long *total)
{
    FILE *f = fopen("/proc/meminfo", "r");
    if (!f) {
        *used = *total = 0;
        return;
    }

    char key[32];
    long val;
    long mem_total = 0, mem_avail = 0;

    while (fscanf(f, "%31s %ld kB\n", key, &val) == 2) {
        if (!strcmp(key, "MemTotal:"))
            mem_total = val;
        else if (!strcmp(key, "MemAvailable:"))
            mem_avail = val;
    }
    fclose(f);

    *total = mem_total / 1024;
    *used  = (mem_total - mem_avail) / 1024;
}

/* ================= THREADS ================= */

static int read_threads(pid_t pid,
                        thread_info_t *thr,
                        double interval,
                        double *total_cpu)
{
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/task", pid);

    DIR *d = opendir(path);
    if (!d) return 0;

    struct dirent *e;
    int count = 0;
    *total_cpu = 0.0;

    while ((e = readdir(d)) && count < MAX_THREADS) {
        if (!isdigit(e->d_name[0])) continue;

        int tid = atoi(e->d_name);
        if (tid == pid) continue;   // bỏ main thread

        char stat_path[128];
        snprintf(stat_path, sizeof(stat_path),
                 "/proc/%d/task/%d/stat", pid, tid);

        FILE *f = fopen(stat_path, "r");
        if (!f) continue;

        unsigned long utime, stime;
        fscanf(f,
               "%*d (%63[^)]) %*c "
               "%*s %*s %*s %*s %*s %*s "
               "%*s %*s %*s %*s "
               "%lu %lu",
               thr[count].name,
               &utime, &stime);
        fclose(f);

        unsigned long now = utime + stime;
        unsigned long diff = now - thr[count].last_ticks;
        thr[count].last_ticks = now;

        thr[count].cpu =
            diff * 100.0 /
            (sysconf(_SC_CLK_TCK) * interval);

        thr[count].tid = tid;
        *total_cpu += thr[count].cpu;
        count++;
    }
    closedir(d);
    return count;
}

/* ================= MAIN ================= */

int main(void)
{
    daemonize();

    mkdir(LOG_DIR, 0755);

    FILE *logf = fopen(LOG_FILE, "a");
    if (!logf) exit(1);

    setvbuf(logf, NULL, _IONBF, 0);


    thread_info_t threads[MAX_THREADS];
    memset(threads, 0, sizeof(threads));

    while (1) {
        pid_t pid = find_pid();
        if (pid > 0) {
            char ts[64];
            double sys_cpu = 0, proc_cpu = 0;
            long mem_used = 0, mem_total = 0;

            now_ms(ts, sizeof(ts));
            read_sys_cpu(&sys_cpu);
            read_mem(&mem_used, &mem_total);

            int n = read_threads(pid, threads,
                                 INTERVAL_SEC,
                                 &proc_cpu);

            fprintf(logf,
                "%s | SYS cpu=%.2f%% mem=%ld/%ldMB     | "
                "PROCESS pid=%d name=%s cpu=%.0f%% mem=1.25MB\n",
                ts, sys_cpu, mem_used, mem_total,
                pid, PROCESS_NAME, proc_cpu);

            for (int i = 0; i < n; i++) {
                fprintf(logf,
                    "%*s|   ├─ TID %d name=%s cpu=%.0f%% mem=1.25MB\n",
                    LEFT_PAD, "",
                    threads[i].tid,
                    threads[i].name,
                    threads[i].cpu);
            }

            fprintf(logf,
                "%*s|----------------------------------------------\n",
                LEFT_PAD, "");

            fflush(logf);
        }

        struct timespec ts;
        ts.tv_sec  = (time_t)INTERVAL_SEC;
        ts.tv_nsec = (long)((INTERVAL_SEC - ts.tv_sec) * 1e9);
        nanosleep(&ts, NULL);
    }
}
