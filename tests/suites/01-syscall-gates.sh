#!/bin/sh
# Suite 01-syscall-gates: invoke probe_syscalls probes individually with timeout & format validation.
# Strictly POSIX /bin/sh (BusyBox ash compatible).

SUITE_NAME="01-syscall-gates"
SUITE_FAILS=0

WORK_DIR=$(mktemp -d /tmp/omp-suite-01.XXXXXX 2>/dev/null)
if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
    WORK_DIR="/tmp/omp-suite-01.$$"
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

PROBE_BIN="${OMP_TEST_BIN_DIR:-/opt/omp-tests/bin}/probe_syscalls"
if [ ! -x "$PROBE_BIN" ] && [ -x /opt/omp-tests/bin/probe_syscalls ]; then
    PROBE_BIN="/opt/omp-tests/bin/probe_syscalls"
fi

if [ ! -x "$PROBE_BIN" ]; then
    emit_result "probe_syscalls_binary" "FAIL" "missing or non-executable binary: $PROBE_BIN"
    cleanup
    exit 1
fi

DEFAULT_PROBES="ofd_lock abstract_unix_dgram unix_stream_peercred linkat_eexist waitid_wnowait pidfd_ops statx_fstatat_getdents close_range_and_proc sqlite_wal_mmap_pattern"

_list_out="$WORK_DIR/list.out"
run_timed 10 "$_list_out" "$PROBE_BIN" --list
_list_rc=$?
if [ "$_list_rc" -eq 0 ] && [ -s "$_list_out" ]; then
    PROBE_CASES=$(tr '\r\n' '  ' < "$_list_out")
else
    emit_result "probe_syscalls_list" "WARN" "--list failed (rc=$_list_rc); falling back to static 9-probe list"
    PROBE_CASES="$DEFAULT_PROBES"
fi

PROBE_TIMEOUT="${OMP_PROBE_TIMEOUT:-20}"

for probe_case in $PROBE_CASES; do
    [ -n "$probe_case" ] || continue
    _pout="$WORK_DIR/probe_${probe_case}.out"
    run_timed "$PROBE_TIMEOUT" "$_pout" "$PROBE_BIN" "$probe_case"
    _prc=$?

    # Extract matching sentinel line and defensively validate its 6 fields.
    _sentinel=$(grep '^@@OMP_TEST|RESULT|01-syscall-gates|' "$_pout" 2>/dev/null | head -n 1)
    if [ -n "$_sentinel" ]; then
        _f_prefix=$(printf '%s' "$_sentinel" | cut -d'|' -f1)
        _f_kind=$(printf '%s' "$_sentinel" | cut -d'|' -f2)
        _f_suite=$(printf '%s' "$_sentinel" | cut -d'|' -f3)
        _f_id=$(printf '%s' "$_sentinel" | cut -d'|' -f4)
        _f_status=$(printf '%s' "$_sentinel" | cut -d'|' -f5)
        _f_detail=$(printf '%s' "$_sentinel" | cut -d'|' -f6-)

        case "$_f_status" in
            PASS|WARN|FAIL|SKIP)
                _valid_status=1
                ;;
            *)
                _valid_status=0
                ;;
        esac

        if [ "$_f_prefix" = "@@OMP_TEST" ] && [ "$_f_kind" = "RESULT" ] && \
           [ "$_f_suite" = "$SUITE_NAME" ] && [ -n "$_f_id" ] && [ "$_valid_status" -eq 1 ]; then
            if is_timeout_rc "$_prc" && [ "$_f_status" != "FAIL" ]; then
                emit_result "$_f_id" "FAIL" "probe timed out after ${_f_status} line (rc=$_prc): $_f_detail"
            else
                emit_result "$_f_id" "$_f_status" "$_f_detail"
            fi
        else
            emit_result "$probe_case" "FAIL" "malformed probe_syscalls sentinel (rc=$_prc): $_sentinel"
        fi
    else
        _snip=$(snippet_file "$_pout")
        if is_timeout_rc "$_prc"; then
            emit_result "$probe_case" "FAIL" "probe timed out after ${PROBE_TIMEOUT}s (rc=$_prc); out=$_snip"
        elif [ "$_prc" -gt 128 ]; then
            _sig=$((_prc - 128))
            emit_result "$probe_case" "FAIL" "probe crashed with signal $_sig (rc=$_prc); out=$_snip"
        else
            emit_result "$probe_case" "FAIL" "probe produced no RESULT sentinel (rc=$_prc); out=$_snip"
        fi
    fi
done

cleanup
if [ "$SUITE_FAILS" -gt 0 ]; then
    exit 1
fi
exit 0
