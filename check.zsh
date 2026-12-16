#!/bin/zsh
# Every bug config must still find its bug, every fix config must pass, every
# Reach* config must reach its situation.
set -u
cd ${0:A:h}
./configs.zsh
mkdir -p logs
fail=0
check() {
  local out
  out=$(./run.zsh $1 2>&1)
  print -r -- "$out" > logs/$1.log
  if print -r -- "$out" | grep -q "$2" && ! print -r -- "$out" | grep -q 'changed while it is specified as UNCHANGED'; then
    printf 'ok    %-22s %s\n' $1 "$(print -r -- $out | grep -Eo '[0-9,]+ distinct states found' | tail -1)"
  else
    printf 'FAIL  %-22s expected: %s\n' $1 "$2"
    print -r -- "$out" | grep -E 'Error|violated|exception' | head -5
    fail=1
  fi
}
OK()    { check $1 'No error has been found'; }
BUG()   { check $1 "Invariant $2 is violated"; }
LIVE()  { check $1 'Temporal properties were violated'; }
ACT()   { check $1 "Action property $2 is violated"; }
REACH() { check $1 "Invariant $2 is violated"; }

OK    TRCancel
OK    TRComplete
LIVE  TRCancelComplete
OK    TRCancelCompleteFix
OK    PRComplete
BUG   PRCancel CanceledMeansNoImage
LIVE  PRCancelReaches
BUG   PRCancelProgress CanceledMeansNoImage
ACT   PRSticky Sticky
OK    PRCancelFixLookup
OK    PRCompleteFixLookup
BUG   TRAmbiguous OneExecutor
BUG   PRAmbiguous OneExecutor
BUG   TRCrash OneExecutor
OK    TRStatusFail
OK    TRFixName
OK    PRFixName
OK    PRFixNameComplete
REACH ReachTRSucceeded NotSucceeded
REACH ReachFixNameCanceled NotCanceled
exit $fail
