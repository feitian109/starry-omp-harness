#!/bin/sh
# Suite 00-boot-runtime: rootfs baseline, omp startup/native load, EPIPE, smoke-test, signals.
# Strictly POSIX /bin/sh (BusyBox ash compatible).

SUITE_NAME="00-boot-runtime"
SUITE_FAILS=0

WORK_DIR=$(mktemp -d /tmp/omp-suite-00.XXXXXX 2>/dev/null)
if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
    WORK_DIR="/tmp/omp-suite-00.$$"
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

SUBSEC_SLEEP=0
if sleep 0.1 >/dev/null 2>&1; then
    SUBSEC_SLEEP=1
fi

sleep_short() {
    if [ "$SUBSEC_SLEEP" -eq 1 ]; then
        sleep 0.2
    else
        sleep 1
    fi
}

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

# 1. Rootfs environment baseline checks.
check_rootfs_baseline() {
    if [ -s /etc/ssl/certs/ca-certificates.crt ]; then
        emit_result "env_ca_certs" "PASS" "/etc/ssl/certs/ca-certificates.crt present and non-empty"
    else
        emit_result "env_ca_certs" "WARN" "/etc/ssl/certs/ca-certificates.crt missing or empty (HTTPS TLS may fail)"
    fi

    if [ -s /etc/resolv.conf ]; then
        _ns=$(grep -E '^nameserver[[:space:]]+' /etc/resolv.conf 2>/dev/null | head -n 2 | tr '\n' ' ')
        emit_result "env_resolv_conf" "PASS" "/etc/resolv.conf present (${_ns:-no nameserver line})"
    else
        emit_result "env_resolv_conf" "WARN" "/etc/resolv.conf missing or empty (external DNS may fail)"
    fi

    if [ -s /etc/passwd ] && [ -s /etc/group ]; then
        emit_result "env_passwd_group" "PASS" "/etc/passwd and /etc/group present and non-empty"
    else
        emit_result "env_passwd_group" "FAIL" "missing or empty /etc/passwd or /etc/group"
    fi

    if [ -r /proc/self/mountinfo ] && [ -n "$(head -n 1 /proc/self/mountinfo 2>/dev/null)" ]; then
        _mc=$(wc -l < /proc/self/mountinfo 2>/dev/null | tr -d ' ')
        emit_result "env_mountinfo" "PASS" "/proc/self/mountinfo readable (lines=${_mc:-unknown})"
    else
        emit_result "env_mountinfo" "FAIL" "/proc/self/mountinfo missing, unreadable, or empty"
    fi

    if [ -c /dev/ptmx ]; then
        emit_result "env_dev_ptmx" "PASS" "/dev/ptmx char device present"
    else
        emit_result "env_dev_ptmx" "FAIL" "/dev/ptmx missing or not a char device"
    fi

    if [ ! -e /run/dbus/system_bus_socket ] && [ ! -L /run/dbus/system_bus_socket ]; then
        emit_result "env_dbus_absent" "PASS" "/run/dbus/system_bus_socket absent (ENOENT expected by power.rs)"
    else
        emit_result "env_dbus_absent" "FAIL" "/run/dbus/system_bus_socket exists (power.rs treats ECONNREFUSED as error)"
    fi

    _nofile=$(ulimit -n 2>/dev/null)
    case "$_nofile" in
        unlimited)
            emit_result "env_ulimit_nofile" "PASS" "ulimit -n is unlimited"
            ;;
        ''|*[!0-9]*)
            emit_result "env_ulimit_nofile" "WARN" "could not parse ulimit -n value: ${_nofile:-empty}"
            ;;
        *)
            if [ "$_nofile" -ge 4096 ]; then
                emit_result "env_ulimit_nofile" "PASS" "ulimit -n=$_nofile (>= 4096 recommended)"
            else
                emit_result "env_ulimit_nofile" "WARN" "ulimit -n=$_nofile (< 4096 recommended; parallel xfs walks may hit EMFILE)"
            fi
            ;;
    esac
}

