#!/bin/sh
# Suite 03-iso-ast-net-daemon: Git lock/worktree, iso/overlayfs probe, net/TLS, daemon UDS vs TCP, omp-ast.
# Strictly POSIX /bin/sh (BusyBox ash compatible).

SUITE_NAME="03-iso-ast-net-daemon"
SUITE_FAILS=0

WORK_DIR=$(mktemp -d /tmp/omp-suite-03.XXXXXX 2>/dev/null)
if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
    WORK_DIR="/tmp/omp-suite-03.$$"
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

# 1. Git atomic lock (.git/index.lock O_CREAT|O_EXCL + rename) and worktree add/remove.
test_git_and_worktree() {
    _git_bin="/usr/bin/git"
    [ -x "$_git_bin" ] || _git_bin=$(command -v git 2>/dev/null)
    if [ -z "$_git_bin" ] || [ ! -x "$_git_bin" ]; then
        emit_result "git_atomic_lock_worktree" "SKIP" "git binary not installed in guest rootfs"
        return
    fi

    _repo="$WORK_DIR/repo"
    _wt="$WORK_DIR/repo_wt"
    mkdir -p "$_repo"
    _out="$WORK_DIR/git.out"

    run_timed 25 "$_out" sh -c "
        cd '$_repo' || exit 10
        '$_git_bin' init -q || exit 11
        '$_git_bin' config user.name 'omp-test' || exit 12
        '$_git_bin' config user.email 'omp-test@localhost' || exit 13
        printf 'hello git\n' > README.md
        '$_git_bin' add README.md || exit 14
        '$_git_bin' commit -q -m 'initial commit' || exit 15
        # Verify .git/index.lock exclusive lock contention semantics.
        : > .git/index.lock
        printf 'change\n' >> README.md
        if '$_git_bin' add README.md >/dev/null 2>&1; then
            echo 'unexpected_lock_bypass'
            exit 16
        fi
        rm -f .git/index.lock
        '$_git_bin' add README.md || exit 17
        '$_git_bin' commit -q -m 'second commit' || exit 18
        '$_git_bin' worktree add -q -b wt-branch '$_wt' || exit 19
        [ -f '$_wt/README.md' ] || exit 20
        '$_git_bin' worktree remove --force '$_wt' || exit 21
        echo 'git_all_ok'
    "
    _rc=$?
    if [ "$_rc" -eq 0 ] && grep -q 'git_all_ok' "$_out" 2>/dev/null; then
        emit_result "git_atomic_lock_worktree" "PASS" "git index.lock (O_CREAT|O_EXCL+rename) and worktree add/remove ok"
    else
        emit_result "git_atomic_lock_worktree" "FAIL" "rc=$_rc out=$(snippet_file "$_out")"
    fi

    if command -v omp >/dev/null 2>&1; then
        _wtout="$WORK_DIR/omp_wt.out"
        run_timed 20 "$_wtout" omp worktree list --json
        _wtrc=$?
        if [ "$_wtrc" -eq 0 ] && grep -q '^\[' "$_wtout" 2>/dev/null; then
            emit_result "omp_worktree_list" "PASS" "omp worktree list --json returned valid JSON array"
        else
            emit_result "omp_worktree_list" "FAIL" "rc=$_wtrc out=$(snippet_file "$_wtout")"
        fi
    fi
}

# 2. omp-iso /proc/filesystems & overlayfs / fuse-overlayfs trap probe.
test_iso_overlay_probe() {
    if [ ! -r /proc/filesystems ]; then
        emit_result "iso_overlay_probe" "WARN" "/proc/filesystems missing or unreadable"
        return
    fi

    _has_overlay=0
    _has_fuse=0
    _has_fuse_bin=0
    _has_dev_fuse=0

    grep -q '[[:space:]]overlay$' /proc/filesystems 2>/dev/null && _has_overlay=1
    grep -q '[[:space:]]fuse$' /proc/filesystems 2>/dev/null && _has_fuse=1
    command -v fuse-overlayfs >/dev/null 2>&1 && _has_fuse_bin=1
    [ -c /dev/fuse ] && _has_dev_fuse=1

    _summary="overlay_fs=$_has_overlay fuse_fs=$_has_fuse fuse_overlayfs_bin=$_has_fuse_bin dev_fuse=$_has_dev_fuse"
    if [ "$_has_overlay" -eq 0 ] && [ "$_has_fuse_bin" -eq 1 ] && [ "$_has_dev_fuse" -eq 0 ]; then
        emit_result "iso_overlay_probe" "WARN" "omp-iso trap: fuse-overlayfs present without /dev/fuse blocks Rcopy fallback ($_summary)"
    else
        emit_result "iso_overlay_probe" "PASS" "omp-iso backend probe ok ($_summary)"
    fi
}

