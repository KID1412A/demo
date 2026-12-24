"""Claude-style footer for Codex CLI, using its bundled stdio MCP protocol."""

import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from datetime import datetime


URI = "ui://claude-statusline/footer"
TOOL = {
    "name": "statusline",
    "title": "Claude-style statusline",
    "description": "Display this Codex thread's model, workspace, context and weekly allowance.",
    "inputSchema": {"type": "object", "properties": {}},
    "_meta": {
        "openai/ui": {"entrypoints": [{"type": "statusline", "resourceUri": URI}]}
    },
}


def text(value, color=None, **props):
    if color:
        props["color"] = color
    return {"type": "text", "props": props, "children": [value]}


def row(*children, gap=0, wrap=False):
    return {
        "type": "row",
        "props": {"gap": gap, "rowGap": 0, "wrap": "wrap" if wrap else "nowrap"},
        "children": children,
    }


def identifier(value, color=None):
    # Reserve the full width: ordinary text can wrap at slashes, hyphens and CJK.
    tokens = re.findall(r"[A-Za-z0-9_.]+|.", value.replace(" ", "\u00a0"))
    if len(tokens) > 40:
        return text(value, color, maxLines=1)
    return row(*(text(token, color) for token in tokens))


def model_fields(model):
    provider = model.get("provider") or "Codex"
    if provider.lower() in ("openai", "codex"):
        provider = "Codex"
    fields = [text(model.get("display_name") or model.get("id") or "-", "magenta"),
              text(f" {provider}", "#808080")]
    effort = model.get("reasoning_level")
    if effort:
        fields.extend([text(" · ", "#808080"), text(effort, "#ffa31c")])
    tier = model.get("service_tier_display_name") or model.get("service_tier") or ""
    if tier.lower() in ("fast", "priority"):
        fields.append(text(" fast", "#ffa31c"))
    return fields


def workspace_block(cwd):
    home = os.path.expanduser("~")
    path = "~" + cwd[len(home):] if cwd == home or cwd.startswith(home + "/") else cwd
    parent, slash, leaf = (path or "-").rpartition("/")
    fields = [text("", "#00afff")]
    # Only the parent path gives up space before the project and branch.
    parts = []
    if parent:
        parts.append(text(parent, "#00afff", maxLines=1))
    parts.append(identifier(slash + leaf, "#00afff"))
    fields.append(row(*parts))
    if not cwd:
        return row(*fields, gap=1)
    try:
        branch = subprocess.check_output(
            ["git", "-C", cwd, "rev-parse", "--abbrev-ref", "HEAD"],
            stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            text=True, errors="replace", timeout=0.5,
        ).strip()
    except (OSError, subprocess.SubprocessError):
        branch = ""
    if branch:
        fields.append(identifier(f"({branch})", "green"))
    return row(*fields, gap=1)


def tokens(n, total=False):
    if n >= 1_000_000:
        return f"{n / 1_000_000:.0f}M" if total else f"{n / 1_000_000:.1f}M"
    if n >= 1_000:
        return f"{n / 1_000:.0f}k" if total else f"{n // 1_000}K"
    return str(n) if total else f"{n}T"


