#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <pthread.h>
#include <signal.h>
#include <sys/prctl.h>

#define NUM_THREADS 4

/* Tách khỏi terminal */
static void daemonize(void)
{
    pid_t pid = fork();
    if (pid < 0)
        exit(EXIT_FAILURE);

    if (pid > 0)
        exit(EXIT_SUCCESS);   // parent thoát

    // Tạo session mới
    if (setsid() < 0)
        exit(EXIT_FAILURE);

    // Ignore tín hiệu terminal
    signal(SIGINT, SIG_IGN);
    signal(SIGHUP, SIG_IGN);

    // Đóng stdio (không bị chết khi terminal đóng)
    close(STDIN_FILENO);
    close(STDOUT_FILENO);
    close(STDERR_FILENO);
}

/* Thread giả lập CPU */
void *cpu_worker(void *arg)
{
    long id = (long)arg;
    volatile unsigned long long i = 0;

    // Đặt tên thread
    char tname[16];
    snprintf(tname, sizeof(tname), "cu_rrc_%ld", id);
    pthread_setname_np(pthread_self(), tname);

    while (1) {
        i++;   // CPU busy
        if (i > 1000000000ULL)
            i = 0;
    }

    return NULL;
}

int main(void)
{
    pthread_t threads[NUM_THREADS];

    // Chạy ngầm
    daemonize();

    // Tên tiến trình
    prctl(PR_SET_NAME, "cu_rrc", 0, 0, 0);

    for (long i = 0; i < NUM_THREADS; i++) {
        if (pthread_create(&threads[i], NULL, cpu_worker, (void *)i) != 0) {
            exit(EXIT_FAILURE);
        }
    }

    // Giữ tiến trình sống
    for (int i = 0; i < NUM_THREADS; i++) {
        pthread_join(threads[i], NULL);
    }

    return 0;
}
