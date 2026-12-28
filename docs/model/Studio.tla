------------------------------ MODULE Studio ------------------------------
EXTENDS Naturals
CONSTANT AllowSwitch, KeepBusy, RoundDown
VARIABLES source, owner, phase, receipt, busy, frame, shown
vars == <<source, owner, phase, receipt, busy, frame, shown>>
Init == /\ source = 0 /\ owner = 0 /\ receipt = 0
        /\ phase = "idle" /\ busy = FALSE /\ frame = 0 /\ shown = 0
Load == /\ (AllowSwitch \/ phase = "idle")
        /\ source' \in {1, 2} /\ receipt' = 0
        /\ UNCHANGED <<owner, phase, busy, frame, shown>>
Start == /\ phase = "idle" /\ source # 0
         /\ owner' = source /\ phase' = "running" /\ receipt' = 0
         /\ UNCHANGED <<source, busy, frame, shown>>
Cancel == /\ phase = "running" /\ phase' = "cancelling" /\ busy' = TRUE
          /\ UNCHANGED <<source, owner, receipt, frame, shown>>
Finish(ok) == /\ phase # "idle" /\ phase' = "idle" /\ owner' = 0
              /\ receipt' = IF ok THEN owner ELSE 0
              /\ busy' = (KeepBusy /\ busy /\ ~ok)
              /\ UNCHANGED <<source, frame, shown>>
Advance == LET next == (frame + 1) % 24
               ms == (1000 * next + (IF RoundDown THEN 0 ELSE 23)) \div 24
           IN /\ frame' = next /\ shown' = (ms * 24) \div 1000
              /\ UNCHANGED <<source, owner, phase, receipt, busy>>
Next == Load \/ Start \/ Cancel \/ Finish(TRUE) \/ Finish(FALSE) \/ Advance
OwnReceipt == receipt = 0 \/ receipt = source
NoStaleCancel == busy => phase = "cancelling"
AllFrames == shown = frame
JobOwnership == (phase = "idle") <=> (owner = 0)
=============================================================================
