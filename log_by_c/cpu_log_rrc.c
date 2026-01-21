#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <dirent.h>
#include <fcntl.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <signal.h>
#include <errno.h>

#define PROCESS_NAME "cu_rrc"
#define LOG_DIR "./logs"
#define LOG_FILE "./logs/cpu_log_rrc.log"

#define LEFT_WIDTH 60

#define MAX_LOG_FILES 30
#define MAX_SAMPLING_COUNT 100000
#define TIME_CHECK_OLD_LOGS 5

static int sampling_count = 0;
static int rotate_count = 0;
static char log_begin_time[32];

static unsigned long long last_cpu_total = 0;
static unsigned long long last_cpu_idle = 0;

/* ================= TIME ================= */

static void now_ms(char *buf, size_t sz) {
    struct timespec ts;
    struct tm tm;
    clock_gettime(CLOCK_REALTIME, &ts);
    localtime_r(&ts.tv_sec, &tm);
    snprintf(buf, sz, "%04d-%02d-%02d %02d:%02d:%02d.%03ld",
             tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
             tm.tm_hour, tm.tm_min, tm.tm_sec,
             ts.tv_nsec / 1000000);
}

static void hms_only(char *buf, size_t sz) {
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    snprintf(buf, sz, "%02dh%02dm%02ds", tm.tm_hour, tm.tm_min, tm.tm_sec);
}

static void ymd_format(char *buf, size_t sz) {
    time_t t = time(NULL);
    struct tm tm;
    localtime_r(&t, &tm);
    snprintf(buf, sz, "%04d.%02d.%02d",
             tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday);
}

/* ================= DAEMON ================= */

static void daemonize(void) {
    if (fork() > 0) exit(0);
    setsid();
    if (fork() > 0) exit(0);
    close(STDIN_FILENO);
    close(STDOUT_FILENO);
    close(STDERR_FILENO);
}

/* ================= CPU & MEM ================= */

static void read_system_info(double *cpu_used,
                             long *mem_used,
                             long *mem_total)
{
    FILE *f;
    char line[256];

    /* CPU */
    f = fopen("/proc/stat", "r");
    if (!f) {
        *cpu_used = 0.0;
        *mem_used = *mem_total = 0;
        return;
    }
    if (!fgets(line, sizeof(line), f)) {
        fclose(f);
        *cpu_used = 0.0;
        *mem_used = *mem_total = 0;
        return;
    }
    fclose(f);

    unsigned long long user, nice, sys, idle;
    sscanf(line, "cpu %llu %llu %llu %llu",
           &user, &nice, &sys, &idle);

    unsigned long long total = user + nice + sys + idle;

    if (last_cpu_total) {
        unsigned long long d_total = total - last_cpu_total;
        unsigned long long d_idle  = idle  - last_cpu_idle;
        if (d_total > 0) {
            *cpu_used = (d_total - d_idle) * 100.0 / d_total;
        } else {
            *cpu_used = 0.0;
        }
    } else {
        *cpu_used = 0.0;
    }

    last_cpu_total = total;
    last_cpu_idle  = idle;

    /* MEM */
    f = fopen("/proc/meminfo", "r");
    if (!f) {
        *mem_used = *mem_total = 0;
        return;
    }
    
    long mem_free = 0;
    *mem_total = 0;
    while (fgets(line, sizeof(line), f)) {
        if (sscanf(line, "MemTotal: %ld", mem_total) == 1) {}
        if (sscanf(line, "MemAvailable: %ld", &mem_free) == 1) {}
    }
    fclose(f);

    *mem_used = (*mem_total - mem_free) / 1024;
    *mem_total /= 1024;
}

/* ================= PROCESS ================= */

static pid_t find_process(void) {
    FILE *p = popen("pgrep -o -f " PROCESS_NAME, "r");
    if (!p) return -1;
    pid_t pid = -1;
    int ret = fscanf(p, "%d", &pid);
    pclose(p);
    return (ret == 1) ? pid : -1;
}

static void read_process_stat(pid_t pid, char *name,
                              double *cpu, double *mem)
{
    char path[64];
    sprintf(path, "/proc/%d/status", pid);
    FILE *f = fopen(path, "r");
    if (!f) {
        strcpy(name, "unknown");
        *cpu = *mem = 0.0;
        return;
    }

    char line[256];
    strcpy(name, "unknown");
    long vm_rss = 0;
    
    while (fgets(line, sizeof(line), f)) {
        if (sscanf(line, "Name: %s", name) == 1) continue;
        if (sscanf(line, "VmRSS: %ld", &vm_rss) == 1) continue;
    }
    fclose(f);

    *mem = vm_rss / 1024.0;  // VmRSS is in kB, convert to MB
    
    // Get CPU% from ps
    char cmd[128];
    sprintf(cmd, "ps -p %d -o %%cpu= 2>/dev/null", pid);
    FILE *p = popen(cmd, "r");
    if (p) {
        if (fscanf(p, "%lf", cpu) != 1) {
            *cpu = 0.0;
        }
        pclose(p);
    } else {
        *cpu = 0.0;
    }
}

