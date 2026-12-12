# Captain inbox note -> watcher delivery: live transcript

All runs use disposable lab homes minted with `bin/fm-lab-home.sh create "$(mktemp -d /tmp/fm-lab.XXXXXX)"`,
the real `bin/fm-inbox.sh note` CLI (the command the Telegram/hermes path uses to queue a captain
note) and the real `bin/fm-watch.sh` started in the shape the Claude Stop hook starts it
(`FM_WATCH_HANDLING_SUCCESSOR=1`). A watcher "delivers" by printing its wake reason on stdout and
exiting - that line is what the Stop hook hands the model. `EXIT=124` is the 60s/40s/20s `timeout`
firing, i.e. the watcher was still sitting there with nothing delivered.

## 1. The captain sends a decision (fixed build) - delivered on the watcher's own cadence

```
$ FM_HOME=$LAB bin/fm-inbox.sh note "decision: ship the watcher own-queue poll"
queued 1797044751-P4aaYD
  decision: ship the watcher own-queue poll
  firstmate will pick this up at its next check.

$ cat $LAB/state/.wake-queue
1797044751	1	check	inbox:1797044751-P4aaYD	check: captain inbox note 1797044751-P4aaYD - decision: ship the watcher own-queue poll

$ timeout 60 FM_HOME=$LAB FM_POLL=1 FM_WATCH_HANDLING_SUCCESSOR=1 bin/fm-watch.sh
check: queued wake pending delivery
EXIT=0 elapsed=0s
```

State after the close - the queue row is untouched (the drain, not the watcher, consumes it) and the
new durable watermark records what the close covered:

```
$ cat $LAB/state/.wake-queue.delivered
1
$ cat $LAB/state/.wake-queue
1797044751	1	check	inbox:1797044751-P4aaYD	check: captain inbox note 1797044751-P4aaYD - decision: ship the watcher own-queue poll
```

## 2. Same note, base commit 9ecaad0 (the reported 1h45m wait, reproduced)

```
$ FM_HOME=$LAB2 /tmp/fm-base-tree/bin/fm-inbox.sh note "decision: ship the watcher own-queue poll (baseline)"
queued 1797044785-xai9bI

$ timeout 60 FM_HOME=$LAB2 FM_POLL=1 FM_WATCH_HANDLING_SUCCESSOR=1 /tmp/fm-base-tree/bin/fm-watch.sh
EXIT=124 elapsed=60s        <- nothing delivered; 60 complete poll cycles, quiet machine
$ cat $LAB2/state/.wake-queue
1797044785	1	check	inbox:1797044785-xai9bI	check: captain inbox note ... (still pending)
```

## 3. No duplicate messages: a second watcher generation over the same undrained row stays silent

```
$ timeout 20 FM_HOME=$LAB FM_POLL=1 FM_WATCH_HANDLING_SUCCESSOR=1 bin/fm-watch.sh
EXIT=124 elapsed=20s        <- silent; the row is already covered by watermark 1
```

## 4. ...but the captain's NEXT message still gets through immediately

```
$ FM_HOME=$LAB bin/fm-inbox.sh note "second decision: also fix the latency"
$ cat $LAB/state/.wake-queue
1797044751	1	check	inbox:1797044751-P4aaYD	check: captain inbox note ... - decision: ship the watcher own-queue poll
1797044898	2	check	inbox:1797044898-0FDJHU	check: captain inbox note ... - second decision: also fix the latency
delivered-watermark=1

$ timeout 30 FM_HOME=$LAB FM_POLL=1 FM_WATCH_HANDLING_SUCCESSOR=1 bin/fm-watch.sh
check: queued wake pending delivery
EXIT=0 elapsed=1s
delivered-watermark-after=2
```

## 5. Quiet holiday machine: nothing queued, nothing said ("definitely not a scheduled message")

```
$ ls -a $LAB3/state        # empty: no queue at all
.  ..
$ timeout 40 FM_HOME=$LAB3 FM_POLL=1 FM_WATCH_HANDLING_SUCCESSOR=1 bin/fm-watch.sh
EXIT=124 elapsed=40s        <- ~40 complete poll cycles, no wake, empty triage log
```

## 6. Adversarial: a sequence counter lost to a kill mid-write must not swallow the backlog

Three notes queued, then the counter file is emptied the way a SIGKILL inside
`fm_wake_append_locked`'s truncate-then-write leaves it, then the captain sends a fourth note.

Fixed build (`bin/fm-wake-lib.sh` takes the queued head into account):

```
$ cut -f2,4 $LAB4/state/.wake-queue      # after the lost counter + the new note
1	inbox:1797044926-qiNrQ9
2	inbox:1797044926-UHx5eh
3	inbox:1797044926-oV7yDf
4	inbox:1797044926-oZ3ap3               <- climbs past the queued head
$ printf '3\n' > $LAB4/state/.wake-queue.delivered     # first three already covered by an earlier close
$ timeout 25 FM_HOME=$LAB4 ... bin/fm-watch.sh
check: queued wake pending delivery
EXIT=0 elapsed=0s   delivered-after=4
```

Base build for contrast (rows minted by base `bin/fm-inbox.sh`, then read by the fixed watcher):

```
$ cut -f2,4 $LAB5/state/.wake-queue
1	inbox:1797044942-d3W9K1
2	inbox:1797044942-0q4Wlv
3	inbox:1797044942-I9ttkP
1	inbox:1797044942-fwDDbJ               <- restarts underneath the backlog
$ printf '3\n' > $LAB5/state/.wake-queue.delivered
$ timeout 20 FM_HOME=$LAB5 ... bin/fm-watch.sh
EXIT=124 elapsed=20s        <- the post-crash note would have been silenced without the wake-lib fix
```

Every lab home above was removed in the same turn.
