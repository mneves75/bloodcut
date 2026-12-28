# Studio state and counterexamples

[Studio.tla](Studio.tla) models two source IDs, one export job and 24 positions in the cut preview. Run `everystate docs/model/Studio.tla` with [Everystate](https://github.com/mattzcarey/everystate) 0.4.14 and the adjacent configuration. The fixed configuration generated 793 states and visited 216 distinct states with an empty queue. This is a bounded safety check of a hand-written model. Blood and Objective-C have no TypeScript input for [TLA-ts](https://tla-ts.com/llms.txt).

| Transition | Native behavior | Required outcome |
|---|---|---|
| Load | Opening a file through the dialog or clipboard requires an idle job. A successful change clears the receipt. | A receipt always belongs to the displayed source. |
| Start | The controller stores the source session, mode and resolved request when creation succeeds. | A running job has one owner. |
| Cancel | Running becomes Cancelling. Another Escape does nothing. | Cancellation keeps ownership until the worker returns. |
| Finish | Poll, wait, destroy, clear transient status and return to Idle. Success carries the job receipt. | A completed job has no owner. Cancellation can race with a completed publication. |
| Advance | For benchmark frame i, use ceil(1000 × i / 24) ms. Playback maps time to floor(ms × 24 / 1000). | All 24 positions survive the round trip. |

## Reproduce the failures

Run from the project root. Each control changes one behavior and must fail with exit 12 and the named invariant. A parsing error or a missing executable does not count.

```bash
set -eu
mkdir -p .scratch
checks=$(mktemp -d "$PWD/.scratch/model.XXXXXX")
for pair in AllowSwitch:OwnReceipt KeepBusy:NoStaleCancel RoundDown:AllFrames; do
  flag=${pair%:*}
  name=${pair#*:}
  sed -e "s/$flag = FALSE/$flag = TRUE/" -e "s/^INVARIANTS.*/INVARIANT $name/" \
    docs/model/Studio.cfg > "$checks/$name.cfg"
  rc=0
  everystate -config "$checks/$name.cfg" docs/model/Studio.tla > "$checks/$name.log" 2>&1 || rc=$?
  test "$rc" -eq 12
  grep -F "Invariant $name is violated." "$checks/$name.log"
done
```

- **OwnReceipt** — load A → start → load B → finish successfully. A's receipt appears on B.
- **NoStaleCancel** — load A → start → cancel → finish unsuccessfully. The worker is idle while the status still says cancelling.
- **AllFrames** — advance from 0 to 1. Truncating twice maps 1 to 41 ms and back to frame 0. Rounding up yields 42 ms and frame 1.

## Other stateful behavior

| Lifecycle | Boundary and evidence |
|---|---|
| Timeline | Ordered half-open segments → split or mark → undo or redo → resolve. Invalid CLI ranges are refused as a whole. Adjacent retained spans have no removed gap. The media benchmark checks snap offsets and equivalent splits. |
| Preview | Invalidate → request one page → partial availability → ready or failed. Mode, source, page or plan changes release the old page. Callbacks only write to their owning page. Visible frame uploads and screenshots are checked by the benchmark. |
| Output | Validate identities → stage beside the destination → finish and validate → publish or discard. The AVFoundation integration suite exercises collision, cancellation and identity changes. |
| Playback | Paused → playing → tick or seek → paused. Hover and Preview All independently activate the splice clock. The headless studio test drives the reducer and checks key handling. |

The model omits native memory ownership, AVFoundation scheduling, file identity, codecs, pixels, elapsed-time bounds and liveness. Those require independent tests. An exhaustive state search in this abstraction cannot establish those properties.