/* ================= THREAD ================= */

typedef struct {
    int tid;
    char name[64];
    double cpu;
    double mem;
    unsigned long long last_utime;
    unsigned long long last_stime;
    struct timespec last_timestamp;
} ThreadInfo;

static ThreadInfo saved_threads[256];
static int saved_thread_count = 0;

static long get_hz(void) {
    static long hz = 0;
    if (hz == 0) {
        hz = sysconf(_SC_CLK_TCK);
        if (hz <= 0) hz = 100;  // default
    }
    return hz;
}

static int get_threads(pid_t pid, ThreadInfo *threads, int max_threads) {
    char taskdir[64];
    sprintf(taskdir, "/proc/%d/task", pid);
    DIR *d = opendir(taskdir);
    if (!d) return 0;

    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);

    int count = 0;
    struct dirent *de;
    
    while ((de = readdir(d)) && count < max_threads) {
        if (de->d_name[0] < '0') continue;

        int tid = atoi(de->d_name);
        
        // Read thread stat for CPU
        char statpath[128];
        sprintf(statpath, "%s/%s/stat", taskdir, de->d_name);
        FILE *f = fopen(statpath, "r");
        if (!f) continue;

        char name[64];
        unsigned long long utime, stime;
        if (fscanf(f, "%*d (%[^)]) %*c", name) != 1) {
            fclose(f);
            continue;
        }
        
        // Skip to field 14 (utime) and 15 (stime)
        for (int i = 0; i < 11; i++) {
            if (fscanf(f, "%*s") == EOF) break;
        }
        if (fscanf(f, "%llu %llu", &utime, &stime) != 2) {
            fclose(f);
            continue;
        }
        fclose(f);
        
        // Read thread status for memory
        char statuspath[128];
        sprintf(statuspath, "%s/%s/status", taskdir, de->d_name);
        f = fopen(statuspath, "r");
        long vm_rss = 0;
        if (f) {
            char line[256];
            while (fgets(line, sizeof(line), f)) {
                if (sscanf(line, "VmRSS: %ld", &vm_rss) == 1) break;
            }
            fclose(f);
        }

        threads[count].tid = tid;
        strcpy(threads[count].name, name);
        threads[count].mem = vm_rss / 1024.0;  // kB to MB
        threads[count].last_utime = utime;
        threads[count].last_stime = stime;
        threads[count].last_timestamp = now;
        
        // Calculate CPU% based on delta from previous sample
        threads[count].cpu = 0.0;
        for (int i = 0; i < saved_thread_count; i++) {
            if (saved_threads[i].tid == tid) {
                // Calculate elapsed wall time in seconds
                double elapsed = (now.tv_sec - saved_threads[i].last_timestamp.tv_sec) +
                                (now.tv_nsec - saved_threads[i].last_timestamp.tv_nsec) / 1e9;
                
                if (elapsed > 0) {
                    // Calculate CPU time delta in jiffies
                    unsigned long long delta_jiffies = 
                        (utime + stime) - (saved_threads[i].last_utime + saved_threads[i].last_stime);
                    
                    // Convert jiffies to seconds and calculate percentage
                    long hz = get_hz();
                    double cpu_time = (double)delta_jiffies / hz;
                    threads[count].cpu = (cpu_time / elapsed) * 100.0;
                }
                break;
            }
        }
        
        count++;
    }
    closedir(d);
    
    // Save current threads for next iteration
    memcpy(saved_threads, threads, count * sizeof(ThreadInfo));
    saved_thread_count = count;
    
    return count;
}

/* ================= LOG ROTATE ================= */

static int cmp_log(const void *a, const void *b) {
    return strcmp(*(char **)a, *(char **)b);
}

static void cleanup_old_logs(void) {
    DIR *d = opendir(LOG_DIR);
    if (!d) return;

    char *files[256];
    int n = 0;

    struct dirent *de;
    while ((de = readdir(d)) && n < 256) {
        if (strstr(de->d_name, "cpu_log_rrc_") &&
            strstr(de->d_name, ".log.gz")) {
            files[n++] = strdup(de->d_name);
        }
    }
    closedir(d);

    if (n <= MAX_LOG_FILES) goto cleanup;

    qsort(files, n, sizeof(char *), cmp_log);

    int fd = open(LOG_FILE, O_CREAT | O_WRONLY | O_APPEND, 0644);
    char ts[64];
    now_ms(ts, sizeof(ts));
    dprintf(fd, "%s | Found %d log files (max: %d), deleting %d oldest files...\n",
            ts, n, MAX_LOG_FILES, n - MAX_LOG_FILES);

    for (int i = 0; i < n - MAX_LOG_FILES; i++) {
        char path[256];
        snprintf(path, sizeof(path), "%s/%s", LOG_DIR, files[i]);
        now_ms(ts, sizeof(ts));
        dprintf(fd, "%s | Deleting old log: %s\n", ts, files[i]);
        unlink(path);
    }

    now_ms(ts, sizeof(ts));
    dprintf(fd, "%s | Cleanup complete: deleted %d files, remaining: %d files\n",
            ts, n - MAX_LOG_FILES, MAX_LOG_FILES);
    close(fd);

cleanup:
    for (int i = 0; i < n; i++) free(files[i]);
}

