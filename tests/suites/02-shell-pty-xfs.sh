#!/bin/sh
# Suite 02-shell-pty-xfs: embedded omp bash/builtins, omp-xfs, PTY driver, TUI probe, headless RPC/API.
# Strictly POSIX /bin/sh (BusyBox ash compatible).

SUITE_NAME="02-shell-pty-xfs"
SUITE_FAILS=0

WORK_DIR=$(mktemp -d /tmp/omp-suite-02.XXXXXX 2>/dev/null)
if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
    WORK_DIR="/tmp/omp-suite-02.$$"
    mkdir -p "$WORK_DIR"
fi

cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT HUP INT TERM

sanitize_detail() {
    printf '%s' "$1" | tr '\r\n|\t' '    ' | sed 's/  */ /g; s/^ //; s/ $//' | cut -c1-240
}

emit_result() {
    _er_id=$1
    _er_status=$2
    _er_detail=$(sanitize_detail "$3")
    [ -n "$_er_detail" ] || _er_detail="ok"
    printf '@@OMP_TEST|RESULT|%s|%s|%s|%s\n' "$SUITE_NAME" "$_er_id" "$_er_status" "$_er_detail"
    if [ "$_er_status" = "FAIL" ]; then
        SUITE_FAILS=$((SUITE_FAILS + 1))
    fi
}

snippet_file() {
    if [ -s "$1" ]; then
        tail -n 6 "$1" | tr '\r\n|\t' '    ' | sed 's/  */ /g; s/^ //; s/ $//' | cut -c1-180
    else
        printf '%s' "(no output)"
    fi
}

TIMEOUT_MODE="posix"
if command -v timeout >/dev/null 2>&1; then
    if timeout -k 2 1 true >/dev/null 2>&1; then
        TIMEOUT_MODE="gnu_k"
    elif timeout 1 true >/dev/null 2>&1; then
        TIMEOUT_MODE="gnu"
    elif timeout -t 1 true >/dev/null 2>&1; then
        TIMEOUT_MODE="busybox_t"
    fi
fi

run_timed() {
    _rt_sec=$1
    _rt_out=$2
    shift 2
    : > "$_rt_out"
    if [ "$TIMEOUT_MODE" = "gnu_k" ]; then
        timeout -k 2 "$_rt_sec" "$@" >"$_rt_out" 2>&1
        return $?
    elif [ "$TIMEOUT_MODE" = "gnu" ]; then
        timeout "$_rt_sec" "$@" >"$_rt_out" 2>&1
        return $?
    elif [ "$TIMEOUT_MODE" = "busybox_t" ]; then
        timeout -t "$_rt_sec" "$@" >"$_rt_out" 2>&1
        return $?
    fi
    "$@" >"$_rt_out" 2>&1 &
    _rt_pid=$!
    (
        sleep "$_rt_sec"
        kill -TERM "$_rt_pid" 2>/dev/null
        sleep 1
        kill -KILL "$_rt_pid" 2>/dev/null
    ) >/dev/null 2>&1 &
    _rt_wd=$!
    wait "$_rt_pid" 2>/dev/null
    _rt_rc=$?
    kill "$_rt_wd" 2>/dev/null
    wait "$_rt_wd" 2>/dev/null
    return "$_rt_rc"
}

is_timeout_rc() {
    [ "$1" -eq 124 ] || [ "$1" -eq 137 ] || [ "$1" -eq 143 ]
}

PROBE_PTY="${OMP_TEST_BIN_DIR:-/opt/omp-tests/bin}/probe_pty"
[ -x "$PROBE_PTY" ] || PROBE_PTY="/opt/omp-tests/bin/probe_pty"

# `omp bash` passes `extras: None` on Linux; `omp shell --no-snapshot` enables
# all `omp-builtins` (`flock --fcntl`, `pidwait`, `pkill`, `sponge`, `fswatch`, `fd`, `rg`).
run_omp_shell() {
    _ros_sec=$1
    _ros_out=$2
    _ros_cmd=$3
    _ros_ms=$((_ros_sec * 1000))
    _ros_home="$WORK_DIR/shell_home"
    mkdir -p "$_ros_home"
    if [ ! -x "$PROBE_PTY" ]; then
        printf 'probe_pty missing: %s\n' "$PROBE_PTY" >"$_ros_out"
        return 127
    fi
    _ros_script="$WORK_DIR/omp_cmd_$$.sh"
    printf '%s\n' "$_ros_cmd" >"$_ros_script"
    run_timed $((_ros_sec + 5)) "$_ros_out" env HOME="$_ros_home" TERM=xterm-256color \
        "$PROBE_PTY" --cols 160 --rows 30 --timeout-ms "$_ros_ms" \
        --prompt "omp shell> " --send ". '$_ros_script'\nexit\n" -- omp shell --no-snapshot
}

