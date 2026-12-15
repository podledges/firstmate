# Room light alert

A chat message is not a signal when nobody is reading chat.
The light alert makes a smart-home lamp pair pulse red when something needs the captain physically, and then puts the lamps back exactly as they were.
It is two separate pieces, so a new alert reuses the signal without changing it.

- `bin/fm-light-alert.sh` is the signal. One command, `pulse <reason>`, alternates the lamps between an alert colour and their own prior appearance for a few seconds, then restores them. It knows nothing about why it was called.
- `bin/fm-light-alert-tick.sh` is the conditions. It decides when to call the signal, rate-limits each event, and names the event in the reason it passes. The watcher starts it on its own poll, detached.

Both are off until configured, and an absent config means disabled, so a clone never reaches for a stranger's lamps.

## Setup

`config/light-alert` (local, gitignored) names the lamps and the Home Assistant address.
It needs `enabled=1`, `base_url`, and `entities` (comma-separated `light.` ids); everything else has a default listed in the header of `bin/fm-light-alert.sh`.
The Home Assistant token is read at run time from the file Home Assistant clients already use (`token_file`, or the `[home_assistant]` table of `%APPDATA%/podlehome/config.toml`).
It is never copied into this repository, a config file, a log, or a wake.

`config/light-alert-conditions` (local, gitignored) turns conditions on and names their events:

```
pane_blocked_enabled=1
pane_blocked_event=pane-blocked
pane_blocked_interval_secs=1200
fleet_idle_enabled=1
fleet_idle_event=fleet-idle
fleet_idle_interval_secs=1200
```

The event names, intervals, and enabled flags are configuration, not logic; `bin/fm-light-alert-tick.sh status` shows what is resolved, what holds right now, and when each event last fired, without pulsing.

## What one pulse guarantees

The pulse reads both lamps, snapshots them with Home Assistant's own scene, alternates alert colour and each lamp's own colour for `duration_secs`, then restores the scene.
Restoring is the part that must not be approximate, because the lamps are Tuya devices driven through a cloud: they have been seen reporting a reading hours old while still obeying commands.
So a restore is confirmed only when each lamp reports an appearance that matches the capture, carries a newer `last_reported` stamp than the capture saw, and holds that for `stable_secs`.
A restore that cannot be confirmed is retried, with direct per-lamp calls added from the second attempt, and only then reported loudly: an error log line, a queued `check: light-alert` wake, and exit status 2.
The pulse is command-budgeted (`max_commands`) because a fast burst saturates the cloud and lets a late command overtake the restore.
An interrupted pulse still sends a restore before it exits, and says it could not verify it.

Every other failure is quiet: an unreachable Home Assistant, a missing token or tool, or a disabled config is one log line and exit 1, so the alarm can never become the thing that breaks supervision.

## Conditions

`pane-blocked` fires for a worker stuck behind an on-screen dialog only the captain can answer, the case `bin/fm-control.sh` refuses with a composer-pending verdict.
A pane counts when its agent is alive, the shared input guard refuses input with a composer verdict, the pane has not changed for `pane_blocked_dwell_secs`, and it shows dialog evidence (a named blocking dialog, a launch-prompt signature, or a selected numbered option beside a confirm or cancel footer).
An ordinary open decision never counts: a worker parked on a question sits at an empty composer, which is queued work, not a stuck worker.

`fleet-idle` fires when work is outstanding but nobody is doing it.
Useful work is a worker whose current state reads `working` from a running pipeline step, or from a busy harness whose pane has changed within `fleet_idle_window_secs`.
The fleet is idle when none has progressed for that window and at least one in-flight backlog item has a worker whose state is blocked, failed, or unknown, or reads busy from the pane alone with a pane unchanged for that window (a wedged harness).
The fleet is scanned at most once every 300 seconds, due or not, so the crew-state reader is not run on every tick; a fire can therefore land up to 300 seconds after the interval elapses. Between fires the same scan keeps the progress clock current.
Parked decisions, declared waits, finished workers, leftover records, and an empty fleet are not idle; `fleet_idle_count_decisions=1` opts parked decisions in.

Each event fires at most once per interval however many workers match, naming how many, and stops the moment its condition clears.
The last-fired time is durable, so a watcher restart keeps the cadence.

## Adding an alert

Write a `cond_<name>` function in `bin/fm-light-alert-tick.sh` that sets the match count and detail and returns 0 when it holds, add its name to `CONDITIONS`, its phrase to `condition_reason`, and its keys to the defaults.
Nothing in `bin/fm-light-alert.sh` changes.

## Not covered

Quiet hours, escalating patterns that change with how long something has been stuck, and any lighting other than the configured lamps are out of scope.
