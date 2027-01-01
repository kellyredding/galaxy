#!/usr/bin/env python3
"""End-to-end check of Galaxy's turn tracking against a real Claude Code session.

Runs `claude` in a pseudo-terminal with every ledger hook pointed at a
throwaway sandbox, and checks the paths the unit specs cannot reach because
their timing belongs to Claude Code:

  queued-at-stop    a message typed mid-turn opens its own turn at Stop
  taken-mid-turn    a message taken into a running turn is listed at its end
  queued-interrupt  a queued message across an interrupt, by Galaxy's sequence
  batched           two notifications delivered as one turn leave no phantom
  idle-backstop     a stale turn is closed when the agent reports idle
  nested-oneshot    a `claude -p` run inside the session stays out of it

Each prints PASS, FAIL, INCONCLUSIVE or NOT RUN. Claude Code decides some of
the timing -- whether a queued message is folded into the running turn, whether
two notifications arrive together -- and a run where it went the other way
proves nothing, so it is INCONCLUSIVE rather than a failure. Rerun it.

A scenario starts only once the session is at rest: the last turn over, nothing
queued, no background task running, every prompt tracked and no turn state left.
One that can't start is NOT RUN, and says what the session was still doing.

A slow machine makes the check slower, not wrong. Every wait is on something
Claude Code or the ledger did, and GIVE_UP is only for what never comes.

Usage:
  make -C tools/ledger e2e                              # installed ledger
  make -C tools/ledger e2e LEDGER=build/galaxy-ledger   # a dev build
  python3 tools/ledger/script/e2e/turn-tracking.py --help

Costs a few turns on the chosen model (haiku by default) and a few minutes.
Needs python3 and a logged-in `claude` on PATH. The sandbox and the test
session's transcript are removed afterwards unless a scenario fails or is not
run, or --keep is given.

Not covered, because both need Galaxy itself: the app's Escape handler and
its own idle backstop. The interrupt scenario performs the app's sequence
from `SessionManager.recordEscapeInterrupt` instead.

Traps a pty harness has to handle, each of which fails silently:
  - Return may not submit. Galaxy rebinds it; the submit keystroke follows
    `SessionSubmit.bytes` in Galactic, and is only decoded once the session
    has pushed the kitty keyboard protocol.
  - Text must be typed, not pasted: a paste swallows the submit after it.
  - Claude Code can take a prompt and write no record of it for many seconds,
    or queue it with no text in the record. Neither means it wasn't taken, and
    typing on regardless puts the next prompt into the same turn.
  - A message sent before the reply has begun joins the prompt it follows
    instead of waiting behind it.
  - Every inherited CLAUDE* variable must go. A child of a Galaxy session
    inherits CLAUDE_CLI_SESSION_ID, and the ledger then attributes the
    child's hooks to the parent session.
  - The sandbox database must not be opened before the SessionStart hook
    creates it; an early open leaves the ledger's schema half-built.
"""

import argparse
import fcntl
import glob
import json
import os
import pty
import re
import select
import shlex
import shutil
import signal
import sqlite3
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import uuid
from collections import namedtuple
from datetime import datetime, timedelta, timezone
from pathlib import Path

HOME = Path.home()
REPO = Path(__file__).resolve().parents[4]
# Resolved, as --ledger is; start() compares the two to decide which hooks load.
INSTALLED_LEDGER = (HOME / ".claude/galaxy/bin/galaxy-ledger").resolve()
TIMELINE = Path(os.environ.get("GALAXY_TIMELINE_BIN",
                               HOME / ".claude/galaxy/bin/galaxy-timeline"))

# Galaxy's reserved machine-submit chord: kitty-encoded Enter with
# ctrl+alt+shift+super, which Galaxy binds to chat:submit.
RESERVED_SUBMIT = b"\x1b[13;16u"
RESERVED_BINDING = "ctrl+alt+shift+cmd+enter"
KITTY_PUSH = re.compile(rb"\x1b\[>\d+u")
MARK = "e2e marker"

# Seconds before something that hasn't come is taken as never coming.
GIVE_UP = 300
# Seconds with no sign of a submit before the session's other key is tried.
KEY_UNBOUND = 60
# An absence has nothing to wait for. Looking a little later can only find more.
LINGER = 2
# As in the ledger's TranscriptScanner::SAME_INSTANT_MS.
SAME_INSTANT_MS = 10

# Holds a tool call open until the harness releases it, so what happens during
# it is ordered by events. `go` holds the instant every copy should end at.
HOLD_SCRIPT = """\
import os, pathlib, sys, time
folder = pathlib.Path(sys.argv[1])
(folder / f"started-{os.getpid()}").touch()
end = time.time() + 1800
while folder.exists() and not (folder / "go").exists() and time.time() < end:
    time.sleep(0.05)
if (folder / "go").exists():
    time.sleep(max(0, float((folder / "go").read_text()) - time.time()))
"""

Op = namedtuple("Op", "at op reason content")
Row = namedtuple("Row", "id at type source did msg")
Delivery = namedtuple("Delivery", "queued_ms at text folded")
Result = namedtuple("Result", "name status detail")


class Failure(Exception):
    pass


class Inconclusive(Exception):
    pass


def now():
    return datetime.now(timezone.utc)


def iso_ms(t):
    return t.strftime("%Y-%m-%dT%H:%M:%S.") + f"{t.microsecond // 1000:03d}Z"


def parse_ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def read_json(path):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return None


def squash(text):
    return re.sub(r"\s", "", text)


def words_of(content):
    """A prompt's text, or None for a tool's result."""
    if isinstance(content, str):
        return content
    blocks = [b for b in content or [] if isinstance(b, dict)]
    if any(b.get("type") == "tool_result" for b in blocks):
        return None
    return "\n".join(b["text"] for b in blocks if b.get("text")) or None