if ! command -v omp >/dev/null 2>&1; then
    emit_result "omp_binary" "FAIL" "omp binary not found in PATH"
    cleanup
    exit 1
fi

# 1. Embedded shell: pipes, redirections, and <(...) FIFO process substitution.
test_shell_pipes_and_fifo() {
    _out="$WORK_DIR/pipe.out"
    run_timed 20 "$_out" omp bash -c "printf 'cherry\napple\nbanana\n' | sort > '$WORK_DIR/sorted.txt' && head -n 1 '$WORK_DIR/sorted.txt'"
    _rc=$?
    if [ "$_rc" -eq 0 ] && grep -q '^apple$' "$_out" 2>/dev/null; then
        emit_result "shell_pipe_redir" "PASS" "pipeline and file redirection succeeded"
    else
        emit_result "shell_pipe_redir" "FAIL" "rc=$_rc out=$(snippet_file "$_out")"
    fi

    _out="$WORK_DIR/procsub.out"
    run_timed 20 "$_out" omp bash -c "cat <(printf 'fifo_proc_subst_ok\n') && diff -u <(printf 'a\nb\n') <(printf 'a\nb\n') && mkfifo '$WORK_DIR/t.fifo' && (printf 'from_fifo\n' > '$WORK_DIR/t.fifo' &) && cat '$WORK_DIR/t.fifo'"
    _rc=$?
    if [ "$_rc" -eq 0 ] && grep -q 'fifo_proc_subst_ok' "$_out" 2>/dev/null && grep -q 'from_fifo' "$_out" 2>/dev/null; then
        emit_result "shell_proc_subst_fifo" "PASS" "<(...) process substitution and mkfifo I/O ok"
    else
        emit_result "shell_proc_subst_fifo" "FAIL" "rc=$_rc out=$(snippet_file "$_out")"
    fi
}

# 2. Embedded shell: sleep / timeout control (detect timerfd instant-expiry bug).
test_shell_timerfd_timeout() {
    _out="$WORK_DIR/timerfd.out"
    _t0=$(date +%s 2>/dev/null)
    run_timed 15 "$_out" omp bash -c 'sleep 2 && echo sleep2_ok'
    _rc=$?
    _t1=$(date +%s 2>/dev/null)
    _elapsed=0
    case "$_t0:$_t1" in
        [0-9]*:[0-9]*)
            _elapsed=$((_t1 - _t0))
            ;;
    esac

    if [ "$_rc" -eq 0 ] && grep -q 'sleep2_ok' "$_out" 2>/dev/null; then
        if [ "$_elapsed" -ge 1 ]; then
            emit_result "shell_sleep_timerfd" "PASS" "sleep 2 completed in ${_elapsed}s (no instant timerfd expiry)"
        else
            emit_result "shell_sleep_timerfd" "FAIL" "sleep 2 finished in ${_elapsed}s (<1s; suspected timerfd instant-expiry bug)"
        fi
    else
        emit_result "shell_sleep_timerfd" "FAIL" "rc=$_rc elapsed=${_elapsed}s out=$(snippet_file "$_out")"
    fi

    # Contended flock -w 1 timeout check inside omp shell (omp-builtins flock).
    _out="$WORK_DIR/flock_to.out"
    _lfile="$WORK_DIR/timer_contend.lock"
    : > "$_lfile"
    _t0=$(date +%s 2>/dev/null)
    run_omp_shell 15 "$_out" "flock '$_lfile' -c 'sleep 4' & p=\$!; sleep 0.3; flock -w 1 -E 42 '$_lfile' -c 'echo unexpected'; r=\$?; kill \$p 2>/dev/null; wait \$p 2>/dev/null; printf 'FLOCK_TO_%s\n' \"\$r\""
    _rc=$?
    _t1=$(date +%s 2>/dev/null)
    _elapsed=0
    case "$_t0:$_t1" in
        [0-9]*:[0-9]*) _elapsed=$((_t1 - _t0)) ;;
    esac
    if [ "$_rc" -eq 0 ] && grep -q 'FLOCK_TO_42' "$_out" 2>/dev/null; then
        if [ "$_elapsed" -ge 1 ]; then
            emit_result "shell_timeout_control" "PASS" "contended flock -w 1 timed out with rc=42 in ${_elapsed}s"
        else
            emit_result "shell_timeout_control" "WARN" "contended flock -w 1 returned rc=42 in ${_elapsed}s (check timer precision)"
        fi
    else
        emit_result "shell_timeout_control" "FAIL" "rc=$_rc elapsed=${_elapsed}s out=$(snippet_file "$_out")"
    fi
}