# 3. Network loopback TCP listen/connect and optional external DNS/HTTPS baseline.
test_network_and_tls() {
    # Loopback TCP probe using BusyBox nc if available.
    _nc_bin=$(command -v nc 2>/dev/null)
    if [ -n "$_nc_bin" ]; then
        _lout="$WORK_DIR/loopback.out"
        _port=$((18900 + ($$ % 500)))
        run_timed 10 "$_lout" sh -c "
            ( printf 'loopback_pong\n' | '$_nc_bin' -l -p '$_port' ) >/dev/null 2>&1 &
            _spid=\$!
            sleep 1
            '$_nc_bin' 127.0.0.1 '$_port' </dev/null
            _crc=\$?
            kill \"\$_spid\" 2>/dev/null
            wait \"\$_spid\" 2>/dev/null
            exit \"\$_crc\"
        "
        _lrc=$?
        if [ "$_lrc" -eq 0 ] && grep -q 'loopback_pong' "$_lout" 2>/dev/null; then
            emit_result "net_loopback_tcp" "PASS" "127.0.0.1:$_port listen/connect round-trip ok via nc"
        else
            # Fallback syntax for netcat variants without -p on -l.
            _lout2="$WORK_DIR/loopback2.out"
            _port2=$((_port + 1))
            run_timed 10 "$_lout2" sh -c "
                ( printf 'loopback_pong\n' | '$_nc_bin' -l 127.0.0.1 '$_port2' ) >/dev/null 2>&1 &
                _spid=\$!
                sleep 1
                '$_nc_bin' 127.0.0.1 '$_port2' </dev/null
                _crc=\$?
                kill \"\$_spid\" 2>/dev/null
                wait \"\$_spid\" 2>/dev/null
                exit \"\$_crc\"
            "
            _lrc2=$?
            if [ "$_lrc2" -eq 0 ] && grep -q 'loopback_pong' "$_lout2" 2>/dev/null; then
                emit_result "net_loopback_tcp" "PASS" "127.0.0.1:$_port2 listen/connect round-trip ok via nc"
            else
                emit_result "net_loopback_tcp" "WARN" "nc loopback probe failed (rc1=$_lrc rc2=$_lrc2; check nc flags or loopback stack)"
            fi
        fi
    else
        emit_result "net_loopback_tcp" "SKIP" "nc not installed in guest rootfs"
    fi

    # External DNS/HTTPS reachability baseline (WARN/SKIP on offline/restricted QEMU, never false-FAIL kernel).
    _wget_bin=$(command -v wget 2>/dev/null)
    if [ -n "$_wget_bin" ]; then
        _wout="$WORK_DIR/https.out"
        run_timed 12 "$_wout" "$_wget_bin" -T 8 -q --spider https://example.com
        _wrc=$?
        if [ "$_wrc" -eq 0 ]; then
            emit_result "net_dns_https_baseline" "PASS" "HTTPS reachability ok via wget https://example.com"
        else
            emit_result "net_dns_https_baseline" "WARN" "external DNS/HTTPS unreachable (rc=$_wrc; may be offline QEMU/host network policy): $(snippet_file "$_wout")"
        fi
    else
        emit_result "net_dns_https_baseline" "SKIP" "wget not installed in guest rootfs"
    fi
}