def submit_order():
    """The submit keystroke Galaxy would use, then the other one.

    Mirrors `SessionSubmit.bytes`: a carriage return when Return submits
    (Claude Code's default), otherwise the reserved chord. The other stays as
    a fallback, because a session launched without user settings may not load
    the bindings this file describes.
    """
    bindings = {}
    for block in (read_json(HOME / ".claude/keybindings.json") or {}).get("bindings", []):
        if block.get("context") == "Chat":
            bindings.update(block.get("bindings") or {})
    if bindings.get("enter", "chat:submit") != "chat:submit" \
            and bindings.get(RESERVED_BINDING) == "chat:submit":
        return [RESERVED_SUBMIT, b"\r"]
    return [b"\r", RESERVED_SUBMIT]


class Hold:
    """A command for the agent to run that ends only when the harness says so."""

    def __init__(self, sandbox, name):
        self.folder = sandbox / f"hold-{name}"
        self.folder.mkdir()
        script = sandbox / "hold.py"
        script.write_text(HOLD_SCRIPT)
        self.command = f"python3 {shlex.quote(str(script))} {shlex.quote(str(self.folder))}"

    def running(self):
        return len(list(self.folder.glob("started-*")))

    def release(self, after=0):
        if (self.folder / "go").exists():
            return
        part = self.folder / "go.part"
        part.write_text(str(time.time() + after))
        part.rename(self.folder / "go")


