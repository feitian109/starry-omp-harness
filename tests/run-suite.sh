#!/bin/sh
# Guest-side master test runner for starry-omp-harness.
# Strictly POSIX /bin/sh (BusyBox ash compatible).

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SUITES_DIR="$SCRIPT_DIR/suites"
BIN_DIR="$SCRIPT_DIR/bin"

export OMP_TEST_ROOT="$SCRIPT_DIR"
export OMP_TEST_BIN_DIR="$BIN_DIR"

usage() {
    printf 'Usage: sh %s [--with-api] [all | <suite1,suite2,...>]\n' "$0"
    printf 'Examples:\n'
    printf '  sh %s all\n' "$0"
    printf '  sh %s 00,01\n' "$0"
    printf '  sh %s 00-boot-runtime,02-shell-pty-xfs\n' "$0"
}

sanitize_detail() {
    printf '%s' "$1" | tr '\r\n|\t' '    ' | sed 's/  */ /g; s/^ //; s/ $//' | cut -c1-240
}

emit_runner_result() {
    _err_id=$1
    _err_status=$2
    _err_detail=$(sanitize_detail "$3")
    [ -n "$_err_detail" ] || _err_detail="ok"
    printf '@@OMP_TEST|RESULT|runner|%s|%s|%s\n' "$_err_id" "$_err_status" "$_err_detail"
}

SELECTORS=""
while [ $# -gt 0 ]; do
    case "$1" in
        --with-api)
            WITH_API=1
            export WITH_API
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            if [ -z "$SELECTORS" ]; then
                SELECTORS="$1"
            else
                SELECTORS="$SELECTORS,$1"
            fi
            shift
            ;;
    esac
done

[ -n "$SELECTORS" ] || SELECTORS="all"

# Default ordered suite list when "all" is requested.
DEFAULT_SUITES="00-boot-runtime 01-syscall-gates 02-shell-pty-xfs 03-iso-ast-net-daemon"

resolve_suite_file() {
    _rsf_tok=$1
    _rsf_tok=${_rsf_tok%.sh}
    if [ -f "$SUITES_DIR/${_rsf_tok}.sh" ]; then
        printf '%s\n' "$SUITES_DIR/${_rsf_tok}.sh"
        return 0
    fi
    for _rsf_cand in "$SUITES_DIR/${_rsf_tok}"-*.sh; do
        if [ -f "$_rsf_cand" ]; then
            printf '%s\n' "$_rsf_cand"
            return 0
        fi
    done
    return 1
}

overall_rc=0
ran_any=0

if [ "$SELECTORS" = "all" ]; then
    token_list="$DEFAULT_SUITES"
else
    token_list=$(printf '%s' "$SELECTORS" | tr ',' ' ')
fi

for tok in $token_list; do
    [ -n "$tok" ] || continue
    ran_any=1
    suite_file=$(resolve_suite_file "$tok")
    if [ -z "$suite_file" ] || [ ! -f "$suite_file" ]; then
        emit_runner_result "missing_${tok}" "FAIL" "suite script not found for selector: $tok"
        printf '@@OMP_TEST|SUITE_DONE|%s|1\n' "$tok"
        overall_rc=1
        continue
    fi

    suite_name=$(basename "$suite_file" .sh)
    sh "$suite_file"
    suite_rc=$?
    if [ "$suite_rc" -ne 0 ]; then
        overall_rc=1
    fi
    printf '@@OMP_TEST|SUITE_DONE|%s|%s\n' "$suite_name" "$suite_rc"
done

if [ "$ran_any" -eq 0 ]; then
    emit_runner_result "no_suites" "FAIL" "no suites matched selector: $SELECTORS"
    overall_rc=1
fi

printf '@@OMP_TEST|ALL_DONE|%s\n' "$overall_rc"
exit "$overall_rc"