# 2. omp --version and native addon extraction / dlopen verification.
check_omp_version_and_native() {
    _omp_path=$(command -v omp 2>/dev/null)
    if [ -z "$_omp_path" ] || [ ! -x "$_omp_path" ]; then
        emit_result "omp_version" "FAIL" "omp binary not found in PATH"
        emit_result "omp_native_dlopen" "FAIL" "skipped because omp binary is missing"
        return
    fi

    _vout="$WORK_DIR/version.out"
    run_timed 30 "$_vout" omp --version
    _vrc=$?
    _vtxt=$(snippet_file "$_vout")
    if [ "$_vrc" -eq 0 ] && [ -s "$_vout" ]; then
        emit_result "omp_version" "PASS" "rc=0 output=$_vtxt"
    elif is_timeout_rc "$_vrc"; then
        emit_result "omp_version" "FAIL" "timed out (rc=$_vrc) output=$_vtxt"
    else
        emit_result "omp_version" "FAIL" "rc=$_vrc output=$_vtxt"
    fi

    # Verify native .node extraction (utimesSync + rename + process.dlopen + libstdc++/libgcc_s).
    # Note: cli.ts skips addon load on bare --version, so also run `omp bash -c true` to force dlopen.
    _nout="$WORK_DIR/native.out"
    run_timed 30 "$_nout" omp bash -c 'echo native_dlopen_ok'
    _nrc=$?
    _ntxt=$(snippet_file "$_nout")
    _home_dir="${HOME:-/root}"
    _node_file=$(find "$_home_dir/.omp/natives" -name '*.node' 2>/dev/null | head -n 1)
    if [ "$_nrc" -eq 0 ] && grep -q 'native_dlopen_ok' "$_nout" 2>/dev/null; then
        if [ -n "$_node_file" ]; then
            emit_result "omp_native_dlopen" "PASS" "addon extracted and loaded via dlopen ($_node_file)"
        else
            emit_result "omp_native_dlopen" "PASS" "omp bash native addon loaded (rc=0; natives cache dir not under $_home_dir/.omp/natives)"
        fi
    elif is_timeout_rc "$_nrc"; then
        emit_result "omp_native_dlopen" "FAIL" "timed out loading native addon (rc=$_nrc) output=$_ntxt"
    else
        emit_result "omp_native_dlopen" "FAIL" "native addon load failed (rc=$_nrc) output=$_ntxt"
    fi
}

# 3. omp --help | head -n 5 (verify graceful EPIPE handling -> exit 0).
check_omp_help_epipe() {
    if ! command -v omp >/dev/null 2>&1; then
        emit_result "omp_help_epipe" "FAIL" "omp binary not found"
        return
    fi

    _hout="$WORK_DIR/help.out"
    _herr="$WORK_DIR/help.err"
    _hrc_file="$WORK_DIR/help.rc"
    rm -f "$_hout" "$_herr" "$_hrc_file"

    (
        if [ "$TIMEOUT_MODE" = "gnu_k" ]; then
            timeout -k 2 20 omp --help 2>"$_herr"
        elif [ "$TIMEOUT_MODE" = "gnu" ]; then
            timeout 20 omp --help 2>"$_herr"
        elif [ "$TIMEOUT_MODE" = "busybox_t" ]; then
            timeout -t 20 omp --help 2>"$_herr"
        else
            omp --help 2>"$_herr"
        fi
        printf '%s' "$?" > "$_hrc_file"
    ) | head -n 5 > "$_hout"

    _hrc=$(cat "$_hrc_file" 2>/dev/null)
    _hlines=$(wc -l < "$_hout" 2>/dev/null | tr -d ' ')
    _err_snip=$(snippet_file "$_herr")

    if [ "$_hrc" = "0" ] && [ "${_hlines:-0}" -ge 1 ]; then
        emit_result "omp_help_epipe" "PASS" "rc=0 lines=$_hlines (graceful EPIPE exit)"
    elif [ "$_hrc" = "141" ]; then
        emit_result "omp_help_epipe" "FAIL" "rc=141 (killed by SIGPIPE instead of graceful EPIPE exit 0) err=$_err_snip"
    else
        emit_result "omp_help_epipe" "FAIL" "rc=${_hrc:-missing} lines=${_hlines:-0} err=$_err_snip"
    fi
}

# 4. omp --smoke-test (loopback TCP, multi-worker/threads, SIGPWR GC, daemon IPC).
check_omp_smoke_test() {
    if ! command -v omp >/dev/null 2>&1; then
        emit_result "omp_smoke_test" "FAIL" "omp binary not found"
        return
    fi

    _smoke_timeout="${OMP_SMOKE_TIMEOUT:-90}"
    _sout="$WORK_DIR/smoke.out"
    run_timed "$_smoke_timeout" "$_sout" omp --smoke-test
    _src=$?
    _stxt=$(snippet_file "$_sout")

    if [ "$_src" -eq 0 ] && grep -q 'smoke-test: ok' "$_sout" 2>/dev/null; then
        emit_result "omp_smoke_test" "PASS" "smoke-test: ok (rc=0)"
    elif [ "$_src" -eq 0 ]; then
        emit_result "omp_smoke_test" "WARN" "rc=0 without 'smoke-test: ok' marker; output=$_stxt"
    elif is_timeout_rc "$_src"; then
        emit_result "omp_smoke_test" "FAIL" "timed out after ${_smoke_timeout}s (rc=$_src); tail=$_stxt"
    else
        emit_result "omp_smoke_test" "FAIL" "rc=$_src; tail=$_stxt"
    fi
}

