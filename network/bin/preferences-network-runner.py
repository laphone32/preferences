#!/usr/bin/env python3
"""
Preferences Netlink Network Change Hook Runner
Listens for kernel network state transitions and dispatches workspace hooks.
"""
import glob
import os
import select
import socket
import struct
import subprocess
import sys
import time

RTMGRP_LINK = 0x1
RTMGRP_IPV4_IFADDR = 0x10
RTMGRP_IPV4_ROUTE = 0x40
RTMGRP_IPV6_IFADDR = 0x100
RTMGRP_IPV6_ROUTE = 0x400

RTM_NEWLINK = 16
RTM_NEWADDR = 20
RTM_NEWROUTE = 24

DEBOUNCE_SECONDS = 2.5
MIN_INTERVAL_SECONDS = 20.0
HOOK_TIMEOUT_SECONDS = 30

# A hook exiting with EX_TEMPFAIL asks to be run again later (e.g. network not
# settled yet, captive portal, offline). Retries back off exponentially and are
# superseded by the next event-triggered run.
RETRY_EXIT_CODE = 75
RETRY_BASE_SECONDS = 60.0
RETRY_MAX_SECONDS = 600.0
RETRY_MAX_ATTEMPTS = 8

# hook path -> {"at": epoch seconds, "attempt": next attempt number}
retries = {}

def get_workspace_dir():
    pref_dir = os.environ.get("PREFERENCES_DIR", os.path.expanduser("~/personal/preferences"))
    return os.environ.get("PREFERENCES_WORKSPACE", os.path.join(pref_dir, ".workspace"))

def get_log_file():
    ws = get_workspace_dir()
    network_ws = os.path.join(ws, "network")
    os.makedirs(network_ws, exist_ok=True)
    return os.path.join(network_ws, "network.log")

def log(msg):
    log_file = get_log_file()
    timestamp = time.strftime("%Y-%m-%d %H:%M:%S")
    entry = f"[{timestamp}] {msg}\n"
    sys.stdout.write(entry)
    sys.stdout.flush()
    try:
        with open(log_file, "a", encoding="utf-8") as f:
            f.write(entry)
    except OSError as e:
        sys.stderr.write(f"Failed to write log: {e}\n")

def get_module_name(hook_path, ws_dir):
    try:
        rel_dir = os.path.relpath(os.path.dirname(hook_path), ws_dir)
        parts = rel_dir.split(os.sep)
        return parts[0] if parts else "unknown"
    except (ValueError, OSError):
        return "unknown"

def list_hooks(ws):
    pattern = os.path.join(ws, "*", "network-hooks.d", "*.sh")
    hooks = []
    for hook in sorted(glob.glob(pattern)):
        if os.path.islink(hook) and not os.path.exists(hook):
            log(f"🧹 Removing stale hook symlink: {os.path.basename(hook)}")
            try:
                os.unlink(hook)
            except OSError as e:
                log(f"  ⚠ Failed to remove stale symlink {hook}: {e}")
            continue
        hooks.append(hook)
    return hooks

def log_output(res):
    for stream, text in (("stdout", res.stdout), ("stderr", res.stderr)):
        if text and text.strip():
            for line in text.strip().splitlines():
                log(f"     [{stream}] {line}")

def run_hook(hook, ws, trigger, attempt):
    """Run one hook; returns its exit code, or None on timeout/error."""
    hook_name = os.path.basename(hook)
    mod_name = get_module_name(hook, ws)
    tag = f"[{mod_name}:{hook_name}]"
    log(f"  ▶ Executing {tag} (trigger: {trigger}, attempt: {attempt})")

    env = dict(os.environ,
               PREFERENCES_NETWORK_TRIGGER=trigger,
               PREFERENCES_NETWORK_HOOK_ATTEMPT=str(attempt))
    try:
        res = subprocess.run(
            ["/usr/bin/env", "bash", hook],
            cwd=os.path.dirname(hook),
            env=env,
            capture_output=True,
            text=True,
            timeout=HOOK_TIMEOUT_SECONDS,
            check=False
        )
    except subprocess.TimeoutExpired:
        log(f"  ⚠ Timeout {tag} after {HOOK_TIMEOUT_SECONDS}s")
        return None
    except (subprocess.SubprocessError, OSError) as e:
        log(f"  🔴 Error executing {tag}: {e}")
        return None

    if res.returncode == 0:
        log(f"  🟢 Success {tag} (Exit 0)")
    elif res.returncode == RETRY_EXIT_CODE:
        log(f"  ⏳ Retry requested {tag} (Exit {RETRY_EXIT_CODE})")
    else:
        log(f"  🔴 Failed {tag} (Exit {res.returncode})")
    log_output(res)
    return res.returncode

