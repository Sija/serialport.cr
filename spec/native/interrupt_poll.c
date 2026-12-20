/* Standalone probe only: never replace signal handlers in the spec runner. */
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <unistd.h>
#include "check.h"

static pthread_t target, sender;
static int interruptions;
static int wakeup[2];

static void handler(int signal_number)
{
    (void)signal_number;
}

static void *interrupt_poll(void *arg)
{
    for (int i = 0; i < 10; ++i) {
        usleep(5000);
        CHECK(pthread_kill(target, SIGUSR1) == 0);
    }
    /* Wake only the indefinite poll. The finite one must time out. */
    if (arg)
        CHECK(write(wakeup[1], "x", 1) == 1);
    return NULL;
}

void start_interrupts(int indefinite)
{
    /* A broken infinite wait must not hang CI. */
    signal(SIGALRM, SIG_DFL);
    alarm(3);
    struct sigaction action = {0};
    action.sa_handler = handler;
    sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGUSR1, &action, NULL) == 0);
    sigset_t signals;
    sigemptyset(&signals);
    sigaddset(&signals, SIGUSR1);
    sigaddset(&signals, SIGALRM);
    CHECK(pthread_sigmask(SIG_UNBLOCK, &signals, NULL) == 0);
    interruptions = 0;
    if (indefinite)
        CHECK(pipe(wakeup) == 0);
    target = pthread_self();
    CHECK(pthread_create(&sender, NULL, interrupt_poll, indefinite ? wakeup : NULL) == 0);
}

int interrupted_poll(int ms)
{
    CHECK(ms == -1 || ms > 0);
    struct pollfd fd = {wakeup[0], POLLIN, 0};
    int rc = ms == -1 ? poll(&fd, 1, ms) : poll(NULL, 0, ms);
    if (rc > 0) {
        char byte;
        CHECK(ms == -1 && (fd.revents & POLLIN));
        CHECK(read(fd.fd, &byte, 1) == 1 && byte == 'x');
        CHECK(close(wakeup[0]) == 0);
        CHECK(close(wakeup[1]) == 0);
    }
    if (rc < 0 && errno == EINTR)
        ++interruptions;
    return rc;
}

int finish_interrupts(void)
{
    CHECK(pthread_join(sender, NULL) == 0);
    alarm(0);
    return interruptions;
}