# 3. Embedded shell: `time /bin/true` (measure.rs memfd helper or fallback).
test_shell_time_true() {
    _out="$WORK_DIR/time.out"
    _true_bin="/bin/true"
    [ -x "$_true_bin" ] || _true_bin=$(command -v true 2>/dev/null)
    run_timed 20 "$_out" omp bash -c "time $_true_bin"
    _rc=$?
    if [ "$_rc" -eq 0 ]; then
        emit_result "shell_time_true" "PASS" "time $_true_bin exited 0 ($(snippet_file "$_out"))"
    else
        emit_result "shell_time_true" "FAIL" "time $_true_bin failed (rc=$_rc; measure.rs memfd helper?) out=$(snippet_file "$_out")"
    fi
}

# 4. Embedded shell: flock & flock --fcntl (F_OFD_SETLK).
test_shell_flock() {
    _out="$WORK_DIR/flock.out"
    _lf1="$WORK_DIR/flock_bsd.lock"
    run_timed 20 "$_out" omp bash -c "flock '$_lf1' -c 'echo flock_ok'"
    _rc=$?
    if [ "$_rc" -eq 0 ] && grep -q 'flock_ok' "$_out" 2>/dev/null; then
        emit_result "builtin_flock" "PASS" "flock(2) builtin ok"
    else
        emit_result "builtin_flock" "FAIL" "rc=$_rc out=$(snippet_file "$_out")"
    fi

    _out="$WORK_DIR/flock_ofd.out"
    _lf2="$WORK_DIR/flock_ofd.lock"
    run_omp_shell 15 "$_out" "flock --fcntl '$_lf2' -c 'printf FLOCK_OFD_%s ok\n'; printf 'FLOCK_OFD_RC_%s\n' \$?"
    _rc=$?
    if [ "$_rc" -eq 0 ] && grep -q 'FLOCK_OFD_ok' "$_out" 2>/dev/null; then
        emit_result "builtin_flock_fcntl" "PASS" "flock --fcntl (F_OFD_SETLK) ok"
    elif grep -q 'FLOCK_OFD_RC_65' "$_out" 2>/dev/null; then
        emit_result "builtin_flock_fcntl" "FAIL" "rc=65 (EX_DATAERR: F_OFD_SETLK unsupported or rejected) out=$(snippet_file "$_out")"
    else
        emit_result "builtin_flock_fcntl" "FAIL" "rc=$_rc out=$(snippet_file "$_out")"
    fi
}