def schedule_retry(hook, rc, attempt):
    if rc != RETRY_EXIT_CODE:
        retries.pop(hook, None)
        return
    hook_name = os.path.basename(hook)
    if attempt >= RETRY_MAX_ATTEMPTS:
        retries.pop(hook, None)
        log(f"  ✋ Giving up retrying {hook_name} after {attempt} attempts (waiting for next network event).")
        return
    delay = min(RETRY_BASE_SECONDS * (2 ** (attempt - 1)), RETRY_MAX_SECONDS)
    retries[hook] = {"at": time.time() + delay, "attempt": attempt + 1}
    log(f"  ⏳ Scheduled retry of {hook_name} in {delay:.0f}s (attempt {attempt + 1}).")

def run_hooks(trigger):
    ws = get_workspace_dir()
    hooks = list_hooks(ws)
    log(f"▶ Dispatched network hooks (Found: {len(hooks)}, trigger: {trigger})")
    # A full run supersedes pending retries: every hook gets a fresh attempt 1.
    retries.clear()
    for hook in hooks:
        schedule_retry(hook, run_hook(hook, ws, trigger, 1), 1)

def run_due_retries():
    ws = get_workspace_dir()
    now = time.time()
    for hook, info in sorted(retries.items()):
        if info["at"] > now:
            continue
        del retries[hook]
        if not os.path.exists(hook):
            continue
        log(f"▶ Retrying network hook {os.path.basename(hook)}")
        schedule_retry(hook, run_hook(hook, ws, "retry", info["attempt"]), info["attempt"])

def next_retry_time():
    return min((info["at"] for info in retries.values()), default=None)

EVENT_NAMES = {
    RTM_NEWLINK: "RTM_NEWLINK",
    RTM_NEWADDR: "RTM_NEWADDR",
    RTM_NEWROUTE: "RTM_NEWROUTE",
}

def main():
    sock = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, socket.NETLINK_ROUTE)
    groups = RTMGRP_LINK | RTMGRP_IPV4_IFADDR | RTMGRP_IPV4_ROUTE | RTMGRP_IPV6_IFADDR | RTMGRP_IPV6_ROUTE
    try:
        sock.bind((0, groups))
    except OSError as e:
        log(f"🔴 Fatal: Failed to bind Netlink socket: {e}")
        sys.exit(1)

    sock.setblocking(False)

    log("🌐 Preferences Netlink Network Watcher initialized.")
    # Initial startup run
    run_hooks("startup")
    last_run_time = time.time()
    pending_trigger_time = None
    pending_event_types = set()
    last_event_time = 0.0

    while True:
        timeout = None
        wake_times = [t for t in (pending_trigger_time, next_retry_time()) if t is not None]
        if wake_times:
            timeout = max(0.0, min(wake_times) - time.time())

        try:
            readable, _, _ = select.select([sock], [], [], timeout)
        except (OSError, select.error):
            readable = []

        if readable:
            try:
                data = sock.recv(65535)
                offset = 0
                while offset + 16 <= len(data):
                    msg_len, msg_type, _, _, _ = struct.unpack_from("=IHHII", data, offset)
                    if msg_len < 16:
                        break
                    if msg_type in (RTM_NEWLINK, RTM_NEWADDR, RTM_NEWROUTE):
                        event_name = EVENT_NAMES.get(msg_type, f"RTM_MSG_{msg_type}")
                        pending_event_types.add(event_name)
                        # Debounce, but never earlier than the rate limit allows:
                        # events inside the minimum interval are deferred, not dropped.
                        now = time.time()
                        last_event_time = now
                        pending_trigger_time = max(now + DEBOUNCE_SECONDS,
                                                   last_run_time + MIN_INTERVAL_SECONDS)
                    offset += (msg_len + 3) & ~3
            except (BlockingIOError, struct.error, OSError):
                pass

        if pending_trigger_time is not None and time.time() >= pending_trigger_time:
            pending_trigger_time = None
            events_desc = ", ".join(sorted(pending_event_types)) if pending_event_types else "UNKNOWN"
            pending_event_types.clear()

            deferred = time.time() - last_event_time - DEBOUNCE_SECONDS
            if deferred > 0.5:
                log(f"⚡ Network event settled [{events_desc}] (deferred {deferred:.1f}s by rate limit).")
            else:
                log(f"⚡ Network event settled [{events_desc}] (debounce passed).")
            run_hooks("event")
            last_run_time = time.time()

        next_retry = next_retry_time()
        if next_retry is not None and time.time() >= next_retry:
            run_due_retries()

if __name__ == "__main__":
    main()
