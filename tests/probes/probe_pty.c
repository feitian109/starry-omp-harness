#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static int64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static int parse_int(const char *s, int min_v, int max_v, int *out) {
    char *end = NULL;
    errno = 0;
    long v = strtol(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0' || v < min_v || v > max_v) {
        return -1;
    }
    *out = (int)v;
    return 0;
}

static int parse_resize(const char *s, int *cols, int *rows) {
    const char *x = strchr(s, 'x');
    if (!x) {
        x = strchr(s, 'X');
    }
    if (!x || x == s || *(x + 1) == '\0') {
        return -1;
    }
    char cbuf[32];
    size_t clen = (size_t)(x - s);
    if (clen >= sizeof(cbuf)) {
        return -1;
    }
    memcpy(cbuf, s, clen);
    cbuf[clen] = '\0';
    if (parse_int(cbuf, 1, 65535, cols) != 0 || parse_int(x + 1, 1, 65535, rows) != 0) {
        return -1;
    }
    return 0;
}

static int hex_val(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

/* Unescape \n, \r, \t, \\, \xHH in --send payload so shell callers can pass control bytes cleanly. */
static size_t unescape_send(const char *src, uint8_t **out_buf) {
    size_t slen = strlen(src);
    uint8_t *buf = (uint8_t *)malloc(slen + 1);
    if (!buf) {
        return 0;
    }
    size_t j = 0;
    for (size_t i = 0; i < slen; ++i) {
        if (src[i] == '\\' && i + 1 < slen) {
            char nxt = src[++i];
            if (nxt == 'n') buf[j++] = '\n';
            else if (nxt == 'r') buf[j++] = '\r';
            else if (nxt == 't') buf[j++] = '\t';
            else if (nxt == '\\') buf[j++] = '\\';
            else if (nxt == 'x' && i + 2 < slen) {
                int h1 = hex_val(src[i + 1]);
                int h2 = hex_val(src[i + 2]);
                if (h1 >= 0 && h2 >= 0) {
                    buf[j++] = (uint8_t)((h1 << 4) | h2);
                    i += 2;
                } else {
                    buf[j++] = '\\';
                    buf[j++] = 'x';
                }
            } else {
                buf[j++] = '\\';
                buf[j++] = (uint8_t)nxt;
            }
        } else {
            buf[j++] = (uint8_t)src[i];
        }
    }
    *out_buf = buf;
    return j;
}

static void write_stdout_all(const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(STDOUT_FILENO, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        off += (size_t)n;
    }
}

static void usage(const char *argv0) {
    fprintf(stderr,
            "Usage: %s [--cols C] [--rows R] [--send TEXT] [--prompt STR] [--resize C2xR2] "
            "[--sigint-after-ms MS] [--timeout-ms MS] -- <cmd> [args...]\n",
            argv0);
}

/* Strip CSI/OSC escapes into tail buffer for prompt matching against colored TTY prompts. */
static bool feed_prompt_tail(char *tail, size_t cap, size_t *len, int *esc_state,
                             const uint8_t *buf, size_t n, const char *prompt, size_t plen) {
    bool matched = false;
    for (size_t i = 0; i < n; ++i) {
        uint8_t c = buf[i];
        if (*esc_state == 1) {
            if (c == '[') *esc_state = 2;
            else if (c == ']') *esc_state = 3;
            else *esc_state = 0;
            continue;
        }
        if (*esc_state == 2) {
            if (c >= 0x40 && c <= 0x7e) *esc_state = 0;
            continue;
        }
        if (*esc_state == 3) {
            if (c == 0x07) *esc_state = 0;
            else if (c == 0x1b) *esc_state = 4;
            continue;
        }
        if (*esc_state == 4) {
            *esc_state = 0;
            continue;
        }
        if (c == 0x1b) {
            *esc_state = 1;
            continue;
        }
        if (c == '\r') {
            continue;
        }
        if (*len + 1 >= cap) {
            size_t shift = cap / 2;
            memmove(tail, tail + shift, *len - shift);
            *len -= shift;
        }
        tail[(*len)++] = (char)c;
        tail[*len] = '\0';
        if (plen > 0 && *len >= plen && memcmp(tail + (*len - plen), prompt, plen) == 0) {
            *len = 0;
            tail[0] = '\0';
            matched = true;
        }
    }
    return matched;
}

int main(int argc, char **argv) {
    int cols = 80;
    int rows = 24;
    const char *send_arg = NULL;
    const char *prompt_arg = NULL;
    bool do_resize = false;
    int resize_cols = 0;
    int resize_rows = 0;
    int sigint_after_ms = -1;
    int timeout_ms = 10000;

    int i = 1;
    while (i < argc) {
        if (strcmp(argv[i], "--") == 0) {
            ++i;
            break;
        } else if (strcmp(argv[i], "--cols") == 0 && i + 1 < argc) {
            if (parse_int(argv[++i], 1, 65535, &cols) != 0) {
                fprintf(stderr, "Invalid --cols value\n");
                return 2;
            }
        } else if (strcmp(argv[i], "--rows") == 0 && i + 1 < argc) {
            if (parse_int(argv[++i], 1, 65535, &rows) != 0) {
                fprintf(stderr, "Invalid --rows value\n");
                return 2;
            }
        } else if (strcmp(argv[i], "--send") == 0 && i + 1 < argc) {
            send_arg = argv[++i];
        } else if (strcmp(argv[i], "--prompt") == 0 && i + 1 < argc) {
            prompt_arg = argv[++i];
        } else if (strcmp(argv[i], "--resize") == 0 && i + 1 < argc) {
            if (parse_resize(argv[++i], &resize_cols, &resize_rows) != 0) {
                fprintf(stderr, "Invalid --resize value (expected C2xR2)\n");
                return 2;
            }
            do_resize = true;
        } else if (strcmp(argv[i], "--sigint-after-ms") == 0 && i + 1 < argc) {
            if (parse_int(argv[++i], 0, 3600000, &sigint_after_ms) != 0) {
                fprintf(stderr, "Invalid --sigint-after-ms value\n");
                return 2;
            }
        } else if (strcmp(argv[i], "--timeout-ms") == 0 && i + 1 < argc) {
            if (parse_int(argv[++i], 1, 3600000, &timeout_ms) != 0) {
                fprintf(stderr, "Invalid --timeout-ms value\n");
                return 2;
            }
        } else if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
            usage(argv[0]);
            return 0;
        } else {
            fprintf(stderr, "Unknown argument: %s\n", argv[i]);
            usage(argv[0]);
            return 2;
        }
        ++i;
    }

    if (i >= argc) {
        fprintf(stderr, "Missing command after --\n");
        usage(argv[0]);
        return 2;
    }
    char **cmd = &argv[i];

    uint8_t *send_buf = NULL;
    size_t send_len = 0;
    if (send_arg != NULL) {
        send_len = unescape_send(send_arg, &send_buf);
    }

    signal(SIGPIPE, SIG_IGN);

    int master = posix_openpt(O_RDWR | O_NOCTTY);
    if (master < 0) {
        perror("posix_openpt");
        free(send_buf);
        return 1;
    }
    if (grantpt(master) != 0 || unlockpt(master) != 0) {
        perror("grantpt/unlockpt");
        close(master);
        free(send_buf);
        return 1;
    }

    char slave_name[128];
    if (ptsname_r(master, slave_name, sizeof(slave_name)) != 0) {
        perror("ptsname_r");
        close(master);
        free(send_buf);
        return 1;
    }

    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)cols;
    ws.ws_row = (unsigned short)rows;
    (void)ioctl(master, TIOCSWINSZ, &ws);

    pid_t child = fork();
    if (child < 0) {
        perror("fork");
        close(master);
        free(send_buf);
        return 1;
    }

    if (child == 0) {
        close(master);
        if (setsid() < 0) {
            _exit(126);
        }
        int slave = open(slave_name, O_RDWR);
        if (slave < 0) {
            _exit(126);
        }
        if (ioctl(slave, TIOCSCTTY, 0) != 0) {
            _exit(126);
        }
        (void)ioctl(slave, TIOCSWINSZ, &ws);
        if (dup2(slave, STDIN_FILENO) < 0 ||
            dup2(slave, STDOUT_FILENO) < 0 ||
            dup2(slave, STDERR_FILENO) < 0) {
            _exit(126);
        }
        if (slave > STDERR_FILENO) {
            close(slave);
        }
        execvp(cmd[0], cmd);
        _exit(127);
    }

    int mflags = fcntl(master, F_GETFL, 0);
    if (mflags >= 0) {
        (void)fcntl(master, F_SETFL, mflags | O_NONBLOCK);
    }

    int64_t start_ms = monotonic_ms();
    int64_t deadline_ms = start_ms + (int64_t)timeout_ms;
    int64_t send_at_ms = start_ms + (timeout_ms > 200 ? 80 : 20);
    int64_t resize_at_ms = start_ms + (timeout_ms > 300 ? 150 : 40);
    int64_t sigint_at_ms = (sigint_after_ms >= 0) ? (start_ms + (int64_t)sigint_after_ms) : -1;

    size_t send_off = 0;
    size_t line_end = 0;
    size_t prompt_len = prompt_arg ? strlen(prompt_arg) : 0;
    bool prompt_ready = (prompt_arg == NULL);
    char ptail[256] = "";
    size_t ptail_len = 0;
    int p_esc_state = 0;
    bool resize_sent = !do_resize;
    bool sigint_sent = (sigint_at_ms < 0);
    bool child_exited = false;
    bool timed_out = false;
    int child_status = 0;

    size_t total_read = 0;
    size_t total_written = 0;
    int active_cols = cols;
    int active_rows = rows;

    for (;;) {
        int64_t now = monotonic_ms();

        if (!resize_sent && now >= resize_at_ms) {
            struct winsize nws;
            memset(&nws, 0, sizeof(nws));
            nws.ws_col = (unsigned short)resize_cols;
            nws.ws_row = (unsigned short)resize_rows;
            if (ioctl(master, TIOCSWINSZ, &nws) == 0) {
                active_cols = resize_cols;
                active_rows = resize_rows;
            }
            resize_sent = true;
        }

        if (!sigint_sent && now >= sigint_at_ms) {
            uint8_t ctrl_c = 0x03;
            ssize_t wn = write(master, &ctrl_c, 1);
            if (wn == 1) {
                total_written += 1;
            }
            /* If child disabled ISIG (raw TUI), also deliver SIGINT to process group. */
            struct termios tio;
            if (tcgetattr(master, &tio) == 0 && !(tio.c_lflag & ISIG)) {
                (void)kill(-child, SIGINT);
            }
            sigint_sent = true;
        }

        bool want_write = false;
        if (send_buf != NULL && send_off < send_len) {
            if (prompt_arg != NULL) {
                if (prompt_ready && line_end <= send_off) {
                    line_end = send_off;
                    while (line_end < send_len && send_buf[line_end] != '\n') {
                        ++line_end;
                    }
                    if (line_end < send_len && send_buf[line_end] == '\n') {
                        send_buf[line_end] = '\r';
                        ++line_end;
                    }
                }
                want_write = prompt_ready && (send_off < line_end);
            } else {
                want_write = (now >= send_at_ms);
            }
        }

        int64_t wait_ms = deadline_ms - now;
        if (wait_ms <= 0) {
            timed_out = true;
            break;
        }
        if (send_buf != NULL && send_off < send_len && now < send_at_ms) {
            int64_t d = send_at_ms - now;
            if (d < wait_ms) wait_ms = d;
        }
        if (!resize_sent && now < resize_at_ms) {
            int64_t d = resize_at_ms - now;
            if (d < wait_ms) wait_ms = d;
        }
        if (!sigint_sent && now < sigint_at_ms) {
            int64_t d = sigint_at_ms - now;
            if (d < wait_ms) wait_ms = d;
        }
        if (wait_ms > 50) {
            wait_ms = 50;
        }

        struct pollfd pfd;
        pfd.fd = master;
        pfd.events = POLLIN | (want_write ? POLLOUT : 0);
        pfd.revents = 0;

        int pr = poll(&pfd, 1, (int)wait_ms);
        if (pr < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }

        if (pr > 0) {
            if (pfd.revents & POLLOUT) {
                size_t chunk_end = (prompt_arg != NULL) ? line_end : send_len;
                if (chunk_end > send_off) {
                    ssize_t wn = write(master, send_buf + send_off, chunk_end - send_off);
                    if (wn > 0) {
                        send_off += (size_t)wn;
                        total_written += (size_t)wn;
                        if (prompt_arg != NULL && send_off >= line_end) {
                            prompt_ready = false;
                        }
                    }
                }
            }
            if (pfd.revents & (POLLIN | POLLHUP)) {
                uint8_t rbuf[4096];
                bool eof_hit = false;
                for (;;) {
                    ssize_t rn = read(master, rbuf, sizeof(rbuf));
                    if (rn > 0) {
                        total_read += (size_t)rn;
                        write_stdout_all(rbuf, (size_t)rn);
                        if (prompt_arg != NULL &&
                            feed_prompt_tail(ptail, sizeof(ptail), &ptail_len, &p_esc_state,
                                             rbuf, (size_t)rn, prompt_arg, prompt_len)) {
                            prompt_ready = true;
                        }
                    } else if (rn == 0) {
                        eof_hit = true;
                        break;
                    } else {
                        if (errno == EAGAIN || errno == EWOULDBLOCK) {
                            break;
                        }
                        /* EIO is normal on Linux PTY master when slave closes. */
                        eof_hit = true;
                        break;
                    }
                }
                if (eof_hit) {
                    break;
                }
            }
        }

        if (!child_exited) {
            pid_t wr = waitpid(child, &child_status, WNOHANG);
            if (wr == child) {
                child_exited = true;
                /* Drain any trailing PTY output briefly before breaking. */
                uint8_t rbuf[4096];
                for (;;) {
                    ssize_t rn = read(master, rbuf, sizeof(rbuf));
                    if (rn > 0) {
                        total_read += (size_t)rn;
                        write_stdout_all(rbuf, (size_t)rn);
                    } else {
                        break;
                    }
                }
                break;
            }
        }
    }

    if (timed_out && !child_exited) {
        (void)kill(-child, SIGTERM);
        for (int tries = 0; tries < 20; ++tries) {
            if (waitpid(child, &child_status, WNOHANG) == child) {
                child_exited = true;
                break;
            }
            struct timespec ts = { 0, 25 * 1000 * 1000 };
            nanosleep(&ts, NULL);
        }
        if (!child_exited) {
            (void)kill(-child, SIGKILL);
        }
    }

    if (!child_exited) {
        for (;;) {
            pid_t wr = waitpid(child, &child_status, 0);
            if (wr == child || (wr < 0 && errno != EINTR)) {
                if (wr == child) {
                    child_exited = true;
                }
                break;
            }
        }
    }

    close(master);
    free(send_buf);

    int exit_code = -1;
    int term_sig = 0;
    int final_rc = 1;
    if (timed_out) {
        final_rc = 124;
    } else if (child_exited && WIFEXITED(child_status)) {
        exit_code = WEXITSTATUS(child_status);
        final_rc = exit_code;
    } else if (child_exited && WIFSIGNALED(child_status)) {
        term_sig = WTERMSIG(child_status);
        final_rc = 128 + term_sig;
    }

    fprintf(stderr,
            "PROBE_PTY_SUMMARY exit_code=%d signal=%d timed_out=%d bytes_read=%zu bytes_written=%zu cols=%d rows=%d\n",
            exit_code, term_sig, timed_out ? 1 : 0, total_read, total_written, active_cols, active_rows);
    fflush(stderr);
    return final_rc;
}