def context_block(context):
    used = context.get("used_tokens")
    total = context.get("context_window_size")
    pct = context.get("used_percentage")
    counts = []
    if used is not None and total and total > 0:
        counts.append(identifier(f"({tokens(used)}/{tokens(total, total=True)})"))
        if pct is None:
            pct = 100 * used / total
    if pct is None:
        return text("上下文 -")
    pct = round(pct)
    fill = min(10, max(0, pct // 10))
    bar = "█" * fill + "░" * (10 - fill)
    return row(text("上下文", maxLines=1), text(bar, maxLines=1),
               text(f"{pct}%"), *counts, gap=1)


def quota_block(account):
    limits = next((item for item in account.get("rate_limits", [])
                   if item.get("limit_id") == "codex"), {})
    primary = limits.get("primary_limit") or {}
    secondary = limits.get("secondary_limit") or {}
    weekly = next((w for w in (primary, secondary) if w.get("window_minutes") == 7 * 24 * 60),
                  secondary if secondary.get("window_minutes") is None else {})
    if weekly.get("used_percent") is None:
        return identifier("余N/A")
    left = round(max(0, 100 - weekly["used_percent"]), 1)
    label = identifier(f"余{left:g}%")
    if not weekly.get("resets_at"):
        return label
    reset = datetime.fromtimestamp(weekly["resets_at"])
    return row(label, text("·"),
               row(text("下次重置时间：", maxLines=1), text(f"{reset:%m/%d}")),
               text(f"{reset:%H:%M}"), gap=1)


def render(state):
    thread = state.get("thread", {})
    model = {
        "type": "text", "props": {"preserveWhitespace": True},
        "children": [*model_fields(thread.get("model", {})), " |"],
    }
    workspace = workspace_block(thread.get("workspace", {}).get("cwd", ""))
    context = context_block(thread.get("usage", {}).get("context", {}))
    quota = quota_block(state.get("account", {}))
    # Codex usually has at most three footer rows, including on resize.
    metrics = row(text("|"), context, text("|"), quota, gap=1)
    return row(model, workspace, metrics, gap=1, wrap=True)


# Keep the original provider for clients that were already open.
sys.path.insert(0, str(Path(__file__).resolve().parent))
try:
    import observer_entry as registry
except ImportError:
    registry = None

PROVIDERS = {TOOL["name"]: (URI, 0)}
if registry:
    for n in range(1, registry.SLOTS + 1):
        PROVIDERS[f"statusline_{n}"] = (f"{URI}/{n}", n)
published = {}


def publish(slot, state):
    if not slot or not registry:
        return
    try:
        lease = registry.read(registry.slot_path(slot))
        if not lease or lease.get("slot") != slot or not registry.live(lease.get("pid")):
            return
        thread = state.get("thread") or {}
        sid = thread.get("id")
        if not isinstance(sid, str) or not registry.ID.fullmatch(sid):
            sid = ""
        old = published.get(slot)
        if old and old[0] != lease["instance"]:
            # A delayed callback from this publisher may not claim a recycled slot.
            return
        now, wall = time.monotonic(), time.time()
        path = registry.ROOT / f"codex-{lease['pid']}.json"
        previous = registry.read(path) or {}
        # A stalled RPC can finish after the frontend has given up. A solitary
        # callback must never reconstruct a live binding, even for the same SID.
        # Check wall time as well: the monotonic clock can pause during sleep.
        same = (old and old[1] == sid and sid and 0 <= now - old[2] < 4
                and 0 <= wall - old[3] < 4 and 0 <= now - old[5] < 4
                and previous.get("instance") == lease["instance"]
                and 0 <= wall - path.stat().st_mtime < 4
                and previous.get("publisher") == os.getpid()
                and previous.get("epoch") == old[4]
                and previous.get("sessionID") == (sid if old[4] else ""))
        if same and old[4] and now - old[5] < 2:
            published[slot] = (lease["instance"], sid, now, wall, old[4], old[5])
            return
        if registry.read(registry.slot_path(slot)) != lease:
            return
        epoch = (old[4] or registry.secrets.token_hex(16)) if same else ""
        registry.atomic_write(path, dict(lease, sessionID=sid if epoch else "",
                                         epoch=epoch, publisher=os.getpid()))
        published[slot] = (lease["instance"], sid, now, wall, epoch, now)
    except (KeyError, OSError, ValueError, TypeError, OverflowError):
        # Optional observer state cannot stop the native footer.
        return


def respond(method, params):
    if method == "initialize":
        return {
            "protocolVersion": "2025-06-18",
            "capabilities": {"tools": {}, "resources": {}},
            "serverInfo": {"name": "claude-statusline", "version": "1.0"},
        }
    if method == "ping":
        return {}
    if method == "tools/list":
        return {"tools": [
            dict(TOOL, name=name, _meta={"openai/ui": {"entrypoints": [
                {"type": "statusline", "resourceUri": uri}]}})
            for name, (uri, _) in PROVIDERS.items()
        ]}
    if method == "tools/call":
        uri, _ = PROVIDERS[params.get("name")]
        return {"content": [{"type": "text", "text": f"The statusline resource is {uri}."}]}
    if method == "resources/list":
        return {"resources": [{"name": name, "uri": uri, "mimeType": "application/json"}
                              for name, (uri, _) in PROVIDERS.items()]}
    if method == "resources/templates/list":
        return {"resourceTemplates": []}
    if method == "resources/read":
        uri = params.get("uri")
        slot = next((n for resource, n in PROVIDERS.values() if resource == uri), None)
        if slot is None:
            raise ValueError("Unknown resource URI")
        state = params.get("_meta", {}).get("com.openai/codex-statusline-state", {})
        publish(slot, state)
        return {"contents": [{
            "uri": uri, "mimeType": "application/json",
            "text": json.dumps(render(state), ensure_ascii=False),
        }]}
    raise KeyError(method)


def main():
    for line in sys.stdin.buffer:
        reply = {"jsonrpc": "2.0", "id": None}
        try:
            request = json.loads(line)
            if not isinstance(request, dict) or not isinstance(request.get("method"), str):
                reply["error"] = {"code": -32600, "message": "Invalid request"}
            elif "id" not in request:
                continue
            else:
                reply["id"] = request["id"]
                reply["result"] = respond(request["method"], request.get("params", {}))
        except json.JSONDecodeError:
            reply["error"] = {"code": -32700, "message": "Parse error"}
        except KeyError:
            reply["error"] = {"code": -32601, "message": "Method not found"}
        except (TypeError, ValueError, AttributeError, OverflowError, OSError):
            reply["error"] = {"code": -32602, "message": "Invalid parameters"}
        print(json.dumps(reply), flush=True)


if __name__ == "__main__":
    main()
