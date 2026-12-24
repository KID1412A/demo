"""Opt-in local launcher. Native Codex owns stdin, stdout and all task execution."""
import fcntl
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import time

SLOTS = 16
HOME = Path.home()
ROOT = HOME / "Library/Caches/com.local.AgentTaskObserver"
CODEX_HOME = Path(os.environ.get("CODEX_HOME") or HOME / ".codex")
# Never infer identity from the directory, active window or previous title.
ID = re.compile(r"[A-Za-z0-9_-]{1,256}")


def atomic_write(path, value):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as f:
        tmp = Path(f.name)
        try:
            json.dump(value, f, separators=(",", ":"))
            f.close()
            os.replace(tmp, path)
        finally:
            tmp.unlink(missing_ok=True)


def read(path):
    try:
        st = path.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_size > 4096:
            return None
        result = json.loads(path.read_bytes())
        return result if isinstance(result, dict) else None
    except (ValueError, OSError):
        return None


def live(pid):
    if not isinstance(pid, int) or pid <= 1:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def slot_path(slot):
    return ROOT / f"codex-slot-{slot}.json"


def allocate(target, tty):
    ROOT.mkdir(parents=True, exist_ok=True, mode=0o700)
    st = ROOT.lstat()
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid() or st.st_mode & 0o022:
        return None
    # Only the allocation critical section is locked. Never hold a lock across startup.
    with (ROOT / "codex-slots.lock").open("a") as lock:
        deadline = time.monotonic() + 0.2
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return None
                time.sleep(min(0.01, remaining))
        for slot in range(1, SLOTS + 1):
            path = slot_path(slot)
            old = read(path)
            if old and live(old.get("pid")):
                continue
            lease = dict(pid=os.getpid(), terminalID=target, tty=tty, slot=slot,
                         instance=secrets.token_hex(16))
            atomic_write(path, lease)
            return lease
    return None


def supported(args):
    # Conservative allow-list. Unrecognised commands and explicit overrides are native.
    rest = list(args)
    if rest and rest[0] in ("resume", "fork"):
        rest.pop(0)
        if rest and rest[0] in ("--last", "--all"):
            rest.pop(0)
        return len(rest) <= 2 and all(not a.startswith("-") for a in rest)
    if rest and rest[0] in ("-C", "--cd") and len(rest) >= 2:
        rest = rest[2:]
    return not rest or (len(rest) == 1 and not rest[0].startswith("-") and rest[0] not in {
        "agents", "exec", "e", "review", "login", "logout", "mcp", "plugin", "app-server",
        "remote-control", "app", "completion", "update", "doctor", "sandbox", "debug",
        "queue", "archive", "delete", "migrate-rollouts", "migrate-nfs-db", "unarchive",
        "fork", "resume", "exec-server", "features", "help"
    })


def service_ready(binary):
    def daemon(action, timeout):
        return subprocess.run([binary, "app-server", "daemon", action],
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              text=True, timeout=timeout)
    def ready():
        result = daemon("version", 3)
        if result.returncode != 0:
            return False
        info = json.loads(result.stdout)
        return (info.get("status") == "running" and
                info.get("socketPath") == str(CODEX_HOME / "app-server-control/app-server-control.sock"))
    if ready():
        return True
    if (CODEX_HOME / "app-server-control/app-server-control.sock").is_socket():
        return False  # don't start over an existing but unresponsive server
    return daemon("start", 8).returncode == 0 and ready()


def profile_name(slot):
    if type(slot) is not int or not 1 <= slot <= SLOTS:
        raise ValueError("invalid status line slot")
    return f"ato-frontend-{slot}"


def ensure_profile(slot):
    """Do not let the provider picker persist one frontend's slot in config.toml."""
    path = CODEX_HOME / (profile_name(slot) + ".config.toml")
    # A profile is reused only for this exact provider. Never overwrite user
    # edits or carry model, approval, environment or other overrides to a new TUI.
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        pass
    else:
        with os.fdopen(fd, "w") as f:
            f.write('[tui]\nstatus_line_provider = { server = "claude_statusline", '
                    'tool = "statusline_' + str(slot) + '" }\n')
    st = path.lstat()
    if (not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_nlink != 1
            or st.st_mode & 0o077 or st.st_size > 4096):
        return False
    # System Python 3.9 has no tomllib. Accept only the observed, narrow
    # Codex-generated subset; unknown syntax must remain untouched.
    pattern = (r'\[tui\]\nstatus_line_provider *= *\{ *server *= *"claude_statusline", *'
               r'tool *= *"statusline_' + str(slot) + r'" *\}\n'
               r'(?:\n\[tui\.model_availability_nux\]\n(?:"[a-zA-Z0-9._-]{1,96}" *= *[0-9]+\n)+)?')
    return re.fullmatch(pattern, path.read_text(encoding="utf-8")) is not None


def invocation(args, slot):
    args = list(args)
    prefix = [args.pop(0)] if args and args[0] in ("resume", "fork") else []
    cwd = os.getcwd()
    if len(args) >= 2 and args[0] in ("-C", "--cd"):
        cwd = args[1]
        args = args[2:]
    return prefix + ["--remote", "unix://", "-C", cwd, "--profile", profile_name(slot)] + args


def main():
    binary = shutil.which("codex")
    if not binary:
        raise SystemExit("codex not found")
    args = sys.argv[1:]
    target = os.environ.get("ITERM_SESSION_ID", "").split(":")[-1]
    try:
        if (sys.stdin.isatty() and sys.stdout.isatty() and supported(args)
                and ID.fullmatch(target) and CODEX_HOME.resolve() == (HOME / ".codex").resolve()
                and service_ready(binary)):
            lease = allocate(target, os.ttyname(0))
            if lease and ensure_profile(lease["slot"]):
                args = invocation(args, lease["slot"])
    except (OSError, ValueError, subprocess.SubprocessError):
        pass  # native startup only before exec; never repeat an already submitted prompt
    os.execv(binary, [binary, *args])


if __name__ == "__main__":
    main()