class Session:
    def __init__(self, sandbox, ledger, model, cwd):
        self.sandbox = sandbox
        self.galaxy_dir = sandbox / "galaxy"
        self.db_ledger = self.galaxy_dir / "data/ledger.db"
        self.db_timeline = self.galaxy_dir / "data/timeline.db"
        self.notices_path = sandbox / "idle-notices"
        self.displays_path = sandbox / "displays"
        self.ledger = ledger
        self.model = model
        self.cwd = Path(cwd).expanduser().resolve()
        self.sid = str(uuid.uuid4())
        self.state_path = self.galaxy_dir / f"ledger/turn-state/{self.sid}.json"
        self.pending_path = self.galaxy_dir / f"ledger/turn-pending/{self.sid}.json"
        self.submit_bytes = submit_order()
        self.screen = bytearray()
        self.drawn = 0
        self.lock = threading.Lock()
        self.alive = True
        self.ready = False
        self.pid = self.fd = None
        self.holds = []
        self.typed = []
        self.parsed = (None, [])
        self.env = self._environment()
        self._prepare_sandbox()

    # --- setup ---------------------------------------------------------

    def _environment(self):
        env = {k: v for k, v in os.environ.items() if not k.startswith("CLAUDE")}
        env.update(
            GALAXY_DIR=str(self.galaxy_dir),
            GALAXY_LEDGER_CONFIG_DIR=str(self.galaxy_dir / "ledger"),
            GALAXY_LEDGER_DATABASE_PATH=str(self.db_ledger),
            GALAXY_TIMELINE_DATABASE_PATH=str(self.db_timeline),
            GALAXY_TIMELINE_BIN=str(TIMELINE),
            TERM="xterm-256color",
        )
        return env

    def _prepare_sandbox(self):
        (self.galaxy_dir / "data").mkdir(parents=True, exist_ok=True)
        (self.galaxy_dir / "ledger").mkdir(parents=True, exist_ok=True)
        # The ledger's own defaults.
        printed = subprocess.run([str(self.ledger), "config"], env=self.env,
                                 capture_output=True, text=True).stdout
        config = json.loads(printed)
        (self.galaxy_dir / "ledger/config.json").write_text(json.dumps(config, indent=2))
        (self.galaxy_dir / "config.json").write_text(json.dumps(
            {"_schema_version": "0.0.1",
             "backups": {"enabled": False, "retention_days": 3, "path": ""}}))

    def _note(self, path):
        """A hook that adds a line to `path` each time it runs: when, and its input."""
        return {"type": "command", "async": True, "timeout": 10, "command":
                f"{{ date +%s; tr -d '\\n'; echo; }} | paste -d ' ' - - >> {shlex.quote(str(path))}"}

    def notes(self, path):
        """When this session ran the hook that notes in `path`, oldest first."""
        try:
            lines = path.read_text(errors="replace").splitlines()
        except OSError:
            return []
        return [datetime.fromtimestamp(int(line.split(" ", 1)[0]), timezone.utc)
                for line in lines if self.sid in line]

    def _dev_settings(self):
        """The installed hooks, with the ledger binary swapped for self.ledger."""
        installed = read_json(HOME / ".claude/settings.json") or {}
        hooks = installed.get("hooks")
        if not hooks:
            raise Failure("no hooks in ~/.claude/settings.json to copy; "
                          "run `make install` once so they exist")
        # In `command`, or in the last of the `args` that `/usr/bin/nice` is given.
        installed_text = json.dumps(hooks)
        text = installed_text.replace("~/.claude/galaxy/bin/galaxy-ledger", str(self.ledger))
        if text == installed_text:
            raise Failure("no ledger hook in ~/.claude/settings.json to point at "
                          f"{self.ledger}; run `make install` once so they exist")
        return {"hooks": json.loads(text), "skipDangerousModePermissionPrompt": True}

    def _write_settings(self):
        dev = self.ledger != INSTALLED_LEDGER
        settings = self._dev_settings() if dev else {"hooks": {}}
        # Neither is in the transcript while it matters: an idle notice never is,
        # and a reply's records can reach the file only once the reply is over.
        settings["hooks"].setdefault("Notification", []).append(
            {"matcher": "idle_prompt", "hooks": [self._note(self.notices_path)]})
        settings["hooks"].setdefault("MessageDisplay", []).append(
            {"hooks": [self._note(self.displays_path)]})
        path = self.sandbox / "settings.json"
        path.write_text(json.dumps(settings, indent=2))
        return ["--settings", str(path)] + (["--setting-sources", "project,local"] if dev else [])

    def start(self):
        claude = shutil.which("claude")
        if not claude:
            raise Failure("`claude` is not on PATH")
        argv = [claude, "--session-id", self.sid, "--model", self.model,
                "--dangerously-skip-permissions"] + self._write_settings()
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            try:
                os.chdir(self.cwd)
                os.execve(claude, argv, self.env)
            finally:
                os._exit(127)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 160, 0, 0))
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        while self.alive:
            try:
                ready, _, _ = select.select([self.fd], [], [], 0.25)
                if not ready:
                    continue
                data = os.read(self.fd, 65536)
            except OSError:
                break
            if not data:
                break
            with self.lock:
                self.screen.extend(data)
                self.drawn += len(data)
                del self.screen[:-200_000]
            # Queries a TUI may wait on. The kitty keyboard query goes
            # unanswered, which keeps "\x1b" meaning a bare Escape.
            if b"\x1b[6n" in data:
                os.write(self.fd, b"\x1b[1;1R")
            if b"\x1b[c" in data:
                os.write(self.fd, b"\x1b[?62;22c")
        self.alive = False

    def wait_ready(self):
        def state():
            with self.lock:
                screen = bytes(self.screen)
            if (b"SessionStart" in screen or b"Ledger active" in screen) \
                    and KITTY_PUSH.search(screen):
                return "ready"
            if re.search(r"trust(thefilesin)?thisfolder", squash(self.text()).lower()):
                return "untrusted"
            return None
        reached = self.wait(state)
        if reached == "untrusted":
            raise Failure(f"Claude Code is asking whether to trust {self.cwd}. Accept that once "
                          "in an interactive `claude` there, or pass --cwd (CWD= for make) "
                          "naming a folder it already trusts")
        if not reached:
            raise Failure("the session never showed its SessionStart hook and "
                          "kitty keyboard push; last screen:\n" + self.tail())
        if not self.wait(self.lsid):
            raise Failure("the session never registered in the sandbox ledger")
        self.ready = True
        time.sleep(2)

    def stop(self):
        for hold in self.holds:
            hold.release()
        if self.pid is None:
            return
        # Before ready, keystrokes go to whatever dialog is holding the session.
        if self.ready and self.alive:
            try:
                os.write(self.fd, b"\x15/exit")
                time.sleep(0.15)
                os.write(self.fd, self.submit_bytes[0])
            except OSError:
                pass
            if self._exited(30):
                self.alive = False
                return
        self.alive = False
        for sig in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.kill(self.pid, sig)
            except OSError:
                return
            if self._exited(10):
                return

    def _exited(self, limit):
        end = time.monotonic() + limit
        while time.monotonic() < end:
            try:
                if os.waitpid(self.pid, os.WNOHANG)[0]:
                    return True
            except OSError:
                return True
            time.sleep(0.2)
        return False

    def text(self, since=0):
        """What the session has drawn, or only what it drew after byte `since`."""
        with self.lock:
            kept = min(len(self.screen), self.drawn - since)
            raw = bytes(self.screen[len(self.screen) - kept:]).decode("utf-8", "replace")
        return re.sub(r"\x1b\[[0-9;?<>=]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(\x07|\x1b\\)", "", raw)

    def tail(self, lines=15):
        rows = [r.rstrip() for r in self.text().replace("\r", "\n").split("\n") if r.strip()]
        return "\n".join("    | " + r[:140] for r in rows[-lines:])

    # --- waiting -------------------------------------------------------

    def wait(self, pred, limit=GIVE_UP):
        """Until `pred` is true, or None if it never is. Ends early with the session."""
        end = time.monotonic() + limit
        while True:
            last_look = time.monotonic() >= end
            value = pred()
            if value:
                return value
            if not self.alive:
                raise Failure("the Claude Code session ended; last screen:\n" + self.tail())
            if last_look:
                return None
            time.sleep(0.2)

    def working(self):
        """What Claude Code still has to do, or None once it is at rest."""
        self.typed = [(text, since) for text, since in self.typed
                      if not self.accounted(text, since)]
        acts = self.activity()
        last_at, ended = max(acts) if acts else (None, True)
        noticed = self.idle_notice()
        if noticed and last_at and noticed > last_at \
                and all(noticed > since for _, since in self.typed):
            # Some messages leave the queue with no record. This settles it.
            return None
        if self.typed:
            return f"no record yet of the prompt {self.typed[0][0][:40]!r}"
        if not ended:
            return "a turn is still running"
        if self.waiting():
            return "a message is still queued"
        if self.running_tasks():
            return "a background task is still running"
        return None

    def untracked(self):
        """Prompts the ledger has yet to open a turn for.

        Its hook can run after the turn is over, and opens one even then. A
        prompt that joined another's turn never gets one, so an idle report ends
        the wait.
        """
        rows = [r.msg for r in self.timeline_since(0) if r.type == "turn:initiated"]
        noticed = self.idle_notice()
        out = []
        for r in self.records():
            if r.get("type") != "user" or not r.get("promptSource") or r.get("isMeta"):
                continue
            words = (words_of((r.get("message") or {}).get("content")) or "").replace("\n", " ")
            if noticed and noticed > parse_ts(r["timestamp"]):
                continue
            if words and not any(msg.startswith(words[:200]) for msg in rows):
                out.append(words)
        return out

    def unsettled(self):
        if self.working():
            return self.working()
        if self.untracked():
            return f"the ledger has not tracked {self.untracked()[0][:40]!r}"
        return f"left behind: {', '.join(self.leftovers())}" if self.leftovers() else None

    def quiet(self, first):
        """The turn records since `first`, once Claude Code and the ledger are done."""
        if not self.wait(lambda: not self.working()):
            raise Failure(f"Claude Code never came to rest: {self.working()}")
        self.wait(lambda: not self.untracked())
        self.wait(lambda: not self.leftovers() and not self.unclosed(first))
        time.sleep(LINGER)
        return self.timeline_since(first)

    # --- input ---------------------------------------------------------

    def type_line(self, text):
        """Type a prompt and submit it once, confirming Claude Code took it."""
        since, blank = now(), self.drawn
        os.write(self.fd, b"\x15")
        time.sleep(0.2)
        os.write(self.fd, text.encode())
        # Submitting before the text is on screen can land in the same read as
        # it, which Claude Code treats as a paste.
        self.wait(lambda: squash(text)[-20:] in squash(self.text(blank)), KEY_UNBOUND)
        time.sleep(0.15)
        self.typed.append((text, since))
        # The other key is only for a session that hasn't yet shown which submits.
        for key in self.submit_bytes[:-1]:
            pressed = self.drawn
            os.write(self.fd, key)
            if self.wait(lambda: self.taken(text, since)
                         or "esctointerrupt" in squash(self.text(pressed)), KEY_UNBOUND):
                self.submit_bytes = [key]
                break
        else:
            os.write(self.fd, self.submit_bytes[-1])
        if not self.wait(lambda: self.taken(text, since)):
            raise Failure(f"Claude Code never accepted {text[:40]!r}; last screen:\n" + self.tail())
        self.submit_bytes = self.submit_bytes[-1:]

    def taken(self, text, since):
        """Whether Claude Code has taken a prompt, by its records or by the hook it ran."""
        for path in (self.state_path, self.pending_path):
            if ((read_json(path) or {}).get("user_message") or "").strip() == text:
                return True
        return bool(self.enqueued(text, since)) or self.delivered(text)

    def interrupt_like_galaxy(self):
        """`SessionManager.recordEscapeInterrupt`, in its order.

        Take the time first, clear the turn state, start recording the
        interrupt and let Escape through at once; open the queued turn only
        once the interrupt is written. Returns when it began and finished.
        """
        ended_at = now()
        state = read_json(self.state_path)
        if not state:
            os.write(self.fd, b"\x1b")
            return ended_at, now()
        self.state_path.unlink()
        record = subprocess.Popen(
            [str(TIMELINE), "record", "--ledger-session-id", str(self.lsid()),
             "--event-type", "turn:interrupted", "--source", "galaxy-app",
             "--duration-identifier", "turn--" + state["uuid"],
             "--detail-data", json.dumps({"user_message": state["user_message"]})],
            env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        os.write(self.fd, b"\x1b")
        record.wait()
        subprocess.run(
            [str(self.ledger), "open-queued-turn", "--session", self.sid,
             "--transcript-path", str(self.transcript() or ""),
             "--ended-at", iso_ms(ended_at), "--source", "galaxy-app/interrupt"],
            env=self.env, capture_output=True)
        return ended_at, now()

    # --- probes --------------------------------------------------------

    def q(self, db, sql, args=()):
        # Read-only, and never before the file exists: an open that creates
        # the database leaves the ledger's own migration of it half-done.
        if not db.exists():
            return []
        try:
            con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=2)
            try:
                return con.execute(sql, args).fetchall()
            finally:
                con.close()
        except sqlite3.Error:
            return []

    def lsid(self):
        rows = self.q(self.db_ledger, "select ledger_session_id from "
                      "ledger_session_identifiers where session_identifier=?", (self.sid,))
        return rows[0][0] if rows else None

    def transcript(self):
        hits = glob.glob(str(HOME / ".claude/projects/*" / f"{self.sid}.jsonl"))
        return Path(hits[0]) if hits else None

    def records(self):
        path = self.transcript()
        if not path:
            return []
        stat = path.stat()
        version = (stat.st_size, stat.st_mtime_ns)
        if self.parsed[0] != version:
            out = []
            for line in path.read_text(errors="replace").splitlines():
                try:
                    out.append(json.loads(line))
                except ValueError:
                    pass
            self.parsed = (version, out)
        return self.parsed[1]

    def queue_ops(self, since=None):
        ops = [Op(parse_ts(r["timestamp"]), r.get("operation"), r.get("reason"),
                  r.get("content") or "")
               for r in self.records()
               if r.get("type") == "queue-operation" and r.get("timestamp")]
        return sorted((o for o in ops if not since or o.at >= since), key=lambda o: o.at)

    def stops(self):
        return [r for r in self.records() if r.get("subtype") == "stop_hook_summary"]

    def activity(self):
        """(when, whether it ended a turn) for each thing Claude Code did."""
        out = []
        for r in self.records():
            if not r.get("timestamp") or r.get("isSidechain") or r.get("isMeta"):
                continue
            kind = r.get("type")
            if kind == "system" and r.get("subtype") == "stop_hook_summary":
                out.append((parse_ts(r["timestamp"]), True))
            elif kind == "user":
                words = words_of((r.get("message") or {}).get("content")) or ""
                out.append((parse_ts(r["timestamp"]),
                            words.startswith("[Request interrupted by user")))
            elif kind == "assistant" or (kind == "queue-operation"
                                         and r.get("operation") in ("enqueue", "dequeue")):
                out.append((parse_ts(r["timestamp"]), False))
        return out

    def waiting(self):
        """Messages queued and not yet out of the queue."""
        queue = []
        for o in self.queue_ops():
            if o.op == "enqueue":
                queue.append(o)
            elif o.op == "popAll":
                queue.clear()
            elif o.op == "dequeue" and queue:
                queue.pop(0)
            elif o.op == "remove":
                gone = next((q for q in queue if q.content == o.content), None) \
                    or next((q for q in queue if not q.content), None)
                if gone:
                    queue.remove(gone)
        return queue

    def running_tasks(self):
        started = {r["toolUseResult"]["backgroundTaskId"] for r in self.records()
                   if isinstance(r.get("toolUseResult"), dict)
                   and r["toolUseResult"].get("backgroundTaskId")}
        told = " ".join([o.content for o in self.queue_ops()]
                        + [d.text for d in self.deliveries()])
        return {t for t in started if f"<task-id>{t}</task-id>" not in told}

    def idle_notice(self):
        """When Claude Code last reported this session idle."""
        notices = self.notes(self.notices_path)
        return notices[-1] if notices else None

    def deliveries(self):
        """Each queued message Claude Code took, and whether a running turn took it."""
        out = []
        for r in self.records():
            attached = r.get("attachment") or {}
            if r.get("type") == "user" and r.get("sentAtMs"):
                out.append(Delivery(r["sentAtMs"], parse_ts(r["timestamp"]),
                                    words_of((r.get("message") or {}).get("content")) or "", False))
            elif attached.get("type") == "queued_command":
                queued = parse_ts(attached.get("timestamp") or r["timestamp"])
                out.append(Delivery(queued.timestamp() * 1000, parse_ts(r["timestamp"]),
                                    words_of(attached.get("prompt")) or "", True))
        return out

    def delivered(self, text):
        return any(r.get("type") == "user" and text in
                   (words_of((r.get("message") or {}).get("content")) or "")
                   for r in self.records()) or any(text in d.text for d in self.deliveries())

    def accounted(self, text, since):
        return self.delivered(text) or self.fate(text, since)[0] in ("absorbed", "cleared")

    def enqueued(self, text, since):
        """The record of a prompt being queued, which may not carry its text."""
        ops = [o for o in self.queue_ops(since) if o.op == "enqueue"]
        named = [o for o in ops if o.content.startswith(text)]
        if named:
            return named[-1]
        for o in reversed([o for o in ops if not o.content]):
            owner = next((d for d in self.deliveries() if
                          abs(d.queued_ms - o.at.timestamp() * 1000) <= SAME_INSTANT_MS), None)
            if not owner or owner.text.startswith(text):
                return o
        return None

    def fate(self, text, since):
        """What Claude Code did with a queued prompt: (fate, when)."""
        enqueued = self.enqueued(text, since)
        if not enqueued:
            return "never-queued", None
        # Read after it was found: the transcript only grows, so the record is here.
        ops = self.queue_ops(since)
        for d in self.deliveries():
            if d.folded and d.text.startswith(text):
                return "absorbed", d.at
        for o in ops[ops.index(enqueued) + 1:]:
            if o.op == "remove" and o.content.startswith(text):
                return "absorbed", o.at
            if o.op == "popAll":
                return "cleared", o.at
            if o.op == "dequeue":
                return "dequeued", o.at
        return "waiting", None

    def set_aside(self, text, did):
        """Whether the ledger holds a message behind the turn `did`, still open."""
        pending = read_json(self.pending_path) or {}
        # Read second: Stop deletes the state before it looks for a message.
        state = read_json(self.state_path) or {}
        return pending.get("user_message") == text and did == f"turn--{state.get('uuid')}"

    def timeline_max(self):
        rows = self.q(self.db_timeline, "select coalesce(max(id), 0) from events")
        return rows[0][0] if rows else 0

    def timeline_since(self, after_id):
        return [Row(*r[:5], (r[5] or "").replace("\n", " "))
                for r in self.q(self.db_timeline,
                                "select id, occurred_at, event_type, source, "
                                "duration_identifier, json_extract(detail_data, '$.user_message') "
                                "from events where id > ? and event_type like 'turn:%' "
                                "order by id", (after_id,))]

    def opened(self, text, first):
        return next((r for r in self.timeline_since(first)
                     if r.type == "turn:initiated" and r.msg.startswith(text)), None)

    def unclosed(self, first):
        rows = self.timeline_since(first)
        ended = {r.did for r in rows if r.type != "turn:initiated"}
        return [r for r in rows if r.type == "turn:initiated" and r.did not in ended]

    def follow_ups(self, did):
        """The messages the turn's end lists, or None if it has no such list."""
        rows = self.q(self.db_timeline, "select detail_data from events where event_type = "
                      "'turn:completed' and duration_identifier = ?", (did,))
        listed = json.loads(rows[0][0] or "{}").get("follow_up_messages") if rows else None
        return None if listed is None else [m.get("content") for m in listed]

    def leftovers(self):
        return [p.parent.name for p in (self.state_path, self.pending_path) if p.exists()]

    def left_open(self, first):
        """What this scenario's turns left behind, or None."""
        if any(r.type == "turn:abandoned" for r in self.timeline_since(first)):
            return "a turn was left open until the idle report closed it"
        if self.leftovers():
            return f"left behind: {', '.join(self.leftovers())}"
        return "a turn never closed" if self.unclosed(first) else None

    def tool_results(self):
        """Every tool result's text, in transcript order."""
        out = []
        for r in self.records():
            msg = r.get("message") if r.get("type") == "user" else None
            content = msg.get("content") if isinstance(msg, dict) else None
            for block in content if isinstance(content, list) else []:
                if not isinstance(block, dict) or block.get("type") != "tool_result":
                    continue
                inner = block.get("content")
                out.append(inner if isinstance(inner, str) else " ".join(
                    b.get("text", "") for b in inner or [] if isinstance(b, dict)))
        return out

    def hold(self, name):
        self.holds.append(Hold(self.sandbox, name))
        return self.holds[-1]

    def oneshot_command(self, word):
        """A `claude -p` for the session to run, placed as a plugin hook's is.

        CLAUDE_CLI_SESSION_ID is passed on purpose. This harness strips it from
        the session, but a Claude Persona or Galaxy session carries it and every
        child inherits it -- which is what lets a nested one-shot pass itself
        off as a resume of the session running it.
        """
        argv = ["claude", "-p", "--model", self.model]
        if self.ledger != INSTALLED_LEDGER:
            argv += ["--settings", str(self.sandbox / "settings.json"),
                     "--setting-sources", "project,local"]
        argv.append(f"Reply with only the word {word}.")
        return f"CLAUDE_CLI_SESSION_ID={self.sid} " + " ".join(shlex.quote(a) for a in argv)