# 5. Process & system builtins: ps, pgrep, pkill, pidwait, lsof, df, stat, uptime, id, whoami, sponge.
test_shell_builtins() {
    # ps
    _out="$WORK_DIR/ps.out"
    run_timed 20 "$_out" omp bash -c 'ps'
    _rc=$?
    if [ "$_rc" -eq 0 ] && [ -s "$_out" ]; then
        emit_result "builtin_ps" "PASS" "ps builtin ok (lines=$(wc -l < "$_out" | tr -d ' '))"
    else
        emit_result "builtin_ps" "FAIL" "rc=$_rc out=$(snippet_file "$_out")"
    fi

    # pgrep + pidwait on an external OS sleeper process (via omp shell builtins)
    _out="$WORK_DIR/pgrep_pidwait.out"
    _sleep_bin=$(command -v sleep 2>/dev/null)
    [ -n "$_sleep_bin" ] || _sleep_bin="/bin/sleep"
    run_omp_shell 15 "$_out" "$_sleep_bin 2 & p=\$!; pgrep -f 'sleep 2' >/dev/null && printf 'PGREP_%s\n' ok; pidwait -p \"\$p\" && printf 'PIDWAIT_%s\n' ok; wait \"\$p\" 2>/dev/null"
    _rc=$?
    if [ "$_rc" -eq 0 ] && grep -q 'PGREP_ok' "$_out" 2>/dev/null && grep -q 'PIDWAIT_ok' "$_out" 2>/dev/null; then
        emit_result "builtin_pgrep_pidwait" "PASS" "pgrep and pidwait succeeded on external child"
    else
        emit_result "builtin_pgrep_pidwait" "FAIL" "rc=$_rc out=$(snippet_file "$_out")"
    fi

    # pkill (separate case to distinguish missing pidfd_open/pidfd_send_signal ENOSYS)
    _out="$WORK_DIR/pkill.out"
    _tag="omp_pkill_probe_$$"
    _pat="[o]mp_pkill_probe_$$"
    run_omp_shell 15 "$_out" "/bin/sh -c '$_sleep_bin 10; : $_tag' & p=\$!; sleep 0.3; pkill -TERM -f '$_pat'; prc=\$?; kill -KILL \"\$p\" 2>/dev/null; wait \"\$p\" 2>/dev/null; printf 'PKILL_RC_%s\n' \"\$prc\""
    _rc=$?
    if [ "$_rc" -eq 0 ] && grep -q 'PKILL_RC_0' "$_out" 2>/dev/null; then
        emit_result "builtin_pkill" "PASS" "pkill signalled target process (pidfd path ok)"
    else
        _snip=$(snippet_file "$_out")
        if printf '%s' "$_snip" | grep -qiE 'pidfd|ENOSYS|not implemented|Function not implemented'; then
            emit_result "builtin_pkill" "FAIL" "pkill failed due to missing pidfd syscall support (rc=$_rc): $_snip"
        else
            emit_result "builtin_pkill" "FAIL" "pkill failed (possible missing pidfd_open/pidfd_send_signal; rc=$_rc): $_snip"
        fi
    fi

    # lsof
    _out="$WORK_DIR/lsof.out"
    run_timed 20 "$_out" omp bash -c 'lsof -p $$'
    _rc=$?
    if [ "$_rc" -eq 0 ]; then
        emit_result "builtin_lsof" "PASS" "lsof builtin ok (lines=$(wc -l < "$_out" | tr -d ' '))"
    else
        emit_result "builtin_lsof" "FAIL" "rc=$_rc out=$(snippet_file "$_out")"
    fi

    # df & stat
    _out="$WORK_DIR/df_stat.out"
    run_timed 20 "$_out" omp bash -c "df / && stat '$WORK_DIR'"
    _rc=$?
    if [ "$_rc" -eq 0 ] && [ -s "$_out" ]; then
        emit_result "builtin_df_stat" "PASS" "df and stat builtins ok"
    else
        emit_result "builtin_df_stat" "FAIL" "rc=$_rc out=$(snippet_file "$_out")"
    fi

    # uptime (CLOCK_BOOTTIME + /proc/loadavg)
    _out="$WORK_DIR/uptime.out"
    run_timed 20 "$_out" omp bash -c 'uptime'
    _rc=$?
    if [ "$_rc" -eq 0 ] && [ -s "$_out" ]; then
        emit_result "builtin_uptime" "PASS" "uptime ok: $(snippet_file "$_out")"
    else
        emit_result "builtin_uptime" "FAIL" "rc=$_rc (check CLOCK_BOOTTIME and /proc/loadavg) out=$(snippet_file "$_out")"
    fi

    # id & whoami
    _out="$WORK_DIR/id_whoami.out"
    run_timed 20 "$_out" omp bash -c 'id && whoami'
    _rc=$?
    if [ "$_rc" -eq 0 ] && grep -q 'uid=' "$_out" 2>/dev/null; then
        emit_result "builtin_id_whoami" "PASS" "id and whoami ok: $(snippet_file "$_out")"
    else
        emit_result "builtin_id_whoami" "FAIL" "rc=$_rc out=$(snippet_file "$_out")"
    fi

    # sponge (atomic_write O_CREAT|O_EXCL + rename via omp shell builtin)
    _out="$WORK_DIR/sponge.out"
    _sp_file="$WORK_DIR/sponge.txt"
    run_omp_shell 15 "$_out" "printf 'zeta\nalpha\n' > '$_sp_file' && sort '$_sp_file' | sponge '$_sp_file' && head -n 1 '$_sp_file' && printf 'SPONGE_%s\n' done"
    _rc=$?
    if [ "$_rc" -eq 0 ] && grep -q 'SPONGE_done' "$_out" 2>/dev/null && grep -q '^alpha' "$_sp_file" 2>/dev/null; then
        emit_result "builtin_sponge" "PASS" "sponge atomic in-place write ok"
    else
        emit_result "builtin_sponge" "FAIL" "rc=$_rc out=$(snippet_file "$_out")"
    fi
}