static void rotate_log_if_needed(void) {
    if (sampling_count < MAX_SAMPLING_COUNT) return;

    char end[32], date[32], archive[256];
    hms_only(end, sizeof(end));
    ymd_format(date, sizeof(date));

    snprintf(archive, sizeof(archive),
             LOG_DIR "/cpu_log_rrc_%s_from_%s_to_%s.log",
             date, log_begin_time, end);

    rename(LOG_FILE, archive);
    
    // Gzip in background
    if (fork() == 0) {
        execlp("gzip", "gzip", archive, NULL);
        _exit(0);
    }

    sampling_count = 0;
    strcpy(log_begin_time, end);

    // Write new log header
    int fd = open(LOG_FILE, O_CREAT | O_WRONLY | O_APPEND, 0644);
    char ts[64];
    now_ms(ts, sizeof(ts));
    // dprintf(fd, "===== NEW LOG START interval=%.2fs %s =====\n", 
    //         (argc > 1) ? atof(argv[1]) : 0.5, ts);
    close(fd);
    sampling_count++;

    if (++rotate_count >= TIME_CHECK_OLD_LOGS) {
        rotate_count = 0;
        cleanup_old_logs();
    }
}

/* ================= MAIN ================= */

int main(int argc, char **argv) {
    double interval = (argc > 1) ? atof(argv[1]) : 0.5;
    if (interval <= 0) interval = 0.5;

    mkdir(LOG_DIR, 0755);
    daemonize();

    hms_only(log_begin_time, sizeof(log_begin_time));

    // Write initial log header
    int fd = open(LOG_FILE, O_CREAT | O_WRONLY | O_APPEND, 0644);
    char ts[64];
    now_ms(ts, sizeof(ts));
    dprintf(fd, "===== START THREAD MONITOR %s =====\n", ts);
    close(fd);

    while (1) {
        rotate_log_if_needed();

        pid_t pid = find_process();
        now_ms(ts, sizeof(ts));

        fd = open(LOG_FILE, O_CREAT | O_WRONLY | O_APPEND, 0644);

        if (pid <= 0) {
            char msg[128];
            snprintf(msg, sizeof(msg), "%s | SYS process not found", ts);
            dprintf(fd, "%-*s |\n", LEFT_WIDTH, msg);
            close(fd);
            goto sleep;
        }

        // Check if process still alive
        char proc_path[64];
        sprintf(proc_path, "/proc/%d", pid);
        if (access(proc_path, F_OK) != 0) {
            pid = find_process();
            if (pid <= 0) {
                char msg[128];
                snprintf(msg, sizeof(msg), "%s | SYS process not found", ts);
                dprintf(fd, "%-*s |\n", LEFT_WIDTH, msg);
                close(fd);
                goto sleep;
            }
        }

        double sys_cpu, proc_cpu = 0, mem_mb;
        long mem_used, mem_total;
        char pname[64];

        read_system_info(&sys_cpu, &mem_used, &mem_total);
        read_process_stat(pid, pname, &proc_cpu, &mem_mb);

        char left_part[128];
        snprintf(left_part, sizeof(left_part),
                 "%s | SYS cpu=%.2f%% mem=%ld/%ldMB",
                 ts, sys_cpu, mem_used, mem_total);

        dprintf(fd, "%-*s | PROCESS pid=%d name=%s cpu=%.0f%% mem=%.2fMB\n",
                LEFT_WIDTH, left_part, pid, pname, proc_cpu, mem_mb);

        // Get and log threads
        ThreadInfo threads[256];
        int thread_count = get_threads(pid, threads, 256);

        for (int i = 0; i < thread_count; i++) {
            dprintf(fd, "%-*s |   ├─ TID %d name=%s cpu=%.0f%% mem=%.2fMB\n",
                    LEFT_WIDTH, "", threads[i].tid, threads[i].name,
                    threads[i].cpu, threads[i].mem);
        }

        dprintf(fd, "%-*s |----------------------------------------------\n",
                LEFT_WIDTH, "");

        close(fd);
        sampling_count++;

sleep:
        struct timespec ts_sleep = {
            .tv_sec = (time_t)interval,
            .tv_nsec = (interval - (time_t)interval) * 1e9
        };
        nanosleep(&ts_sleep, NULL);
    }

    return 0;
}