# --- scenarios -------------------------------------------------------------

def start_turn(s, text, first):
    """Type a prompt and return the turn the ledger opened for it."""
    s.type_line(text)
    opened = s.wait(lambda: s.opened(text, first))
    if not opened:
        raise Failure("the first turn never started")
    return opened.did


def start_reply(s, text, first, stops):
    """A turn whose reply has begun, so a message sent now is queued behind it."""
    shown = len(s.notes(s.displays_path))
    did = start_turn(s, text, first)
    if not s.wait(lambda: len(s.notes(s.displays_path)) > shown or len(s.stops()) > stops):
        raise Failure("the first turn was never answered")
    if len(s.stops()) > stops:
        raise Inconclusive("the first turn ended before a message could be queued")
    return did


def queue_behind(s, text, did, stops):
    """Type a message mid-turn. Whether the ledger set it aside before the turn ended."""
    s.type_line(text)
    return s.wait(lambda: "aside" if s.set_aside(text, did)
                  else "ended" if len(s.stops()) > stops else None) == "aside"


def from_else(opened):
    return f"; {opened.source} opened it" if opened else ""


def stop_verdict(s, queued, did, aside, since, first, stops):
    """Whether a message queued behind the turn `did` was tracked from its Stop."""
    rows = s.quiet(first)
    if len(s.stops()) <= stops:
        return "INCONCLUSIVE", "the first turn ended without a Stop"
    fate, picked_up = s.fate(queued, since)
    stop_done = parse_ts(s.stops()[stops]["timestamp"])
    opened = [r for r in rows if r.type == "turn:initiated" and r.did != did]
    if fate == "absorbed" or (fate == "dequeued" and picked_up < stop_done):
        if opened or s.left_open(first):
            return "FAIL", "a turn was opened for a message the running turn absorbed"
        return "PASS", "folded into the running turn; correctly opened nothing"
    if fate != "dequeued":
        return "INCONCLUSIVE", f"the queued message was {fate}"
    ended = next((r.id for r in rows if r.type == "turn:completed" and r.did == did), None)
    mine = [r for r in opened if r.msg.startswith(queued)]
    hit = next((r for r in mine if r.source == "galaxy-ledger/stop"), None)
    if not hit:
        if mine and not aside and ended and mine[0].id > ended:
            return "INCONCLUSIVE", "the message's own hook ran only after the first turn " \
                                   f"ended; its turn opened from {mine[0].source}"
        return "FAIL", "no galaxy-ledger/stop turn opened for the queued message" \
            + from_else(mine[0] if mine else None)
    if not ended or ended > hit.id:
        return "FAIL", "the new turn's start was recorded before the old turn's end"
    if not any(r.type == "turn:completed" and r.did == hit.did for r in rows):
        return "FAIL", "the queued message's turn never closed"
    if s.left_open(first):
        return "FAIL", s.left_open(first)
    gap = (picked_up - stop_done).total_seconds() * 1000
    return "PASS", f"opened at Stop; picked up {gap:.0f}ms after the Stop hook finished"