# 6. fswatch poll_monitor vs default inotify (via omp shell extras).
test_fswatch() {
    _wp_dir="$WORK_DIR/watch_poll"
    mkdir -p "$_wp_dir"
    _out="$WORK_DIR/fswatch_poll.out"
    run_omp_shell 15 "$_out" "( sleep 0.5; echo ping > '$_wp_dir/ev.txt' ) & fswatch -m poll_monitor -1 --latency 0.2 '$_wp_dir' && printf 'FSW_POLL_%s\n' ok"
    _rc=$?
    if [ "$_rc" -eq 0 ] && grep -q 'FSW_POLL_ok' "$_out" 2>/dev/null; then
        emit_result "fswatch_poll_monitor" "PASS" "fswatch -m poll_monitor observed file creation"
    else
        emit_result "fswatch_poll_monitor" "FAIL" "rc=$_rc out=$(snippet_file "$_out")"
    fi

    _wi_dir="$WORK_DIR/watch_ino"
    mkdir -p "$_wi_dir"
    _out="$WORK_DIR/fswatch_ino.out"
    run_omp_shell 15 "$_out" "( sleep 0.5; echo ping > '$_wi_dir/ev.txt' ) & fswatch -1 --latency 0.2 '$_wi_dir' && printf 'FSW_INO_%s\n' ok"
    _rc=$?
    if [ "$_rc" -eq 0 ] && grep -q 'FSW_INO_ok' "$_out" 2>/dev/null; then
        emit_result "fswatch_inotify_default" "PASS" "default fswatch (inotify) observed file creation"
    else
        emit_result "fswatch_inotify_default" "FAIL" "default fswatch (inotify) failed without fallback (rc=$_rc) out=$(snippet_file "$_out")"
    fi
}

# 7. omp-xfs concurrent walk & write-then-immediate-search cache coherence.
test_xfs_walk_and_cache() {
    _xdir="$WORK_DIR/xfs_tree"
    mkdir -p "$_xdir"
    _i=1
    while [ "$_i" -le 16 ]; do
        mkdir -p "$_xdir/dir_$_i"
        _j=1
        while [ "$_j" -le 5 ]; do
            printf 'file_%s_%s needle_initial\n' "$_i" "$_j" > "$_xdir/dir_$_i/f_${_j}.txt"
            _j=$((_j + 1))
        done
        _i=$((_i + 1))
    done

    _out="$WORK_DIR/xfs_walk.out"
    run_omp_shell 20 "$_out" "fc=\$(fd --no-ignore -t f . '$_xdir' | wc -l | tr -d ' '); fn=\$(find '$_xdir' -type f | wc -l | tr -d ' '); rc=\$(rg --no-ignore -l 'needle_initial' '$_xdir' | wc -l | tr -d ' '); printf 'XFS_WALK_%s_%s_%s\n' \"\$fc\" \"\$fn\" \"\$rc\""
    _rc=$?
    if [ "$_rc" -eq 0 ] && grep -q 'XFS_WALK_80_80_80' "$_out" 2>/dev/null; then
        emit_result "xfs_parallel_walk" "PASS" "fd/find/rg all found 80/80 files (O_NOATIME/statx/getdents64 ok)"
    else
        emit_result "xfs_parallel_walk" "FAIL" "rc=$_rc out=$(snippet_file "$_out")"
    fi

    # Write-then-immediate-search within the same process (verifies dir mtime/ctime refresh & 50ms cache).
    _out="$WORK_DIR/xfs_cache.out"
    run_omp_shell 20 "$_out" "rg --no-ignore -l 'needle_initial' '$_xdir' >/dev/null && printf 'fresh_token_9911\n' > '$_xdir/dir_1/fresh_new.txt' && rg --no-ignore -l 'fresh_token_9911' '$_xdir' >/dev/null && fd --no-ignore 'fresh_new.txt' '$_xdir' >/dev/null && printf 'XFS_CACHE_%s\n' ok"
    _rc=$?
    if [ "$_rc" -eq 0 ] && grep -q 'XFS_CACHE_ok' "$_out" 2>/dev/null; then
        emit_result "xfs_write_then_search" "PASS" "newly written file immediately visible to rg and fd"
    else
        emit_result "xfs_write_then_search" "FAIL" "write-then-immediate-search failed (rc=$_rc; dir mtime/50ms cache?) out=$(snippet_file "$_out")"
    fi

    # Exercise `omp grep` CLI subcommand on the tree as well (-f -l 100 covers all 80 files).
    _out="$WORK_DIR/omp_grep.out"
    run_timed 25 "$_out" omp grep -f -l 100 'needle_initial' "$_xdir" --no-gitignore
    _rc=$?
    _clean_grep="$WORK_DIR/omp_grep.clean"
    _esc=$(printf '\033')
    tr -d '\r' < "$_out" 2>/dev/null | sed "s/${_esc}\[[0-9;]*m//g" > "$_clean_grep"
    if [ "$_rc" -eq 0 ] && grep -q 'Files with matches: 80' "$_clean_grep" 2>/dev/null; then
        emit_result "xfs_omp_grep_cli" "PASS" "omp grep CLI matched 80/80 files"
    else
        emit_result "xfs_omp_grep_cli" "FAIL" "rc=$_rc out=$(snippet_file "$_clean_grep")"
    fi
}

