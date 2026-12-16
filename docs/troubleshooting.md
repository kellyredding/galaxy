# Troubleshooting

- [Full Disk Access and 1Password](#full-disk-access-and-1password)
- [A split conversation](#a-split-conversation)
- [A keystroke that doesn't fire](#a-keystroke-that-doesnt-fire)
- [Is the running app the one you built?](#is-the-running-app-the-one-you-built)
- [galaxy:// opens the wrong copy](#galaxy-opens-the-wrong-copy)

## Full Disk Access and 1Password

Signing reads the release identity with 1Password's CLI, `op`, which reads
files in 1Password's shared data folder, and macOS charges that to the app that
started it: Galaxy, when it runs from a Galaxy terminal. macOS checks Galaxy's
Full Disk Access first. When that doesn't apply, it falls back to its App Data
check, "Galaxy.app would like to access data from other apps", and an Allow
there lasts only as long as the Galaxy process. MEASURED from the privacy log:
each Galaxy launch prompted on its first `op` call and never again in that
process, and Apple's Terminal did the same. Until it's answered, a signed step
run from a Galaxy terminal stalls, and the dialog can open on another monitor.

The grant is tied to Galaxy's signing identity (`identifier
"com.kellyredding.Galaxy" and certificate leaf = …`), which local and published
builds share, at the same path. MEASURED: it held across a relaunch.

### A stale grant

A grant made for an earlier signing identity goes stale without saying so. The
Full Disk Access switch reads off while Files & Folders still lists Full Disk
Access under Galaxy, and the prompt returns on every launch. The installer
reports one from the last half hour at the end of every install, and so does
`galaxy doctor`, run on demand, through ReleaseKit's install check
(`releasekit-update --doctor`). The privacy log names it, and reading the log
prompts for nothing:

```bash
log show --last 10m --style compact --predicate \
  'process == "tccd" AND (eventMessage CONTAINS "Failed to match" OR eventMessage CONTAINS "AUTHREQ_PROMPTING")'
```

`Failed to match existing code requirement for subject com.kellyredding.Galaxy
and service kTCCServiceSystemPolicyAllFiles` is a stale grant. Screen Recording
(`kTCCServiceScreenCapture`) has shown the same stale failure.

The fix is in System Settings › Privacy & Security › Full Disk Access: remove
Galaxy with "–", add `~/Applications/Galaxy.app` back with "+", switch it on,
and relaunch Galaxy.

### What doesn't help

- `OP_BIOMETRIC_UNLOCK_ENABLED=true` does not avoid the App Data prompt.
  MEASURED in a freshly launched Galaxy.
- An ad-hoc signature: it gives Galaxy a different identity, and the grant
  stops matching. `bin/package` refuses without `op` or A+'s key source rather
  than falling back, and `install.sh` refuses an archive holding anything
  the release certificate didn't sign.

### "You are not currently signed in"

`op` run from a Galaxy whose bundle has just been replaced fails at once with
"You are not currently signed in", with no prompt in the privacy log, and works
after Galaxy is relaunched. MEASURED; the cause is unknown. Signing stops with
"relaunch Galaxy, then run again" when it sees it. It hits any signed install
run from Galaxy right after `galaxy update --local`, another app's included.

## A split conversation

Resuming a conversation another process still holds continues it in a new
transcript ([sessions](sessions.md#the-resume-guard)). To see whether that
happened:

- **A `continued-in` record means the conversation was held when it was
  resumed:**

  ```bash
  grep -c '"continued-in"' ~/.claude/projects/<dir>/<id>.jsonl
  ```

- **Who holds what right now:**

  ```bash
  claude agents --json | jq -c '.[] | select(.pid != null) | {pid, sessionId, kind, status}'
  ```

  Claude Code also keeps `~/.claude/sessions/<pid>.json` for each live
  process, with the conversation's current `sessionId`.

- **Orphaned `claude` processes,** whose parent is now launchd:

  ```bash
  ps -A -o pid=,ppid=,lstart=,comm= \
    | awk '$2==1 && ($NF ~ /(^|\/)claude$/ || $NF ~ /\/claude\/versions\//)'
  ```

  Match the binary's name, not "claude" anywhere in the path: Galaxy's own
  tools live under a path containing `claude`, and a ledger hook's background
  job reparented to launchd otherwise shows up as a false hit. The second
  pattern catches a `claude` started from its versioned binary path. Stop an
  orphan only by its exact pid.

## A keystroke that doesn't fire

Galaxy builds its menus in code, and the built menu can differ from what the
source appears to say, most often because **two items claiming one key
equivalent leave one of them silently unbound**. There's no build error, no
runtime warning, and the menu still reads correctly. `MenuKeyEquivalentAudit`
reports that at launch, on the `menu-audit` channel; silence means no duplicate.

Rule things out cheapest first:

1. Is the binding claimed twice?
   `grep 'Galaxy/menu-audit' ~/.claude/galaxy/galaxy.log`
2. Dump the live menu: is the item present, and matchable? Walk
   `NSApp.mainMenu` from a temporary monitor and log each matching item's
   modifier mask, `isEnabled`, `isHidden` and selector, with `GalaxyLog.dbg`.
3. Log `validateMenuItem`: is it reached, and what does it return?
4. Only then read the source.

Two facts worth keeping: `performKeyEquivalent` reaches the view hierarchy
**before** the menu bar, so a mounted but invisible view can take a key; and a
key equivalent carrying **no modifier** loses to whatever holds first
responder, which is why the terminal has to give up focus when it stops being
the visible surface.

A keystroke that works but is missing from the ⌘/ cheat sheet has no row in
`KeystrokeCatalog`; nothing checks for that.

## Is the running app the one you built?

Galaxy logs to `~/.claude/galaxy/galaxy.log`, one channel per subject
(`Models/GalaxyLog.swift`):

```bash
grep 'Galaxy/<channel>' ~/.claude/galaxy/galaxy.log | tail -40
```

Before trusting an empty result, confirm the running process started after the
build: an absent log line and a stale binary look the same.

```bash
ps aux | grep "[G]alaxy.app/Contents/MacOS/Galaxy" | awk '{print $2, $9}'
stat -f '%Sm' ~/Applications/Galaxy.app/Contents/MacOS/Galaxy
```

## galaxy:// opens the wrong copy

Copies of Galaxy.app share a bundle id, and macOS can route `galaxy://` links
to any registered copy. The only one that should be registered is
`~/Applications/Galaxy.app`. `galaxy doctor` reports when that one isn't
registered, unregisters every copy an Xcode build left (a path under
`/DerivedData/` or `/Build/Products/`), and lists any other copy for you to
remove. It never deletes a file, and a dev Galaxy that's running keeps
running; only `galaxy://` links, Spotlight and `open -a` move to the installed
copy.

Every xcodebuild registers the app it builds before the build finishes.
`GalaxyApp/Makefile`'s `build` and `release` unregister their own product
however xcodebuild ends, and `install.sh` unregisters any
`*/Build/Products/*/Galaxy.app`. A stray registration therefore means
something registered the app outside the Makefile, such as an Xcode run or a
build killed with SIGKILL. One appeared for an unchanged Debug bundle with no
build in reach and its cause wasn't found, so run `galaxy doctor` rather than
assuming the Makefile covers it.

Places stale copies turn up:

- `<checkout>/GalaxyApp/build/Build/Products/*/Galaxy.app`, in any checkout
- `~/Library/Developer/Xcode/DerivedData/GalaxyApp-*/Build/Products/*/Galaxy.app`
- `<checkout>/GalaxyApp/build/Build/Products/Release/Galaxy.app.bak`

List what's registered:

```bash
/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister -dump | grep -B1 "galaxy" | grep -i "path.*Galaxy.app"
```

Unregister a stale copy, then delete it if it's still on disk:

```bash
/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister -u /path/to/stale/Galaxy.app
```