def queued_at_stop(s):
    since, first, stops = now(), s.timeline_max(), len(s.stops())
    did = start_reply(s, "Explain in about 1200 words how a lighthouse lens works. Use no tools.",
                      first, stops)
    queued = f"{MARK} one: reply with only the word ok."
    aside = queue_behind(s, queued, did, stops)
    return stop_verdict(s, queued, did, aside, since, first, stops)


def taken_mid_turn(s):
    since, first, stops = now(), s.timeline_max(), len(s.stops())
    hold = s.hold("mid-turn")
    did = start_turn(s, "Run this exact command with the Bash tool, in the foreground and with "
                        f"a timeout of 600000: {hold.command} . It takes a while and prints "
                        "nothing. When it returns, reply with only the word finished.", first)
    s.wait(lambda: hold.running() or len(s.stops()) > stops)
    if not hold.running() or len(s.stops()) > stops:
        return "INCONCLUSIVE", "the agent never ran the command, so no tool was in use"
    message = f"{MARK} two: end your reply with the word pelican."
    queue_behind(s, message, did, stops)
    hold.release()
    rows = s.quiet(first)
    if len(s.stops()) <= stops:
        return "INCONCLUSIVE", "the turn ended without a Stop"
    fate, at = s.fate(message, since)
    if fate != "absorbed" and not (
            fate == "dequeued" and at < parse_ts(s.stops()[stops]["timestamp"])):
        return "INCONCLUSIVE", f"the message was {fate}, not taken into the running turn"
    listed = s.follow_ups(did)
    if listed is None:
        return "FAIL", "the turn's end has no list of the messages it took"
    if listed != [message]:
        return "FAIL", f"the turn took one message and its end lists {listed}"
    if any(r.type == "turn:initiated" and r.did != did for r in rows):
        return "FAIL", "a turn was opened for a message the running turn took"
    if s.left_open(first):
        return "FAIL", s.left_open(first)
    return "PASS", "taken into the running turn, and listed once at its end"