# 4. Verified CLI subcommands & Daemon UDS vs OMP_DAEMON_TCP control path.
test_daemon_and_cli() {
    if ! command -v omp >/dev/null 2>&1; then
        emit_result "cli_config_and_lease" "FAIL" "omp binary not found"
        emit_result "daemon_uds_ipc" "FAIL" "omp binary not found"
        emit_result "daemon_tcp_control" "FAIL" "omp binary not found"
        return
    fi

    # Verified subcommands from cli-commands.ts: `omp config path`, `omp config list --json`,
    # `omp session lease --json -- <id>`, `omp ps --plain`.
    _cout="$WORK_DIR/cli_sub.out"
    run_timed 25 "$_cout" sh -c "
        omp config path || exit 11
        omp config list --json >/dev/null || exit 12
        omp session lease --json -- omp-probe-nonexistent-id || exit 13
    "
    _crc=$?
    if [ "$_crc" -eq 0 ] && grep -q '"held"' "$_cout" 2>/dev/null; then
        emit_result "cli_config_and_lease" "PASS" "omp config path/list and omp session lease --json ok"
    else
        emit_result "cli_config_and_lease" "FAIL" "rc=$_crc out=$(snippet_file "$_cout")"
    fi

    # Daemon UDS path (`OMP_DAEMON_DIR` isolated; `omp ps info <missing>` triggers daemon spawn + token linkat + UDS SO_PEERCRED + hello/welcome).
    _d_uds="$WORK_DIR/daemon_uds"
    mkdir -p "$_d_uds"
    _uout="$WORK_DIR/daemon_uds.out"
    run_timed 20 "$_uout" env OMP_DAEMON_DIR="$_d_uds" OMP_DAEMON_IDLE_EXIT_GRACE_MS=500 omp ps info __omp_probe_nonexistent_unit__
    _urc=$?
    _usnip=$(snippet_file "$_uout")
    # Expected: daemon starts, authenticates, replies that no unit matches (exit 1 with "No unit" / "not found").
    # Failure signatures: timeout (SO_PEERCRED silent drop), EPERM/ENOSYS/FileLock/linkat errors.
    _u_tok=0
    [ -f "$_d_uds/token" ] && _u_tok=1
    if is_timeout_rc "$_urc"; then
        emit_result "daemon_uds_ipc" "FAIL" "daemon UDS timed out (rc=$_urc; suspect SO_PEERCRED silent drop or FileLock hang): $_usnip"
    elif [ "$_u_tok" -eq 1 ] && printf '%s' "$_usnip" | grep -qiE 'no unit|not found|unknown unit|no matching'; then
        emit_result "daemon_uds_ipc" "PASS" "isolated daemon spawned, published token via linkat, and answered UDS RPC ($_usnip)"
    elif [ "$_urc" -eq 0 ]; then
        emit_result "daemon_uds_ipc" "PASS" "isolated daemon UDS RPC returned rc=0 ($_usnip)"
    else
        emit_result "daemon_uds_ipc" "FAIL" "daemon UDS path failed (rc=$_urc token_exists=$_u_tok): $_usnip"
    fi

    # Control path: `OMP_DAEMON_TCP=127.0.0.1:<port>` (bypasses main UDS SO_PEERCRED listener).
    _d_tcp="$WORK_DIR/daemon_tcp"
    mkdir -p "$_d_tcp"
    _tcp_port=$((19200 + ($$ % 500)))
    _tout="$WORK_DIR/daemon_tcp.out"
    run_timed 20 "$_tout" env OMP_DAEMON_DIR="$_d_tcp" OMP_DAEMON_TCP="127.0.0.1:${_tcp_port}" OMP_DAEMON_IDLE_EXIT_GRACE_MS=500 omp ps info __omp_probe_nonexistent_unit__
    _trc=$?
    _tsnip=$(snippet_file "$_tout")
    _t_tok=0
    [ -f "$_d_tcp/token" ] && _t_tok=1
    if is_timeout_rc "$_trc"; then
        emit_result "daemon_tcp_control" "FAIL" "OMP_DAEMON_TCP=127.0.0.1:${_tcp_port} timed out (rc=$_trc): $_tsnip"
    elif [ "$_t_tok" -eq 1 ] && printf '%s' "$_tsnip" | grep -qiE 'no unit|not found|unknown unit|no matching'; then
        emit_result "daemon_tcp_control" "PASS" "OMP_DAEMON_TCP=127.0.0.1:${_tcp_port} daemon handshake and RPC ok ($_tsnip)"
    elif [ "$_trc" -eq 0 ]; then
        emit_result "daemon_tcp_control" "PASS" "OMP_DAEMON_TCP=127.0.0.1:${_tcp_port} returned rc=0 ($_tsnip)"
    else
        emit_result "daemon_tcp_control" "FAIL" "OMP_DAEMON_TCP path failed (rc=$_trc token_exists=$_t_tok): $_tsnip"
    fi

    # Also verify `omp ps --plain` non-spawning board listing works cleanly.
    _pout="$WORK_DIR/omp_ps_plain.out"
    run_timed 15 "$_pout" env OMP_DAEMON_DIR="$_d_uds" omp ps --plain
    _prc=$?
    if [ "$_prc" -eq 0 ]; then
        emit_result "omp_ps_plain" "PASS" "omp ps --plain ok: $(snippet_file "$_pout")"
    else
        emit_result "omp_ps_plain" "FAIL" "rc=$_prc out=$(snippet_file "$_pout")"
    fi
}

