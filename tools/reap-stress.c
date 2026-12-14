/* platform: host-agnostic -- POSIX C99 and pthreads; built with clang22 for the 10.9 guest, and with any cc
 *           for a host-side check of the harness itself.
 *   usage: reap-stress [-w workers] [-s seconds] [-t hang-seconds] [-m thread|poll|sigchld] [-k exec|fork]
 *                      [-r resend-ms] [-g term|alt]
 *   out:   one line per worker, "reap-stress: worker N: I children, H hangs, max reap M ms"; for each child
 *          not reaped within hang-seconds of its signal, a HANG line and ps's view of it; with -r, a RESENT line
 *          for each child the same signal had to be sent to again after resend-ms; exit 1 on any hang
 *
 * QUEUE 241: in the 10.9 guest a signalled child is sometimes never reaped and waitpid sticks. Each worker
 * forks a child, signals it (SIGTERM, then SIGKILL, alternately) after a short random delay, and reaps it the
 * way the hanging tests do: thread is asyncio's threaded watcher (a thread blocked in waitpid(pid, 0)), poll is
 * multiprocessing's popen_fork (waitpid WNOHANG in a loop), sigchld reaps from a SIGCHLD wakeup. The guest loses
 * a SIGTERM sent while a child execs (run 49255330065); -r asks whether sending it once more always gets there,
 * and -g term sends only SIGTERM, since SIGKILL was never lost. */
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum mode { M_THREAD, M_POLL, M_SIGCHLD };
enum kind { K_EXEC, K_FORK };

static enum mode mode = M_THREAD;
static enum kind kind = K_EXEC;
static int hang_s = 20;
static int term_only = 0;
static int sigchld_pipe[2];

static double now_ms(void) {
  struct timeval tv;
  gettimeofday(&tv, NULL);
  return tv.tv_sec * 1000.0 + tv.tv_usec / 1000.0;
}

static pid_t spawn(void) {
  pid_t pid = fork();
  if (pid == 0) {
    /* the harness's own check: a child that ignores SIGTERM is never reaped after one, which must read as a hang */
    if (getenv("REAP_STRESS_CHECK_IGNORE_TERM")) signal(SIGTERM, SIG_IGN);
    /* and one that loses only the first: the -r resend must reap it */
    if (getenv("REAP_STRESS_CHECK_IGNORE_FIRST_TERM")) { signal(SIGTERM, SIG_IGN); usleep(300000); signal(SIGTERM, SIG_DFL); }
    if (kind == K_EXEC) {
      execl("/bin/sleep", "sleep", "30", (char *)NULL);
      _exit(127);
    }
    for (;;) pause();
  }
  return pid;
}

struct waiter {
  pid_t pid;
  int done;
  pthread_mutex_t mu;
  pthread_cond_t cv;
};

static void *wait_thread(void *arg) {
  struct waiter *w = arg;
  int st;
  pid_t r;
  do r = waitpid(w->pid, &st, 0); while (r < 0 && errno == EINTR);
  pthread_mutex_lock(&w->mu);
  w->done = 1;
  pthread_cond_signal(&w->cv);
  pthread_mutex_unlock(&w->mu);
  return NULL;
}

static void on_sigchld(int sig) {
  int e = errno;
  (void)sig;
  (void)!write(sigchld_pipe[1], "c", 1);
  errno = e;
}

static void report_hang(int worker, pid_t pid, int sig) {
  char cmd[160];
  printf("reap-stress: worker %d: HANG: child %d, sent signal %d, not reaped after %d s; kill(pid, 0) says %s\n",
         worker, (int)pid, sig, hang_s, kill(pid, 0) == 0 ? "alive" : strerror(errno));
  fflush(stdout);
  snprintf(cmd, sizeof cmd, "ps -o pid,ppid,stat,flags,etime,time,command -p %d; ps -o pid,ppid,stat,flags,etime,time,command -p %d",
           (int)pid, (int)getpid());
  (void)!system(cmd);
  fflush(stdout);
}

/* the -r probe: when the child is not reaped resend_ms after its signal, the same signal goes once more */
static int resend_ms = 0;

static void ms_to_ts(double ms, struct timespec *ts) {
  ts->tv_sec = (time_t)(ms / 1000.0);
  ts->tv_nsec = (long)((ms - ts->tv_sec * 1000.0) * 1e6);
}

/* 1 when reaped within hang_s; 0 when not (the child, and any waiter thread, are abandoned). *resent says
   whether the -r probe signalled the child a second time */
static int reap(pid_t pid, int sig, double *ms, int *resent) {
  double start = now_ms(), deadline = start + hang_s * 1000.0, again = resend_ms ? start + resend_ms : 0;
  int st;
  *resent = 0;
#define RESEND_DUE() (again && !*resent && now_ms() >= again)
#define RESEND() do { kill(pid, sig); *resent = 1; } while (0)
  if (mode == M_THREAD) {
    struct waiter *w;
    pthread_t t;
    struct timespec ts;
    int done;
    w = calloc(1, sizeof *w);
    w->pid = pid;
    pthread_mutex_init(&w->mu, NULL);
    pthread_cond_init(&w->cv, NULL);
    pthread_create(&t, NULL, wait_thread, w);
    pthread_mutex_lock(&w->mu);
    while (!w->done) {
      ms_to_ts(again && !*resent ? again : deadline, &ts);
      if (pthread_cond_timedwait(&w->cv, &w->mu, &ts) == ETIMEDOUT) {
        if (RESEND_DUE()) RESEND();
        else if (now_ms() >= deadline) break;
      }
    }
    done = w->done;
    pthread_mutex_unlock(&w->mu);
    if (!done) { pthread_detach(t); return 0; }
    pthread_join(t, NULL);
    free(w);
  } else if (mode == M_POLL) {
    for (;;) {
      pid_t r = waitpid(pid, &st, WNOHANG);
      if (r == pid) break;
      if (now_ms() > deadline) return 0;
      if (RESEND_DUE()) RESEND();
      usleep(1000);
    }
  } else {
    for (;;) {
      fd_set fds;
      struct timeval tv = {0, 100000};
      char buf[64];
      pid_t r = waitpid(pid, &st, WNOHANG);
      if (r == pid) break;
      if (now_ms() > deadline) return 0;
      if (RESEND_DUE()) RESEND();
      FD_ZERO(&fds);
      FD_SET(sigchld_pipe[0], &fds);
      if (select(sigchld_pipe[0] + 1, &fds, NULL, NULL, &tv) > 0) (void)!read(sigchld_pipe[0], buf, sizeof buf);
    }
  }
#undef RESEND_DUE
#undef RESEND
  *ms = now_ms() - start;
  return 1;
}