def queued_interrupt(s):
    since, first, stops = now(), s.timeline_max(), len(s.stops())
    did = start_reply(s, "Explain in about 1200 words how a ship's chronometer works. "
                         "Use no tools.", first, stops)
    queued = f"{MARK} three: reply with only the word ok."
    aside = queue_behind(s, queued, did, stops)
    if not aside or len(s.stops()) > stops or not s.state_path.exists():
        # Too late to interrupt, but what the message became still counts.
        status, detail = stop_verdict(s, queued, did, aside, since, first, stops)
        if status == "FAIL":
            return status, detail
        return "INCONCLUSIVE", "the turn ended before it could be interrupted"
    ended_at, done_at = s.interrupt_like_galaxy()
    missed = s.pending_path.exists()
    rows = s.quiet(first)
    fate, picked_up = s.fate(queued, since)
    if fate != "dequeued":
        return "INCONCLUSIVE", f"the queued message was {fate}"
    if picked_up <= ended_at:
        return "INCONCLUSIVE", "picked up before the Escape; the turn had already ended"
    if missed:
        return "FAIL", "the queued message was still waiting after Galaxy's command"
    interrupted = next((r for r in rows if r.type == "turn:interrupted"), None)
    # A late display hook of the interrupted reply can take the message first.
    openers = ("galaxy-app/interrupt", "galaxy-ledger/message-display")
    hit = next((r for r in rows if r.type == "turn:initiated"
                and r.source in openers and r.msg.startswith(queued)), None)
    if not interrupted or not hit:
        opened = s.opened(queued, first)
        replied = any(r.get("type") == "assistant"
                      and picked_up < parse_ts(r["timestamp"]) < done_at for r in s.records())
        if interrupted and opened and replied:
            return "INCONCLUSIVE", "the agent answered before Galaxy's command had run"
        return "FAIL", "no turn opened for the queued message" + from_else(opened)
    if hit.id < interrupted.id:
        return "FAIL", "the new turn's start was recorded before the interrupt"
    if not any(r.type == "turn:completed" and r.did == hit.did for r in rows):
        return "FAIL", "the queued message's turn never closed"
    if s.left_open(first):
        return "FAIL", s.left_open(first)
    margin = (picked_up - ended_at).total_seconds() * 1000
    return "PASS", f"keystroke timestamp {margin:.0f}ms before the pickup" + from_else(hit)


