#!/usr/bin/env python3
"""
Claude Island Remote Hook
Runs on a remote SSH host (deployed by Vibe Notch's "Deploy" button). Talks
back to the Mac app over a reverse SSH tunnel bound to the same fixed Unix
socket path the local hook uses (/tmp/claude-island.sock) - unchanged from
the local script's contract on the wire.

Three modes, selected by how it's invoked:
  - default (stdin = hook JSON): same event contract as the local hook,
    plus a tail-based extraction of customTitle/lastMessage/lastMessageRole
    and a tmux target lookup, so the Mac app never needs to read this
    host's filesystem for routine status updates.
  - --install-hooks: merge hook registrations into ~/.claude/settings.json
    on this host (baseline event set only - no Claude Code version gating).
  - --discover: scan for already-running `claude` processes and print a
    JSON array of sessions to stdout, for the initial "seed what's already
    running" scan when a host is deployed.
"""
import json
import os
import socket
import subprocess
import sys

HOST_ID = "__HOST_ID__"
SOCKET_PATH = "/tmp/claude-island.sock"
TIMEOUT_SECONDS = 300  # 5 minutes for permission decisions

CLAUDE_DIR = os.path.expanduser("~/.claude")
PROJECTS_DIR = os.path.join(CLAUDE_DIR, "projects")
SETTINGS_FILE = os.path.join(CLAUDE_DIR, "settings.json")


# ---------------------------------------------------------------------------
# Process tree / tmux helpers (Python port of ProcessTreeBuilder + TmuxTargetFinder)
# ---------------------------------------------------------------------------

def build_process_tree():
    """pid -> {ppid, tty, comm}, via `ps` (portable across Linux/macOS)."""
    tree = {}
    try:
        out = subprocess.run(
            ["ps", "-eo", "pid,ppid,tty,comm"],
            capture_output=True, text=True, timeout=5
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return tree

    for line in out.splitlines()[1:]:
        parts = line.split(None, 3)
        if len(parts) < 4:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
        except ValueError:
            continue
        tty = parts[2] if parts[2] not in ("?", "??", "-") else None
        tree[pid] = {"ppid": ppid, "tty": tty, "comm": parts[3]}
    return tree


def is_descendant(tree, pid, ancestor_pid):
    current = pid
    for _ in range(20):
        if current == ancestor_pid:
            return True
        info = tree.get(current)
        if not info or info["ppid"] <= 1:
            return False
        current = info["ppid"]
    return False


def find_tmux_target(tree, pid):
    """tmux "session:window.pane" string for `pid`'s pane, if any."""
    try:
        out = subprocess.run(
            ["tmux", "list-panes", "-a", "-F",
             "#{session_name}:#{window_index}.#{pane_index}|#{pane_pid}"],
            capture_output=True, text=True, timeout=2
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None

    for line in out.splitlines():
        if "|" not in line:
            continue
        target, pane_pid_str = line.rsplit("|", 1)
        try:
            pane_pid = int(pane_pid_str)
        except ValueError:
            continue
        if is_descendant(tree, pid, pane_pid):
            return target
    return None


def cwd_of(pid):
    try:
        return os.readlink("/proc/%d/cwd" % pid)
    except OSError:
        return None


def get_tty(pid):
    """Get the TTY of a process via `ps` (mirrors the local hook's get_tty)."""
    try:
        result = subprocess.run(
            ["ps", "-p", str(pid), "-o", "tty="],
            capture_output=True, text=True, timeout=2
        )
        tty = result.stdout.strip()
        if tty and tty not in ("?", "??", "-"):
            if not tty.startswith("/dev/"):
                tty = "/dev/" + tty
            return tty
    except (OSError, subprocess.SubprocessError):
        pass
    return None


# ---------------------------------------------------------------------------
# Transcript tail parsing (Python port of ConversationParser's reversed scan).
#
# lastMessage/model are always near the end of the file, so a small tail
# read is enough and keeps this cheap on every hook invocation (this script
# is a fresh process each time - there's no persistent offset cache like the
# local Swift ConversationParser has). customTitle is different: a /rename
# can happen once, arbitrarily early in a long conversation, and is never
# re-emitted - a tail read the same size as the other fields would silently
# miss it and fall back to the raw project directory name. It gets its own,
# much wider (but still bounded) scan instead.
# ---------------------------------------------------------------------------

def project_dir_name(cwd):
    return cwd.replace("/", "-").replace(".", "-")


def session_file_path(session_id, cwd):
    return os.path.join(PROJECTS_DIR, project_dir_name(cwd), session_id + ".jsonl")


def tail_lines(path, max_lines, max_bytes):
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - max_bytes))
            data = f.read()
    except OSError:
        return []
    lines = data.decode("utf-8", errors="ignore").split("\n")
    return [line for line in lines[-max_lines:] if line.strip()]


