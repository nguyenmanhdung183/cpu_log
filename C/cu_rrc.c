// tao load fake cpu
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <pthread.h>
#include <signal.h>
#include <sys/prctl.h>
#include <math.h>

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

// /* Thread giả lập CPU */
// void *cpu_worker(void *arg)
// {
//     long id = (long)arg;
//     volatile unsigned long long i = 0;

//     // Đặt tên thread
//     char tname[16];
//     snprintf(tname, sizeof(tname), "cu_rrc_%ld", id);
//     pthread_setname_np(pthread_self(), tname);
//     long x =0;
//     long a = 123456789;
//     long b = 987654321;
//     while (1) {
//         i++;   // CPU busy
//         if (i > 1000000000ULL)
//             i = 0;
//         double y =0;
//         for(int k =0; k<100; k++)
//         {
//             if (i %2000000 ==0)
//             {
//                 // for(int j =0; j<1000; j++)
//                 // {
//                 //     x = (a * b + x) % 1000000007;
//                 //     x = a * b *(id+1)*(i/100123);
//                 //     y = sin(x);
//                 // }
//             }else{
//             x = (a * b + x) % 1000000007;
//             x = a * b *(id+1)*(i/100123);
//             y = sin(x);
//             }
//         }
//         if (i % 999999 == 0) 
//             usleep(500000*(id+5)); // 0.5 giây

//         if(i % 1234567 ==0)
//             printf("Thread %f yielding\n", y); // Nhường CPU
//     }



//     return NULL;
//}



#define BASE_CPU 10      // % CPU cho thread id=0
#define STEP_CPU 10      // mỗi id tăng thêm %
#define PERIOD_US 100000 // 100ms window
void busy_loop(unsigned long long loops)
{
    volatile unsigned long long x = 0;
    for (unsigned long long i = 0; i < loops; i++) {
        x += i;
        x *= 3;
        printf("%d", x);
    }
    
}

void *cpu_worker(void *arg)
{
    long id = (long)arg;

    char tname[16];
    snprintf(tname, sizeof(tname), "cu_rrc_%ld", id);
    pthread_setname_np(pthread_self(), tname);

    int target_cpu = BASE_CPU + id * STEP_CPU;
    if (target_cpu > 100)
        target_cpu = 100;

    int busy_us  = PERIOD_US * target_cpu / 100;
    int sleep_us = PERIOD_US - busy_us;

    while (1) {
        // Busy phase
        busy_loop(500000 + id * 300000);

        // Fine-tune bằng thời gian
        if (busy_us > 0)
            usleep(busy_us);

        // Sleep phase
        if (sleep_us > 0)
            usleep(sleep_us);
    }

    return NULL;
}

int main(void)
{
    pthread_t threads[NUM_THREADS];

    // Chạy ngầm
    //daemonize();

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