static int worker(int n, int seconds) {
  double end = now_ms() + seconds * 1000.0, max_ms = 0, ms;
  long children = 0, resends = 0, rescued = 0;
  int hangs = 0, i, st, resent;
  pid_t hung[3];
  srand((unsigned)(getpid() ^ (int)now_ms()));
  if (mode == M_SIGCHLD) {
    struct sigaction sa;
    if (pipe(sigchld_pipe) != 0) return 2;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_sigchld;
    sa.sa_flags = SA_RESTART;
    sigaction(SIGCHLD, &sa, NULL);
  }
  while (now_ms() < end && hangs < 3) {
    int sig = (term_only || !(children & 1)) ? SIGTERM : SIGKILL;
    pid_t pid = spawn();
    if (pid < 0) { usleep(10000); continue; }
    usleep((useconds_t)(rand() % 20000));
    kill(pid, sig);
    if (reap(pid, sig, &ms, &resent)) {
      if (ms > max_ms) max_ms = ms;
      if (resent) {
        resends++; rescued++;
        printf("reap-stress: worker %d: RESENT: child %d, signal %d not reaped after %d ms; the second one reaped it in %.0f ms\n",
               n, (int)pid, sig, resend_ms, ms - resend_ms);
        fflush(stdout);
      }
    } else {
      if (resent) resends++;
      hung[hangs++] = pid;
      report_hang(n, pid, sig);
    }
    children++;
  }
  /* a hung child gets SIGKILL before the worker goes, so none outlives the run; whether even that reaps it is
     the next thing to know */
  for (i = 0; i < hangs; i++) {
    double give_up = now_ms() + hang_s * 1000.0;
    pid_t r = 0;
    kill(hung[i], SIGKILL);
    while (now_ms() < give_up && (r = waitpid(hung[i], &st, WNOHANG)) == 0) usleep(10000);
    printf("reap-stress: worker %d: hung child %d after SIGKILL: %s\n", n, (int)hung[i],
           r == hung[i] ? "reaped" : r < 0 ? "already reaped by its waiter" : "still not reaped");
  }
  printf("reap-stress: worker %d: %ld children, %d hangs, max reap %.0f ms, %ld resent, %ld rescued by the resend\n",
         n, children, hangs, max_ms, resends, rescued);
  fflush(stdout);
  return hangs ? 1 : 0;
}

int main(int argc, char **argv) {
  int workers = 4, seconds = 60, c, i, failed = 0, st;
  while ((c = getopt(argc, argv, "w:s:t:m:k:r:g:")) != -1) {
    switch (c) {
    case 'w': workers = atoi(optarg); break;
    case 's': seconds = atoi(optarg); break;
    case 't': hang_s = atoi(optarg); break;
    case 'm':
      if (!strcmp(optarg, "thread")) mode = M_THREAD;
      else if (!strcmp(optarg, "poll")) mode = M_POLL;
      else if (!strcmp(optarg, "sigchld")) mode = M_SIGCHLD;
      else { fprintf(stderr, "reap-stress: -m thread|poll|sigchld\n"); return 2; }
      break;
    case 'r': resend_ms = atoi(optarg); break;
    case 'g':
      if (!strcmp(optarg, "term")) term_only = 1;
      else if (!strcmp(optarg, "alt")) term_only = 0;
      else { fprintf(stderr, "reap-stress: -g term|alt\n"); return 2; }
      break;
    case 'k':
      if (!strcmp(optarg, "exec")) kind = K_EXEC;
      else if (!strcmp(optarg, "fork")) kind = K_FORK;
      else { fprintf(stderr, "reap-stress: -k exec|fork\n"); return 2; }
      break;
    default:
      fprintf(stderr, "usage: reap-stress [-w workers] [-s seconds] [-t hang-seconds] [-m thread|poll|sigchld] [-k exec|fork] [-r resend-ms] [-g term|alt]\n");
      return 2;
    }
  }
  printf("reap-stress: %d workers, %d s, hang after %d s, mode %s, children %s, signals %s, resend after %d ms\n",
         workers, seconds, hang_s, mode == M_THREAD ? "thread" : mode == M_POLL ? "poll" : "sigchld",
         kind == K_EXEC ? "exec" : "fork", term_only ? "SIGTERM" : "SIGTERM and SIGKILL in turn", resend_ms);
  fflush(stdout);
  for (i = 0; i < workers; i++)
    if (fork() == 0) _exit(worker(i, seconds));
  for (i = 0; i < workers; i++)
    if (wait(&st) > 0 && !(WIFEXITED(st) && WEXITSTATUS(st) == 0)) failed = 1;
  return failed;
}