# 8. PTY interaction via probe_pty: resize (SIGWINCH) + Ctrl+C + brief omp TUI probe.
test_pty_and_tui() {
    PROBE_PTY="${OMP_TEST_BIN_DIR:-/opt/omp-tests/bin}/probe_pty"
    if [ ! -x "$PROBE_PTY" ] && [ -x /opt/omp-tests/bin/probe_pty ]; then
        PROBE_PTY="/opt/omp-tests/bin/probe_pty"
    fi

    if [ ! -x "$PROBE_PTY" ]; then
        emit_result "pty_resize_sigint" "FAIL" "probe_pty binary missing or not executable: $PROBE_PTY"
        emit_result "pty_omp_tui_probe" "FAIL" "probe_pty binary missing or not executable: $PROBE_PTY"
        return
    fi

    _pout="$WORK_DIR/pty_shell.out"
    _perr="$WORK_DIR/pty_shell.err"
    run_timed 15 "$WORK_DIR/pty_shell.wrap" sh -c "'$PROBE_PTY' --cols 80 --rows 24 --resize 120x40 --sigint-after-ms 1500 --timeout-ms 6000 -- omp bash -c 'stty size; sleep 0.6; stty size; cat' >'$_pout' 2>'$_perr'"
    _rc=$?
    _sum=$(grep '^PROBE_PTY_SUMMARY ' "$_perr" 2>/dev/null | tail -n 1)
    _got_init=0
    _got_resized=0
    grep -q '24 80' "$_pout" 2>/dev/null && _got_init=1
    grep -q '40 120' "$_pout" 2>/dev/null && _got_resized=1

    if printf '%s' "$_sum" | grep -q 'timed_out=0' && [ "$_got_init" -eq 1 ] && [ "$_got_resized" -eq 1 ]; then
        emit_result "pty_resize_sigint" "PASS" "TIOCSWINSZ (24x80->40x120) and Ctrl+C reclaim ok ($_sum)"
    elif printf '%s' "$_sum" | grep -q 'timed_out=0' && printf '%s' "$_sum" | grep -q 'cols=120 rows=40'; then
        emit_result "pty_resize_sigint" "WARN" "Ctrl+C reclaimed child but stty size output incomplete (init=$_got_init resized=$_got_resized; $_sum)"
    else
        emit_result "pty_resize_sigint" "FAIL" "rc=$_rc summary=${_sum:-none} out=$(snippet_file "$_pout") err=$(snippet_file "$_perr")"
    fi

    # Brief omp TUI initialization probe under PTY (check no fatal signal crash and clean teardown).
    _tout="$WORK_DIR/pty_tui.out"
    _terr="$WORK_DIR/pty_tui.err"
    _tui_home="$WORK_DIR/tui_home"
    mkdir -p "$_tui_home"
    run_timed 20 "$WORK_DIR/pty_tui.wrap" sh -c "HOME='$_tui_home' TERM=xterm-256color '$PROBE_PTY' --cols 100 --rows 30 --resize 120x35 --sigint-after-ms 2500 --timeout-ms 8000 -- omp --no-session >'$_tout' 2>'$_terr'"
    _trc=$?
    _tsum=$(grep '^PROBE_PTY_SUMMARY ' "$_terr" 2>/dev/null | tail -n 1)
    _tsig=$(printf '%s' "$_tsum" | sed -n 's/.*signal=\([0-9]*\).*/\1/p')
    _tread=$(printf '%s' "$_tsum" | sed -n 's/.*bytes_read=\([0-9]*\).*/\1/p')

    case "${_tsig:-0}" in
        4|6|7|8|11)
            emit_result "pty_omp_tui_probe" "FAIL" "omp TUI crashed with fatal signal $_tsig ($_tsum) out=$(snippet_file "$_tout")"
            ;;
        *)
            if [ -n "$_tsum" ] && printf '%s' "$_tsum" | grep -q 'timed_out=0'; then
                emit_result "pty_omp_tui_probe" "PASS" "omp TUI initialized and exited cleanly on SIGINT ($_tsum)"
            elif [ -n "$_tsum" ] && [ "${_tread:-0}" -gt 0 ]; then
                emit_result "pty_omp_tui_probe" "WARN" "omp TUI drew output but needed timeout SIGTERM cleanup ($_tsum)"
            else
                emit_result "pty_omp_tui_probe" "FAIL" "omp TUI failed or hung with no output (rc=$_trc $_tsum) err=$(snippet_file "$_terr")"
            fi
            ;;
    esac
}