def batched(s):
    since, first, stops = now(), s.timeline_max(), len(s.stops())
    hold = s.hold("batched")
    did = start_turn(s, "Make two separate Bash tool calls, each with run_in_background set to "
                        f"true, both running exactly: {hold.command} . Do not wait for them or "
                        "check on them. After starting both, reply with only: started.", first)
    if not s.wait(lambda: len(s.stops()) > stops):
        return "FAIL", "the turn that starts the tasks never finished"
    s.wait(lambda: any(r.type == "turn:completed" for r in s.timeline_since(first)))
    s.wait(lambda: hold.running() >= len(s.running_tasks()))
    started = len(s.running_tasks())
    # Ahead of now, so both copies have read it and end at the same instant.
    hold.release(after=5)
    rows = s.quiet(first)
    if started != 2:
        return "INCONCLUSIVE", f"the agent left {started} tasks running, not two"
    ops = s.queue_ops(since)
    notes = [o for o in ops if o.op == "enqueue" and o.content.startswith("<task-notification>")]
    together = any(
        b.at - a.at <= timedelta(milliseconds=50)
        and sum(1 for o in ops if o.op == "dequeue"
                and timedelta(0) <= o.at - b.at <= timedelta(milliseconds=50)) >= 2
        for a, b in zip(notes, notes[1:]))
    if not together:
        return "INCONCLUSIVE", "the notifications arrived separately, so the batched case did not occur"
    launched = next((r for r in rows if r.type == "turn:completed" and r.did == did), None)
    later = [r for r in rows if launched and r.id > launched.id]
    opens = [r for r in later if r.type == "turn:initiated"]
    phantom = [r for r in opens if r.source == "galaxy-ledger/stop"]
    if phantom:
        return "FAIL", "a phantom turn was opened for the second notification"
    if len(opens) != 1:
        return "FAIL", f"expected one turn for the batch, found {len(opens)}"
    if s.left_open(first):
        return "FAIL", s.left_open(first)
    return "PASS", "two notifications delivered in one turn; no phantom turn"


def idle_backstop(s):
    # Claude Code reports idle once, a minute after a turn. This turn's report
    # is the one the stale turn has to be there for.
    first = s.timeline_max()
    start_turn(s, "Reply with only the word idle.", first)
    s.quiet(first)
    last_act = max(at for at, _ in s.activity())
    first = s.timeline_max()
    stale = str(uuid.uuid4())
    s.state_path.parent.mkdir(parents=True, exist_ok=True)
    s.state_path.write_text(json.dumps({
        "uuid": stale, "user_message": "planted stale turn",
        "initiated_at": (now() - timedelta(minutes=5)).strftime("%Y-%m-%dT%H:%M:%SZ")}))
    planted = now()

    def reported():
        notice = s.idle_notice()
        return notice if notice and notice > last_act else None

    closed = s.wait(lambda: not s.state_path.exists())
    closed_after = (now() - planted).total_seconds()
    if not closed:
        s.state_path.unlink(missing_ok=True)
        if not reported():
            return "FAIL", f"Claude Code never reported idle in {GIVE_UP}s"
        # The notice's stamp is whole seconds, rounded down.
        if reported() + timedelta(seconds=1) < planted:
            return "INCONCLUSIVE", "the idle report came before the stale turn was planted"
        return "FAIL", "the stale turn was still open after the idle report"
    if not s.wait(lambda: any(r.type == "turn:abandoned" and r.source == "galaxy-ledger/idle"
                              and r.did == "turn--" + stale for r in s.timeline_since(first))):
        return "FAIL", "the turn was removed but no turn:abandoned was recorded"
    return "PASS", f"stale turn closed {closed_after:.0f}s after it was planted"


