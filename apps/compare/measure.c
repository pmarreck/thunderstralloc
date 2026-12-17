// Measure one fresh executable, optionally feeding a fixed HTTP workload
// to Static Web Server. Only wait4's accounting for the child enters the
// result. The parent owns the load generator and all validation.
#include <arpa/inet.h>
#include <errno.h>
#include <inttypes.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum { clients = 8, max_body = 65536 };
static struct sockaddr_in address;
static unsigned char body[max_body];
static size_t body_len;
static int per_client;

static void check(int ok, const char *what) {
    if (!ok) {
        fprintf(stderr, "%s failed (errno %d)\n", what, errno);
        exit(1);
    }
}

static int prepare(const char *path) {
    FILE *in = fopen(path, "rb");
    check(in != NULL, "open HTTP reference");
    body_len = fread(body, 1, sizeof(body), in);
    check(body_len && fgetc(in) == EOF && !ferror(in), "read HTTP reference");
    fclose(in);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    check(fd >= 0, "socket");
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t len = sizeof(address);
    check(bind(fd, (struct sockaddr *)&address, len) == 0, "bind");
    check(getsockname(fd, (struct sockaddr *)&address, &len) == 0, "getsockname");
    check(listen(fd, clients) == 0, "listen");
    return fd;
}

static int request(int fd) {
    static const char get[] = "GET /payload HTTP/1.1\r\nHost: localhost\r\n\r\n";
    size_t sent = 0;
    while (sent < sizeof(get)-1) {
        ssize_t n = send(fd, get+sent, sizeof(get)-1-sent, 0);
        if (n <= 0) return 0;
        sent += (size_t)n;
    }
    char buf[8192];
    size_t used = 0;
    char *end = NULL;
    while (!end) {
        ssize_t n = recv(fd, buf+used, sizeof(buf)-1-used, 0);
        if (n <= 0) return 0;
        used += (size_t)n;
        buf[used] = '\0';
        end = strstr(buf, "\r\n\r\n");
    }
    if (strncmp(buf, "HTTP/1.1 200 ", 13)) return 0;
    size_t length = 0;
    for (char *line = buf; line < end; line = strstr(line, "\r\n")+2) {
        if (!strncasecmp(line, "Content-Length:", 15)) {
            char *tail;
            length = strtoul(line+15, &tail, 10);
            if (tail != strstr(line, "\r\n")) return 0;
        }
    }
    if (length != body_len) return 0;
    size_t have = used - (size_t)(end+4-buf);
    if (have > body_len || memcmp(end+4, body, have)) return 0;
    while (have < body_len) {
        ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n <= 0 || (size_t)n > body_len-have || memcmp(buf, body+have, (size_t)n)) return 0;
        have += (size_t)n;
    }
    return 1;
}

static void *client(void *unused) {
    (void)unused;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NULL;
    struct timeval limit = { .tv_sec = 60 };
    int ok = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof(limit)) == 0
        && connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0;
    for (int i = 0; ok && i < per_client; i++) ok = request(fd);
    close(fd);
    return ok ? &address : NULL;
}

static int load_server(void) {
    signal(SIGPIPE, SIG_IGN);
    pthread_t workers[clients];
    int started = 0;
    while (started < clients && pthread_create(&workers[started], NULL, client, NULL) == 0) started++;
    int ok = started == clients;
    for (int i = 0; i < started; i++) {
        void *result = NULL;
        if (pthread_join(workers[i], &result) || result == NULL) ok = 0;
    }
    return ok;
}

static int64_t micros(struct timeval t) {
    return (int64_t)t.tv_sec * 1000000 + t.tv_usec;
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fputs("usage: measure STATS [--http BODY REQUESTS_PER_CLIENT PRIVATE_LOG] PROGRAM [ARGS...]\n", stderr);
        return 2;
    }
    int http = !strcmp(argv[2], "--http");
    int fd = -1;
    char **command = argv + 2;
    FILE *audit = NULL;
    if (http) {
        check(argc >= 7, "HTTP arguments");
        command = argv + 6;
        per_client = atoi(argv[4]);
        check(per_client > 0 && per_client <= 100000, "request count");
        fd = prepare(argv[3]);
        audit = fopen(argv[5], "a");
        check(audit != NULL, "open private child log");
    }
    struct timespec started;
    check(clock_gettime(CLOCK_REALTIME, &started) == 0, "start identity");
    pid_t pid = fork();
    check(pid >= 0, "fork");
    if (pid == 0) {
        if (http) {
            fclose(audit);
            char num[32];
            snprintf(num, sizeof(num), "%d", fd);
            check(setenv("LISTEN_FDS_FIRST_FD", num, 1) == 0, "listener descriptor");
            check(setenv("LISTEN_FDS", "1", 1) == 0, "listener count");
            unsetenv("LISTEN_PID");
        }
        execvp(command[0], command);
        perror("exec");
        _exit(127);
    }
    int correct = 1;
    if (http) {
        close(fd);
        correct = load_server();
        // A child PID cannot be reused before wait4 reaps it. Record the
        // exact fork and command privately before requesting clean shutdown.
        fprintf(audit, "SIGTERM child=%ld parent=%ld fork=%jd.%09ld port=%d",
            (long)pid, (long)getpid(), (intmax_t)started.tv_sec, started.tv_nsec, ntohs(address.sin_port));
        for (char **p = command; *p; p++) fprintf(audit, " [%s]", *p);
        fputc('\n', audit);
        check(!ferror(audit) && fclose(audit) == 0, "save private child log");
        check(kill(pid, SIGTERM) == 0 || errno == ESRCH, "server shutdown");
    }
    int status;
    struct rusage cpu;
    pid_t waited;
    do { waited = wait4(pid, &status, 0, &cpu); } while (waited < 0 && errno == EINTR);
    check(waited == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0, "child exit");
    check(correct, "HTTP response");
    if (http) printf("%d responses of %zu bytes\n", clients * per_client, body_len);
    long rss = cpu.ru_maxrss;
#ifdef __APPLE__
    rss /= 1024;
#endif
    FILE *out = fopen(argv[1], "w");
    check(out != NULL, "open stats");
    check(fprintf(out, "%" PRId64 ",%" PRId64 ",%ld\n",
        micros(cpu.ru_utime), micros(cpu.ru_stime), rss) > 0 && fclose(out) == 0, "write stats");
    return 0;
}