def find_custom_title(path, max_bytes=4_000_000):
    """Newest title record wins, whether it's an explicit /rename
    ("custom-title"/customTitle) or Claude Code's own auto-generated name
    ("ai-title"/aiTitle) - both exist in the wild across CC versions."""
    for line in reversed(tail_lines(path, max_lines=1_000_000, max_bytes=max_bytes)):
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        entry_type = entry.get("type")
        if entry_type == "custom-title":
            title = (entry.get("customTitle") or "").strip()
        elif entry_type == "ai-title":
            title = (entry.get("aiTitle") or "").strip()
        else:
            continue
        if title:
            return title
    return None


def extract_conversation_info(session_id, cwd):
    path = session_file_path(session_id, cwd)
    lines = tail_lines(path, max_lines=40, max_bytes=65536)

    custom_title = find_custom_title(path)
    last_message = None
    last_message_role = None
    model = None

    for line in reversed(lines):
        try:
            entry = json.loads(line)
        except ValueError:
            continue

        entry_type = entry.get("type")

        if model is None and entry_type == "assistant":
            model_id = (entry.get("message") or {}).get("model")
            if model_id:
                model = model_id

        if last_message is None and entry_type in ("user", "assistant") and not entry.get("isMeta"):
            message = entry.get("message") or {}
            content = message.get("content")
            if isinstance(content, str):
                if not content.startswith(("<command-name>", "<local-command", "Caveat:")):
                    last_message = content
                    last_message_role = entry_type
            elif isinstance(content, list):
                for block in reversed(content):
                    block_type = block.get("type")
                    if block_type == "tool_use":
                        last_message = block.get("name", "Tool")
                        last_message_role = "tool"
                        break
                    if block_type == "text":
                        text = block.get("text", "")
                        if not text.startswith("[Request interrupted by user"):
                            last_message = text
                            last_message_role = entry_type
                            break

        if custom_title is not None and last_message is not None:
            break

    if last_message and len(last_message) > 80:
        last_message = last_message[:80] + "..."

    return {
        "customTitle": custom_title,
        "lastMessage": last_message,
        "lastMessageRole": last_message_role,
        "model": model,
    }


def latest_session_id(cwd):
    dir_path = os.path.join(PROJECTS_DIR, project_dir_name(cwd))
    try:
        entries = os.listdir(dir_path)
    except OSError:
        return None

    best_id = None
    best_mtime = -1.0
    for name in entries:
        if not name.endswith(".jsonl"):
            continue
        path = os.path.join(dir_path, name)
        try:
            mtime = os.path.getmtime(path)
        except OSError:
            continue
        if mtime > best_mtime:
            best_mtime = mtime
            best_id = name[:-len(".jsonl")]
    return best_id


# ---------------------------------------------------------------------------
# Socket send (identical contract to the local hook)
# ---------------------------------------------------------------------------

def send_event(state):
    try:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(TIMEOUT_SECONDS)
        sock.connect(SOCKET_PATH)
        sock.sendall(json.dumps(state).encode())

        if state.get("status") == "waiting_for_approval":
            response = sock.recv(4096)
            sock.close()
            if response:
                return json.loads(response.decode())
        else:
            sock.close()

        return None
    except (socket.error, OSError, json.JSONDecodeError):
        return None