# 5. Signal graceful-exit probes on `omp --mode rpc` (SIGTERM and SIGINT).
run_signal_probe() {
    _sp_sig=$1
    _sp_id=$2
    if ! command -v omp >/dev/null 2>&1; then
        emit_result "$_sp_id" "FAIL" "omp binary not found"
        return
    fi

    _sp_out="$WORK_DIR/sig_${_sp_sig}.out"
    _sp_fifo="$WORK_DIR/sig_${_sp_sig}.fifo"
    rm -f "$_sp_out" "$_sp_fifo"

    if mkfifo "$_sp_fifo" 2>/dev/null; then
        # Keep FIFO write end open via background sleeper so omp --mode rpc stays alive waiting on stdin.
        ( sleep 25 ) >"$_sp_fifo" 2>/dev/null &
        _sp_feeder=$!
        omp --mode rpc --no-session <"$_sp_fifo" >"$_sp_out" 2>&1 &
        _sp_pid=$!
    else
        _sp_feeder=""
        omp --mode rpc --no-session </dev/zero >"$_sp_out" 2>&1 &
        _sp_pid=$!
    fi

    # Allow startup up to ~2s before sending signal.
    _sp_wait=0
    while [ "$_sp_wait" -lt 10 ]; do
        if ! kill -0 "$_sp_pid" 2>/dev/null; then
            break
        fi
        sleep_short
        _sp_wait=$((_sp_wait + 1))
        if [ "$SUBSEC_SLEEP" -eq 0 ] && [ "$_sp_wait" -ge 2 ]; then
            break
        fi
    done

    if ! kill -0 "$_sp_pid" 2>/dev/null; then
        wait "$_sp_pid" 2>/dev/null
        _sp_rc=$?
        [ -n "$_sp_feeder" ] && kill "$_sp_feeder" 2>/dev/null
        [ -n "$_sp_feeder" ] && wait "$_sp_feeder" 2>/dev/null
        rm -f "$_sp_fifo"
        emit_result "$_sp_id" "FAIL" "omp --mode rpc exited before SIG${_sp_sig} (rc=$_sp_rc); tail=$(snippet_file "$_sp_out")"
        return
    fi

    kill "-$_sp_sig" "$_sp_pid" 2>/dev/null

    _sp_alive=1
    _sp_ticks=0
    _sp_max_ticks=40
    [ "$SUBSEC_SLEEP" -eq 0 ] && _sp_max_ticks=8
    while [ "$_sp_ticks" -lt "$_sp_max_ticks" ]; do
        if ! kill -0 "$_sp_pid" 2>/dev/null; then
            _sp_alive=0
            break
        fi
        sleep_short
        _sp_ticks=$((_sp_ticks + 1))
    done

    if [ "$_sp_alive" -eq 1 ]; then
        kill -KILL "$_sp_pid" 2>/dev/null
        wait "$_sp_pid" 2>/dev/null
        [ -n "$_sp_feeder" ] && kill "$_sp_feeder" 2>/dev/null
        [ -n "$_sp_feeder" ] && wait "$_sp_feeder" 2>/dev/null
        rm -f "$_sp_fifo"
        emit_result "$_sp_id" "FAIL" "omp --mode rpc hung after SIG${_sp_sig} (required SIGKILL); tail=$(snippet_file "$_sp_out")"
        return
    fi

    wait "$_sp_pid" 2>/dev/null
    _sp_rc=$?
    [ -n "$_sp_feeder" ] && kill "$_sp_feeder" 2>/dev/null
    [ -n "$_sp_feeder" ] && wait "$_sp_feeder" 2>/dev/null
    rm -f "$_sp_fifo"
    emit_result "$_sp_id" "PASS" "omp --mode rpc exited cleanly on SIG${_sp_sig} (rc=$_sp_rc)"
}

check_rootfs_baseline
check_omp_version_and_native
check_omp_help_epipe
check_omp_smoke_test
run_signal_probe "TERM" "omp_signal_sigterm"
run_signal_probe "INT" "omp_signal_sigint"

cleanup
if [ "$SUITE_FAILS" -gt 0 ]; then
    exit 1
fi
exit 0