# 9. Headless RPC frame exchange and optional --with-api JSON prompt.
test_headless_rpc_and_api() {
    _rout="$WORK_DIR/rpc.out"
    _rerr="$WORK_DIR/rpc.err"
    _rpc_home="$WORK_DIR/rpc_home"
    mkdir -p "$_rpc_home"
    run_timed 20 "$WORK_DIR/rpc.wrap" sh -c "( printf '{\"id\":\"probe1\",\"type\":\"get_state\"}\n'; sleep 3 ) | HOME='$_rpc_home' ANTHROPIC_API_KEY='sk-omp-rpc-probe' omp --mode rpc --no-session >'$_rout' 2>'$_rerr'"
    _rc=$?

    if grep -q '"type":"response"' "$_rout" 2>/dev/null || grep -q '"id":"probe1"' "$_rout" 2>/dev/null; then
        if is_timeout_rc "$_rc"; then
            emit_result "headless_rpc_basic" "WARN" "received RPC response frame but process did not exit on stdin EOF (rc=$_rc)"
        else
            emit_result "headless_rpc_basic" "PASS" "RPC get_state frame received and closed cleanly (rc=$_rc)"
        fi
    else
        emit_result "headless_rpc_basic" "FAIL" "no RPC response frame (rc=$_rc) out=$(snippet_file "$_rout") err=$(snippet_file "$_rerr")"
    fi

    # Optional API test: ONLY run when WITH_API=1 AND /root/.omp/agent/models.yml exists.
    if [ "${WITH_API:-0}" = "1" ] && [ -f /root/.omp/agent/models.yml ]; then
        _aout="$WORK_DIR/api.out"
        run_timed 60 "$_aout" omp -p "reply with OK" --mode json --no-session
        _arc=$?
        if [ "$_arc" -eq 0 ] && [ -s "$_aout" ]; then
            emit_result "headless_api_prompt" "PASS" "omp -p --mode json succeeded (rc=0; $(snippet_file "$_aout"))"
        else
            emit_result "headless_api_prompt" "FAIL" "omp -p --mode json failed (rc=$_arc) out=$(snippet_file "$_aout")"
        fi
    elif [ "${WITH_API:-0}" = "1" ]; then
        emit_result "headless_api_prompt" "SKIP" "WITH_API=1 set but /root/.omp/agent/models.yml not found"
    elif [ -f /root/.omp/agent/models.yml ]; then
        emit_result "headless_api_prompt" "SKIP" "/root/.omp/agent/models.yml present but WITH_API=1 not enabled"
    else
        emit_result "headless_api_prompt" "SKIP" "API test disabled (no WITH_API=1 and no /root/.omp/agent/models.yml)"
    fi
}

test_shell_pipes_and_fifo
test_shell_timerfd_timeout
test_shell_time_true
test_shell_flock
test_shell_builtins
test_fswatch
test_xfs_walk_and_cache
test_pty_and_tui
test_headless_rpc_and_api

cleanup
if [ "$SUITE_FAILS" -gt 0 ]; then
    exit 1
fi
exit 0