# ---------------------------------------------------------------------------
# Hook mode (default - stdin is the Claude Code hook JSON payload)
# ---------------------------------------------------------------------------

def main():
    try:
        data = json.load(sys.stdin)
    except json.JSONDecodeError:
        sys.exit(1)

    session_id = data.get("session_id", "unknown")
    event = data.get("hook_event_name", "")
    cwd = data.get("cwd", "")
    tool_input = data.get("tool_input", {})

    claude_pid = os.getppid()
    tty = get_tty(claude_pid)

    state = {
        "session_id": session_id,
        "cwd": cwd,
        "event": event,
        "pid": claude_pid,
        "tty": tty,
        "host_id": HOST_ID,
    }

    # Enrich with tail-parsed transcript info + tmux target. Cheap - bounded
    # tail read plus one `tmux list-panes` call, not a full-file parse.
    tree = build_process_tree()
    tmux_target = find_tmux_target(tree, claude_pid)
    if tmux_target:
        state["tmux_target"] = tmux_target

    conv = extract_conversation_info(session_id, cwd)
    if conv["customTitle"]:
        state["custom_title"] = conv["customTitle"]
    if conv["lastMessage"]:
        state["last_message"] = conv["lastMessage"]
        state["last_message_role"] = conv["lastMessageRole"]
    if conv["model"]:
        state["model"] = conv["model"]

    # Map events to status
    if event == "UserPromptSubmit":
        state["status"] = "processing"

    elif event == "PreToolUse":
        state["status"] = "running_tool"
        state["tool"] = data.get("tool_name")
        state["tool_input"] = tool_input
        tool_use_id_from_event = data.get("tool_use_id")
        if tool_use_id_from_event:
            state["tool_use_id"] = tool_use_id_from_event

    elif event == "PostToolUse":
        state["status"] = "processing"
        state["tool"] = data.get("tool_name")
        state["tool_input"] = tool_input
        tool_use_id_from_event = data.get("tool_use_id")
        if tool_use_id_from_event:
            state["tool_use_id"] = tool_use_id_from_event

    elif event == "PostToolUseFailure":
        state["status"] = "processing"
        state["tool"] = data.get("tool_name")
        state["tool_input"] = tool_input
        state["tool_error"] = data.get("error") or data.get("message")
        tool_use_id_from_event = data.get("tool_use_id")
        if tool_use_id_from_event:
            state["tool_use_id"] = tool_use_id_from_event

    elif event == "PermissionDenied":
        state["status"] = "processing"
        state["tool"] = data.get("tool_name")
        state["tool_input"] = tool_input
        state["denial_reason"] = data.get("reason") or data.get("message")

    elif event == "PermissionRequest":
        state["status"] = "waiting_for_approval"
        state["tool"] = data.get("tool_name")
        state["tool_input"] = tool_input

        response = send_event(state)

        if response:
            decision = response.get("decision", "ask")
            reason = response.get("reason", "")

            if decision == "allow":
                output = {
                    "hookSpecificOutput": {
                        "hookEventName": "PermissionRequest",
                        "decision": {"behavior": "allow"},
                    }
                }
                print(json.dumps(output))
                sys.exit(0)

            elif decision == "deny":
                output = {
                    "hookSpecificOutput": {
                        "hookEventName": "PermissionRequest",
                        "decision": {
                            "behavior": "deny",
                            "message": reason or "Denied by user via ClaudeIsland",
                        },
                    }
                }
                print(json.dumps(output))
                sys.exit(0)

        sys.exit(0)

    elif event == "Notification":
        notification_type = data.get("notification_type")
        if notification_type == "permission_prompt":
            sys.exit(0)
        elif notification_type == "idle_prompt":
            state["status"] = "waiting_for_input"
        else:
            state["status"] = "notification"
        state["notification_type"] = notification_type
        state["message"] = data.get("message")

    elif event == "Stop":
        state["status"] = "waiting_for_input"

    elif event == "StopFailure":
        state["status"] = "waiting_for_input"
        state["stop_error"] = data.get("error") or data.get("message")

    elif event == "SubagentStart":
        state["status"] = "processing"

    elif event == "SubagentStop":
        state["status"] = "processing"

    elif event == "SessionStart":
        state["status"] = "waiting_for_input"

    elif event == "SessionEnd":
        state["status"] = "ended"

    elif event == "PreCompact":
        state["status"] = "compacting"

    elif event == "PostCompact":
        state["status"] = "processing"

    else:
        state["status"] = "unknown"

    send_event(state)