# 5. Advanced features: omp-ast built-in languages vs offline WASM / LSP / MCP boundaries.
test_ast_and_boundaries() {
    if ! command -v omp >/dev/null 2>&1; then
        emit_result "ast_builtin_languages" "FAIL" "omp binary not found"
        return
    fi

    _adir="$WORK_DIR/ast_samples"
    mkdir -p "$_adir"
    cat > "$_adir/sample.rs" <<'EOF'
fn greet_starry() -> i32 {
    42
}
EOF
    cat > "$_adir/sample.py" <<'EOF'
def greet_py():
    return 42
EOF
    cat > "$_adir/sample.ts" <<'EOF'
export function greetTs(name: string): string {
    return name;
}
EOF

    _aout="$WORK_DIR/ast.out"
    _probe_pty="${OMP_TEST_BIN_DIR:-/opt/omp-tests/bin}/probe_pty"
    [ -x "$_probe_pty" ] || _probe_pty="/opt/omp-tests/bin/probe_pty"
    _ast_home="$WORK_DIR/ast_home"
    mkdir -p "$_ast_home"
    if [ -x "$_probe_pty" ]; then
        _ast_script="$WORK_DIR/ast_cmd.sh"
        cat >"$_ast_script" <<EOF
ast-grep run -l rust -p 'fn \$NAME() -> i32 { \$\$\$ }' '$_adir/sample.rs' &&
ast-grep run -l python -p 'def \$NAME(): \$\$\$' '$_adir/sample.py' &&
ast-grep run -l typescript -p 'function \$NAME(\$\$\$): string { \$\$\$ }' '$_adir/sample.ts' &&
printf 'AST_OK_%s\n' done
EOF
        run_timed 25 "$_aout" env HOME="$_ast_home" TERM=xterm-256color "$_probe_pty" --cols 160 --rows 30 --timeout-ms 20000 \
            --prompt "omp shell> " --send ". '$_ast_script'\nexit\n" \
            -- omp shell --no-snapshot
        _arc=$?
    else
        printf 'probe_pty missing: %s\n' "$_probe_pty" >"$_aout"
        _arc=127
    fi
    if [ "$_arc" -eq 0 ] && grep -q 'AST_OK_done' "$_aout" 2>/dev/null; then
        emit_result "ast_builtin_languages" "PASS" "omp-ast ast-grep matched built-in rust/python/typescript grammars"
    else
        emit_result "ast_builtin_languages" "FAIL" "rc=$_arc out=$(snippet_file "$_aout")"
    fi

    # WASM grammar download + wasmtime Cranelift JIT requires external HTTPS download; skip unless pre-cached.
    _home_dir="${HOME:-/root}"
    _wasm_cache=$(find "$_home_dir/.omp" -name '*.wasm' 2>/dev/null | head -n 1)
    if [ -n "$_wasm_cache" ]; then
        emit_result "ast_wasm_grammar" "SKIP" "cached wasm grammar found ($_wasm_cache) but no non-builtin sample probe configured offline"
    else
        emit_result "ast_wasm_grammar" "SKIP" "offline guest without cached .wasm grammars (requires HTTPS download for 39 non-builtin languages)"
    fi

    # LSP / MCP / local inference boundaries: report honestly as SKIP when external servers/models are absent.
    _lsp_found=""
    for _srv in rust-analyzer typescript-language-server pyright-langserver clangd gopls; do
        if command -v "$_srv" >/dev/null 2>&1; then
            _lsp_found="$_srv"
            break
        fi
    done
    if [ -n "$_lsp_found" ]; then
        emit_result "lsp_mcp_inference_boundary" "SKIP" "LSP binary $_lsp_found present, but external LSP/MCP/local-model harness not configured in offline batch"
    else
        emit_result "lsp_mcp_inference_boundary" "SKIP" "no external LSP/MCP server or local GGUF model installed in guest rootfs"
    fi
}

test_git_and_worktree
test_iso_overlay_probe
test_network_and_tls
test_daemon_and_cli
test_ast_and_boundaries

cleanup
if [ "$SUITE_FAILS" -gt 0 ]; then
    exit 1
fi
exit 0