def nested_oneshot(s):
    word = "PELICAN"
    first, stops = s.timeline_max(), len(s.stops())
    count = "select count(*) from {}"
    ids_before = s.q(s.db_ledger, count.format("ledger_session_identifiers"))
    pids_before = s.q(s.db_ledger, count.format("ledger_session_pids"))
    s.type_line("Run this exact command with the Bash tool, then reply with only the "
                f"word it printed: {s.oneshot_command(word)}")
    if not s.wait(lambda: len(s.stops()) > stops):
        return "FAIL", "the turn running the one-shot never finished"
    s.quiet(first)
    if not any(word in r for r in s.tool_results()):
        return "INCONCLUSIVE", "the nested claude never answered, so the case did not occur"
    events = s.q(s.db_timeline, "select event_type, source from events "
                 "where id > ? order by id", (first,))
    strays = [e for e, _ in events if e in ("session:started", "session:ended", "turn:abandoned")]
    if strays:
        return "FAIL", f"the one-shot reached the session: {', '.join(strays)}"
    turns = [e for e, _ in events if e.startswith("turn:")]
    if turns != ["turn:initiated", "turn:completed"]:
        return "FAIL", f"expected the one turn to open and close, found {turns}"
    if s.q(s.db_ledger, count.format("ledger_session_identifiers")) != ids_before \
            or s.q(s.db_ledger, count.format("ledger_session_pids")) != pids_before:
        return "FAIL", "the one-shot's identifier or pid joined the session"
    if s.leftovers():
        return "FAIL", f"left behind: {', '.join(s.leftovers())}"
    return "PASS", "a claude -p run inside the session left it untouched"


SCENARIOS = {
    "queued-at-stop": queued_at_stop,
    "taken-mid-turn": taken_mid_turn,
    "queued-interrupt": queued_interrupt,
    "batched": batched,
    "idle-backstop": idle_backstop,
    "nested-oneshot": nested_oneshot,
}


def run_scenario(s, name):
    try:
        if not s.wait(lambda: not s.unsettled()):
            return Result(name, "NOT RUN", f"the session never settled: {s.unsettled()}")
    except Failure as e:
        return Result(name, "NOT RUN", str(e))
    try:
        return Result(name, *SCENARIOS[name](s))
    except Failure as e:
        return Result(name, "FAIL", str(e))
    except Inconclusive as e:
        return Result(name, "INCONCLUSIVE", str(e))


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--ledger", type=Path, default=INSTALLED_LEDGER,
                        help="galaxy-ledger binary the session's hooks run (default: installed)")
    parser.add_argument("--model", default="haiku")
    parser.add_argument("--only", help="comma-separated scenarios: " + ", ".join(SCENARIOS))
    parser.add_argument("--cwd", type=Path, default=REPO,
                        help="directory the session starts in; must be trusted (default: repo root)")
    parser.add_argument("--keep", action="store_true",
                        help="keep the sandbox and transcript even when everything passes")
    args = parser.parse_args()

    ledger = args.ledger.expanduser().resolve()
    names = args.only.split(",") if args.only else list(SCENARIOS)
    unknown = [n for n in names if n not in SCENARIOS]
    if unknown:
        parser.error(f"unknown scenario: {', '.join(unknown)}")
    for binary in (ledger, TIMELINE):
        if not os.access(binary, os.X_OK):
            parser.error(f"not executable: {binary}")

    sandbox = Path(tempfile.mkdtemp(prefix="galaxy-e2e-"))
    s = Session(sandbox, ledger, args.model, args.cwd)
    color = sys.stdout.isatty()
    paint = {"PASS": "32", "FAIL": "31", "INCONCLUSIVE": "33", "NOT RUN": "33"}

    print("galaxy-ledger turn tracking, end to end")
    print(f"  session  {s.sid}\n  sandbox  {sandbox}\n  hooks    {ledger}")
    print(f"  submit   {'reserved chord' if s.submit_bytes[0] == RESERVED_SUBMIT else 'Return'}"
          f"\n  model    {args.model}\n", flush=True)

    results = []
    try:
        s.start()
        s.wait_ready()
        for name in names:
            result = run_scenario(s, name)
            status = f"\033[{paint[result.status]}m{result.status}\033[0m" if color else result.status
            print(f"  {result.name:<17} {status:<{21 if color else 12}} {result.detail}", flush=True)
            results.append(result)
    except Failure as e:
        results.append(Result("setup", "FAIL", str(e)))
        print(f"  setup  FAIL  {e}")
    finally:
        ran = {c for r in s.stops() for c in
               [h.get("command", "") for h in (r.get("hookInfos") or []) if isinstance(h, dict)]}
        s.stop()

    stop_hooks = [c for c in ran if "on-stop" in c]
    if stop_hooks and not any(str(ledger) in c or (ledger == INSTALLED_LEDGER
                                                   and "galaxy/bin/galaxy-ledger" in c)
                              for c in stop_hooks):
        results.append(Result("hooks", "FAIL", f"the session ran {stop_hooks[0]}, not {ledger}"))
        print(f"  hooks  FAIL  the session ran {stop_hooks[0]}, not {ledger}")

    counts = {k: sum(r.status == k for r in results) for k in paint}
    print(f"\n  {counts['PASS']} passed, {counts['FAIL']} failed, "
          f"{counts['INCONCLUSIVE']} inconclusive, {counts['NOT RUN']} not run")

    unclean = counts["FAIL"] or counts["NOT RUN"]
    transcript = s.transcript()
    if unclean or args.keep:
        print(f"  kept: {sandbox}" + (f"\n        {transcript}" if transcript else ""))
    else:
        shutil.rmtree(sandbox, ignore_errors=True)
        if transcript:
            transcript.unlink(missing_ok=True)
    sys.exit(1 if unclean else 0)


if __name__ == "__main__":
    main()