# ---------------------------------------------------------------------------
# --install-hooks mode (Python port of HookInstaller.updateSettings)
# ---------------------------------------------------------------------------

def _is_island_hook_entry(entry):
    for hook in entry.get("hooks", []):
        if "claude-island-remote-hook.py" in hook.get("command", ""):
            return True
    return False


def install_hooks():
    os.makedirs(CLAUDE_DIR, exist_ok=True)

    try:
        with open(SETTINGS_FILE) as f:
            settings = json.load(f)
    except (OSError, ValueError):
        settings = {}

    script_path = os.path.abspath(__file__)
    command = "python3 %s" % script_path

    hook_entry = [{"type": "command", "command": command}]
    hook_entry_timeout = [{"type": "command", "command": command, "timeout": 86400}]
    with_matcher = [{"matcher": "*", "hooks": hook_entry}]
    with_matcher_timeout = [{"matcher": "*", "hooks": hook_entry_timeout}]
    without_matcher = [{"hooks": hook_entry}]
    precompact = [
        {"matcher": "auto", "hooks": hook_entry},
        {"matcher": "manual", "hooks": hook_entry},
    ]

    # Baseline event set every Claude Code version supports - no version
    # gating for this first pass (see HookInstaller.supportedHookEvents for
    # the local, version-gated equivalent).
    baseline = {
        "UserPromptSubmit": without_matcher,
        "PreToolUse": with_matcher,
        "PostToolUse": with_matcher,
        "PermissionRequest": with_matcher_timeout,
        "Notification": with_matcher,
        "Stop": without_matcher,
        "SubagentStop": without_matcher,
        "SessionStart": without_matcher,
        "SessionEnd": without_matcher,
        "PreCompact": precompact,
    }

    hooks = settings.get("hooks", {})

    # Strip any previously-installed claude-island entries first, so
    # re-running --install-hooks on redeploy doesn't duplicate them.
    cleaned = {}
    for event, entries in hooks.items():
        if isinstance(entries, list):
            kept = [e for e in entries if not _is_island_hook_entry(e)]
            if kept:
                cleaned[event] = kept
        else:
            cleaned[event] = entries
    hooks = cleaned

    for event, config in baseline.items():
        hooks[event] = hooks.get(event, []) + config

    settings["hooks"] = hooks

    with open(SETTINGS_FILE, "w") as f:
        json.dump(settings, f, indent=2, sort_keys=True)

    print("ok")


# ---------------------------------------------------------------------------
# --discover mode
# ---------------------------------------------------------------------------

def discover():
    tree = build_process_tree()
    sessions = []
    own_pid = os.getpid()

    for pid, info in tree.items():
        if pid == own_pid or "claude" not in info["comm"].lower():
            continue

        cwd = cwd_of(pid)
        if not cwd:
            continue

        session_id = latest_session_id(cwd)
        if not session_id:
            continue

        conv = extract_conversation_info(session_id, cwd)

        sessions.append({
            "session_id": session_id,
            "cwd": cwd,
            "pid": pid,
            "host_id": HOST_ID,
            "tmux_target": find_tmux_target(tree, pid),
            "custom_title": conv["customTitle"],
            "last_message": conv["lastMessage"],
            "last_message_role": conv["lastMessageRole"],
            "model": conv["model"],
        })

    print(json.dumps(sessions))


if __name__ == "__main__":
    if "--install-hooks" in sys.argv:
        install_hooks()
    elif "--discover" in sys.argv:
        discover()
    else:
        main()
