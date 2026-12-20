/* Standalone probe only: never replace signal handlers in the spec runner. */
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <unistd.h>
#include "check.h"

static pthread_t target;
static int interruptions;

static void handler(int signal_number)
{
    (void)signal_number;
}

static void *interrupt_poll(void *arg)
{
    (void)arg;
    for (int i = 0; i < 10; ++i) {
        usleep(5000);
        CHECK(pthread_kill(target, SIGUSR1) == 0);
    }
    return NULL;
}

void start_interrupts(void)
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
    target = pthread_self();
    pthread_t sender;
    CHECK(pthread_create(&sender, NULL, interrupt_poll, NULL) == 0);
    CHECK(pthread_detach(sender) == 0);
}

int interrupted_poll(int ms)
{
    CHECK(ms > 0);
    int rc = poll(NULL, 0, ms);
    if (rc < 0 && errno == EINTR)
        ++interruptions;
    return rc;
}

int interruption_count(void)
{
    return interruptions;
}
