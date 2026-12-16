#!/bin/zsh
# Writes cfg/*.cfg.  cfg NAME KIND AMB SFAIL CRASH CANCEL PROGRESS FINISH FIXLOOKUP FIXNAME FIXDONE CHECKS...
set -eu
cd ${0:A:h}
mkdir -p cfg
cfg() {
  local name=$1 kind=$2 amb=$3 sfail=$4 crash=$5 cancel=$6 prog=$7 finish=$8 fl=$9 fn=$10 fd=$11
  shift 11
  {
    print "SPECIFICATION Spec"
    print "CONSTANTS"
    print "  Kind = \"$kind\"  Names = {1, 2, 3}"
    print "  MaxAmbiguous = $amb  MaxStatusFail = $sfail  MaxCrash = $crash"
    print "  UserCancel = $cancel  Progress = $prog  SlowBuild = TRUE  FairFinish = $finish"
    print "  FixLookup = $fl  FixName = $fn  FixDone = $fd"
    print "INVARIANT TypeOK"
    local c
    for c in $@; do
      case $c in
        CancelReaches|Completes|Sticky) print "PROPERTY $c" ;;
        *) print "INVARIANT $c" ;;
      esac
    done
  } > cfg/$name.cfg
}
SAFE=(OneExecutor CanceledMeansNoImage Sticky)
#    name                 kind          amb sf cr cancel prog  finish fixL  fixN  fixD
cfg TRCancel              TaskRun       0   0  0  TRUE   FALSE FALSE  FALSE FALSE FALSE $SAFE CancelReaches
cfg TRComplete            TaskRun       0   0  0  FALSE  FALSE TRUE   FALSE FALSE FALSE $SAFE Completes
cfg TRCancelComplete      TaskRun       0   0  0  TRUE   FALSE TRUE   FALSE FALSE FALSE Completes
cfg TRCancelCompleteFix   TaskRun       0   0  0  TRUE   FALSE TRUE   FALSE FALSE TRUE  $SAFE Completes
cfg PRComplete            PipelineRun   0   0  0  FALSE  FALSE TRUE   FALSE FALSE FALSE $SAFE Completes
cfg PRCancel              PipelineRun   0   0  0  TRUE   FALSE FALSE  FALSE FALSE FALSE CanceledMeansNoImage
cfg PRCancelReaches       PipelineRun   0   0  0  TRUE   FALSE FALSE  FALSE FALSE FALSE CancelReaches
cfg PRCancelProgress      PipelineRun   0   0  0  TRUE   TRUE  FALSE  FALSE FALSE FALSE CanceledMeansNoImage
cfg PRSticky              PipelineRun   0   0  0  TRUE   FALSE TRUE   FALSE FALSE FALSE Sticky
cfg PRCancelFixLookup     PipelineRun   0   0  0  TRUE   FALSE FALSE  TRUE  FALSE TRUE  $SAFE CancelReaches
cfg PRCompleteFixLookup   PipelineRun   0   0  0  TRUE   FALSE TRUE   TRUE  FALSE TRUE  Completes
cfg TRAmbiguous           TaskRun       1   0  0  FALSE  FALSE FALSE  FALSE FALSE FALSE OneExecutor
cfg PRAmbiguous           PipelineRun   1   0  0  FALSE  FALSE FALSE  FALSE FALSE FALSE OneExecutor
cfg TRCrash               TaskRun       0   0  1  FALSE  FALSE FALSE  FALSE FALSE FALSE OneExecutor
cfg TRStatusFail          TaskRun       0   1  0  TRUE   FALSE FALSE  FALSE FALSE FALSE $SAFE CancelReaches
cfg TRFixName             TaskRun       1   1  1  TRUE   FALSE FALSE  FALSE TRUE  TRUE  $SAFE CancelReaches
cfg PRFixName             PipelineRun   1   1  1  TRUE   FALSE FALSE  FALSE TRUE  TRUE  $SAFE CancelReaches
cfg PRFixNameComplete     PipelineRun   1   1  1  TRUE   FALSE TRUE   FALSE TRUE  TRUE  Completes
# reachability: the passing configs are not vacuous
cfg ReachTRSucceeded      TaskRun       0   0  0  FALSE  FALSE FALSE  FALSE FALSE FALSE NotSucceeded
cfg ReachFixNameCanceled  TaskRun       1   1  1  TRUE   FALSE FALSE  FALSE TRUE  TRUE  NotCanceled
