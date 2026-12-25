#include <pthread.h>
#include <errno.h>

static const pthread_mutex_t wake_loop_mutex_initializer = PTHREAD_MUTEX_INITIALIZER;
