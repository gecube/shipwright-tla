---------------------------- MODULE BuildRunExecutor ----------------------------
(***************************************************************************)
(* One Shipwright BuildRun and the executors (TaskRun or PipelineRun) the  *)
(* BuildRun controller creates for it.                                     *)
(*                                                                         *)
(* Code: shipwright-io/build c88baba5b, pkg/reconciler/buildrun.           *)
(*                                                                         *)
(*   controller.go 55-71    BuildRun events: create only while             *)
(*                          status.executor and completionTime are unset;  *)
(*                          update only on the transition to canceled.     *)
(*   controller.go 73-111   executor events: create always, update on      *)
(*                          start, new condition, False, or a change of    *)
(*                          status/reason/message.                         *)
(*   controller.go 180-216  executor events are queued under the           *)
(*                          executor's own name; BuildRun events under     *)
(*                          the BuildRun's name.                           *)
(*   buildrun.go 145-146    Get the BuildRun and an executor with the      *)
(*                          request name (informer cache).                 *)
(*   buildrun.go 196-198    if not found and status.taskRunName is set,    *)
(*                          Get the executor by that name.                 *)
(*                          status.taskRunName is only set for TaskRuns    *)
(*                          (buildrun.go 486-489).                         *)
(*   buildrun.go 200-497    executor not found: the "create" branch.       *)
(*     282-289              canceled: mark the BuildRun Failed/Canceled,   *)
(*                          completionTime set (conditions.go 378-394).    *)
(*     317, 324-328         Update labels, Status().Update(buildSpec);     *)
(*                          both carry the resourceVersion from the cache. *)
(*     475                  Create the executor; the name comes from       *)
(*                          GenerateName "<buildrun>-" (resource_builders  *)
(*                          .go 286).  An error requeues the BuildRun.     *)
(*     492-497              Status().Update(executor); an error is logged  *)
(*                          and ignored.                                   *)
(*   buildrun.go 524-704    executor found: the "exists" branch.           *)
(*     532-543              for an executor event, the BuildRun comes      *)
(*                          from the executor's label.                     *)
(*     546-551              canceled and the executor not: patch the       *)
(*                          executor spec.status=Cancelled (SSA, no RV).   *)
(*     557-560              completionTime set: done.                      *)
(*     570-699              copy the executor condition into the BuildRun  *)
(*                          (conditions.go 52-130, 180-215), set           *)
(*                          status.executor if unset, completionTime when  *)
(*                          the executor has one; Status().Update.         *)
(*                                                                         *)
(* The executor itself is abstract: Pending (no condition), Running,       *)
(* Succeeded (the image was pushed), Failed, Cancelled.  Tekton honours a  *)
(* cancel request unless the executor finished first.                      *)
(*                                                                         *)
(* Faults: a Create that lands on the server but returns an error to the   *)
(* client (apiserver restart or request timeout), a failed status write    *)
(* right after the Create, a controller restart.                           *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
    Kind,           \* "TaskRun" or "PipelineRun" (BUILDRUN_EXECUTOR)
    Names,          \* names GenerateName can hand out, e.g. 1..3
    MaxAmbiguous,   \* Creates that land on the server and return an error
    MaxStatusFail,  \* failed status writes right after the Create
    MaxCrash,       \* controller restarts
    UserCancel,     \* the user may cancel the BuildRun (once, at any time)
    Progress,       \* a running executor reports progress that passes the
                    \* update predicate (a PipelineRun with several tasks)
    SlowBuild,      \* see Quiet below
    FairFinish,     \* builds finish eventually (for the Completes property)
    FixLookup,      \* find the executor through status.executor, any kind
    FixName,        \* name derived from the BuildRun; the create branch
                    \* reads that name from the API before it acts
    FixDone         \* a cancel patch the webhook rejects because the
                    \* executor is done counts as done, as Tekton's own
                    \* pipelinerun/timeout.go 148-150 does

None == 0                   \* no executor name
Null == [null |-> TRUE]     \* not in the cache
BrKey == 99                 \* the workqueue key of the BuildRun
DetName == CHOOSE n \in Names : \A m \in Names : n <= m
Done == {"Succeeded", "Failed", "Cancelled"}

VARIABLES
    brLog,      \* versions of the BuildRun; the last one is in the API
    brSeen,     \* how many of them the controller's cache has seen
    exLog,      \* [Names -> versions of that executor]; <<>> = not created
    exSeen,     \* [Names -> how many the cache has seen]
    queue,      \* workqueue keys: BrKey or an executor name
    pc, key,    \* the single worker (MaxConcurrentReconciles default 1)
    lbr,        \* the BuildRun the reconcile read (from the cache)
    lrv,        \* resourceVersion the reconcile will write with
    lrun,       \* executor the reconcile found or created, None if none
    amb, sfail, crashes

vars == <<brLog, brSeen, exLog, exSeen, queue, pc, key, lbr, lrv, lrun,
          amb, sfail, crashes>>

Br(rv, canceled, spec, exec, trName, completed, cond) ==
    [rv |-> rv, canceled |-> canceled, spec |-> spec, exec |-> exec,
     trName |-> trName, completed |-> completed, cond |-> cond]
Ex(st, cancelReq, prog) == [st |-> st, cancelReq |-> cancelReq, prog |-> prog]

cur == brLog[Len(brLog)]
brCache == IF brSeen = 0 THEN Null ELSE brLog[brSeen]
Exists(n) == Len(exLog[n]) > 0
ex(n) == exLog[n][Len(exLog[n])]
exCache(n) == IF exSeen[n] = 0 THEN Null ELSE exLog[n][exSeen[n]]
Created == {n \in Names : Exists(n)}

\* the next version of the BuildRun, resourceVersion = its index.  A write
\* that changes nothing keeps the resourceVersion and sends no event.
Write(b) == IF b = cur THEN UNCHANGED brLog
            ELSE brLog' = Append(brLog, [b EXCEPT !.rv = Len(brLog) + 1])
NewRv(b) == IF b = cur THEN cur.rv ELSE Len(brLog) + 1
ExWrite(n, e) == IF Exists(n) /\ e = ex(n) THEN UNCHANGED exLog
                 ELSE exLog' = [exLog EXCEPT ![n] = Append(@, e)]

BrPred(old, new) ==
    IF old = Null THEN new.exec = None /\ ~new.completed
    ELSE ~old.canceled /\ new.canceled

ExPred(old, new) ==
    IF old = Null THEN TRUE
    ELSE \/ old.st = "Pending" /\ new.st # "Pending"
         \/ new.st \in {"Failed", "Cancelled"}
         \/ old.st # new.st
         \/ old.prog # new.prog

\* conditions.go 52-130 (TaskRun) and 180-215 (PipelineRun)
Cond(st, canceled) ==
    CASE st = "Running"   -> "Unknown"
      [] st = "Succeeded" -> "Succeeded"
      [] st = "Failed"    -> "Failed"
      [] st = "Cancelled" -> IF canceled THEN "Canceled" ELSE "Failed"

Init ==
    /\ brLog = << Br(1, FALSE, FALSE, None, None, FALSE, "None") >>
    /\ brSeen = 0
    /\ exLog = [n \in Names |-> << >>]
    /\ exSeen = [n \in Names |-> 0]
    /\ queue = {}
    /\ pc = "idle" /\ key = None /\ lbr = Null /\ lrv = 0 /\ lrun = None
    /\ amb = 0 /\ sfail = 0 /\ crashes = 0

Idle == pc' = "idle" /\ key' = None /\ lbr' = Null /\ lrv' = 0 /\ lrun' = None
Requeue(k) == queue' = queue \cup {k}

----------------------------------------------------------------------------
(* Informers *)

SyncBr ==
    /\ brSeen < Len(brLog)
    /\ brSeen' = brSeen + 1
    /\ IF BrPred(brCache, brLog[brSeen + 1]) THEN Requeue(BrKey)
                                              ELSE UNCHANGED queue
    /\ UNCHANGED <<brLog, exLog, exSeen, pc, key, lbr, lrv, lrun, amb, sfail, crashes>>

SyncEx(n) ==
    /\ exSeen[n] < Len(exLog[n])
    /\ exSeen' = [exSeen EXCEPT ![n] = @ + 1]
    /\ IF ExPred(exCache(n), exLog[n][exSeen[n] + 1]) THEN Requeue(n)
                                                       ELSE UNCHANGED queue
    /\ UNCHANGED <<brLog, brSeen, exLog, pc, key, lbr, lrv, lrun, amb, sfail, crashes>>

----------------------------------------------------------------------------
(* User and Tekton *)

Cancel ==
    /\ UserCancel /\ ~cur.canceled
    /\ Write([cur EXCEPT !.canceled = TRUE])
    /\ UNCHANGED <<brSeen, exLog, exSeen, queue, pc, key, lbr, lrv, lrun, amb, sfail, crashes>>

\* SlowBuild: a build takes seconds, handling an event takes milliseconds.
\* Tekton moves an executor forward only when the controller has handled
\* every event about it.  Without this, TLC finds traces in which a build
\* finishes inside the few milliseconds an event waits in the queue.
\* A cancel request also reaches Tekton in milliseconds, so a build that
\* has one does not get to start or finish first.
Quiet(n) == ~SlowBuild \/ (exSeen[n] = Len(exLog[n]) /\ n \notin queue /\ key # n
                            /\ ~ex(n).cancelReq)

TStart(n) ==
    /\ Exists(n) /\ ex(n).st = "Pending" /\ Quiet(n)
    /\ ExWrite(n, [ex(n) EXCEPT !.st = "Running"])
    /\ UNCHANGED <<brLog, brSeen, exSeen, queue, pc, key, lbr, lrv, lrun, amb, sfail, crashes>>

TProgress(n) ==
    /\ Progress /\ Exists(n) /\ ex(n).st = "Running" /\ ex(n).prog = 0
    /\ ExWrite(n, [ex(n) EXCEPT !.prog = 1])
    /\ UNCHANGED <<brLog, brSeen, exSeen, queue, pc, key, lbr, lrv, lrun, amb, sfail, crashes>>

TFinish(n) ==
    /\ Exists(n) /\ ex(n).st = "Running" /\ Quiet(n)
    /\ \E st \in {"Succeeded", "Failed"} : ExWrite(n, [ex(n) EXCEPT !.st = st])
    /\ UNCHANGED <<brLog, brSeen, exSeen, queue, pc, key, lbr, lrv, lrun, amb, sfail, crashes>>

TCancel(n) ==
    /\ Exists(n) /\ ex(n).cancelReq /\ ex(n).st \in {"Pending", "Running"}
    /\ ExWrite(n, [ex(n) EXCEPT !.st = "Cancelled"])
    /\ UNCHANGED <<brLog, brSeen, exSeen, queue, pc, key, lbr, lrv, lrun, amb, sfail, crashes>>

----------------------------------------------------------------------------
(* The BuildRun reconciler, one API call or cache read per step *)

Dequeue ==
    /\ pc = "idle" /\ queue # {}
    /\ \E k \in queue :
         /\ queue' = queue \ {k}
         /\ key' = k
         /\ pc' = "get"
    /\ UNCHANGED <<brLog, brSeen, exLog, exSeen, lbr, lrv, lrun, amb, sfail, crashes>>

\* buildrun.go 145-146, 196-198, 532-543.  The BuildRun always exists here.
Lookup(b) ==
    IF FixName THEN DetName
    ELSE IF FixLookup /\ b.exec # None THEN b.exec
    ELSE IF Kind = "TaskRun" /\ b.trName # None THEN b.trName
    ELSE None

Get ==
    /\ pc = "get"
    /\ lbr' = brCache
    /\ IF key = BrKey
         THEN LET n == Lookup(brCache) IN
              IF n # None /\ exCache(n) # Null
                THEN lrun' = n /\ pc' = "exists"
                ELSE lrun' = None /\ pc' = IF FixName THEN "live" ELSE "create"
         ELSE lrun' = key /\ pc' = "exists"
    /\ UNCHANGED <<brLog, brSeen, exLog, exSeen, queue, key, lrv, amb, sfail, crashes>>

\* FixName: the create branch reads the derived name from the API first.
Live ==
    /\ pc = "live"
    /\ IF Exists(DetName)
         THEN IF exCache(DetName) # Null
                THEN lrun' = DetName /\ pc' = "exists" /\ UNCHANGED queue
                ELSE Requeue(BrKey) /\ pc' = "idle" /\ lrun' = None
         ELSE pc' = "create" /\ UNCHANGED <<queue, lrun>>
    /\ UNCHANGED <<brLog, brSeen, exLog, exSeen, key, lbr, lrv, amb, sfail, crashes>>

\* buildrun.go 282-289 and 317-328.  Every write carries lbr.rv.
CreateBranch ==
    /\ pc = "create"
    /\ IF lbr.rv # cur.rv
         THEN Requeue(key) /\ Idle /\ UNCHANGED brLog        \* conflict
       ELSE IF lbr.canceled
         THEN /\ Write([cur EXCEPT !.completed = TRUE, !.cond = "Canceled"])
              /\ Idle /\ UNCHANGED queue
       ELSE /\ Write([cur EXCEPT !.spec = TRUE])               \* buildSpec
            /\ lrv' = NewRv([cur EXCEPT !.spec = TRUE])
            /\ pc' = "createEx"
            /\ UNCHANGED <<queue, key, lbr, lrun>>
    /\ UNCHANGED <<brSeen, exLog, exSeen, amb, sfail, crashes>>

\* buildrun.go 475.  GenerateName gives a fresh name every time.
CreateEx ==
    /\ pc = "createEx"
    /\ LET n == IF FixName THEN DetName
                ELSE CHOOSE m \in Names : ~Exists(m) /\ \A o \in Names : ~Exists(o) => m <= o
       IN IF FixName /\ Exists(n)
            THEN Requeue(BrKey) /\ Idle /\ UNCHANGED <<exLog, amb>>   \* AlreadyExists
          ELSE
            /\ ExWrite(n, Ex("Pending", FALSE, 0))
            /\ \/ /\ lrun' = n /\ pc' = "record"
                  /\ UNCHANGED <<queue, key, lbr, lrv, amb>>
               \/ /\ amb < MaxAmbiguous /\ amb' = amb + 1
                  /\ Requeue(BrKey) /\ Idle
    /\ \E m \in Names : ~Exists(m) \/ FixName   \* stay inside the bound
    /\ UNCHANGED <<brLog, brSeen, exSeen, sfail, crashes>>

\* buildrun.go 478-497.  A failed write is ignored.
Record ==
    /\ pc = "record"
    /\ \/ /\ lrv = cur.rv
          /\ Write([cur EXCEPT !.exec = lrun,
                               !.trName = IF Kind = "TaskRun" THEN lrun ELSE None])
          /\ UNCHANGED sfail
       \/ /\ lrv = cur.rv /\ sfail < MaxStatusFail /\ sfail' = sfail + 1
          /\ UNCHANGED brLog
       \/ /\ lrv # cur.rv
          /\ UNCHANGED <<brLog, sfail>>
    /\ Idle
    /\ UNCHANGED <<brSeen, exLog, exSeen, queue, amb, crashes>>

\* buildrun.go 546-551: the cancel patch is server-side apply, no RV.  The
\* Tekton webhook rejects a spec change on a TaskRun or PipelineRun that is
\* done (taskrun_validation.go 158-175, pipelinerun_validation.go 204-221);
\* the reconcile then returns the error before it syncs the status.
Rejected(n) == ex(n).st \in Done /\ ~ex(n).cancelReq
ExistsCancel ==
    /\ pc = "exists"
    /\ IF lbr.canceled /\ ~exCache(lrun).cancelReq /\ Rejected(lrun) /\ ~FixDone
         THEN Requeue(key) /\ Idle /\ UNCHANGED exLog
       ELSE
         /\ IF lbr.canceled /\ ~exCache(lrun).cancelReq /\ ~Rejected(lrun)
              THEN ExWrite(lrun, [ex(lrun) EXCEPT !.cancelReq = TRUE])
              ELSE UNCHANGED exLog
         /\ IF lbr.completed THEN Idle /\ UNCHANGED queue
            ELSE pc' = "sync" /\ UNCHANGED <<queue, key, lbr, lrv, lrun>>
    /\ UNCHANGED <<brLog, brSeen, exSeen, amb, sfail, crashes>>

\* buildrun.go 562-699
ExistsSync ==
    /\ pc = "sync"
    /\ LET e == exCache(lrun) IN
       IF e.st = "Pending" THEN Idle /\ UNCHANGED <<brLog, queue>>
       ELSE IF lbr.rv # cur.rv THEN Requeue(key) /\ Idle /\ UNCHANGED brLog
       ELSE /\ Write([cur EXCEPT
                       !.cond = Cond(e.st, lbr.canceled),
                       !.exec = IF lbr.exec = None THEN lrun ELSE lbr.exec,
                       !.trName = IF lbr.exec = None /\ Kind = "TaskRun"
                                    THEN lrun ELSE lbr.trName,
                       !.completed = e.st \in Done])
            /\ Idle /\ UNCHANGED queue
    /\ UNCHANGED <<brSeen, exLog, exSeen, amb, sfail, crashes>>

\* A restart: in-flight work is lost, the caches are listed again and every
\* object goes through the create predicates.
Crash ==
    /\ crashes < MaxCrash /\ crashes' = crashes + 1
    /\ brSeen' = Len(brLog)
    /\ exSeen' = [n \in Names |-> Len(exLog[n])]
    /\ queue' = (IF BrPred(Null, cur) THEN {BrKey} ELSE {}) \cup Created
    /\ Idle
    /\ UNCHANGED <<brLog, exLog, amb, sfail>>

Worker == Dequeue \/ Get \/ Live \/ CreateBranch \/ CreateEx \/ Record
          \/ ExistsCancel \/ ExistsSync

Next ==
    \/ Worker \/ SyncBr \/ Cancel \/ Crash
    \/ \E n \in Names : SyncEx(n) \/ TStart(n) \/ TProgress(n) \/ TFinish(n) \/ TCancel(n)

Fairness ==
    /\ WF_vars(Worker) /\ WF_vars(SyncBr)
    /\ \A n \in Names : WF_vars(SyncEx(n)) /\ WF_vars(TStart(n))
                        /\ WF_vars(TCancel(n)) /\ WF_vars(TProgress(n))
    /\ FairFinish => \A n \in Names : WF_vars(TFinish(n))

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------
(* Properties *)

TypeOK == pc \in {"idle", "get", "live", "create", "createEx", "record", "exists", "sync"}

\* One BuildRun, one build: a second executor builds and pushes again.
OneExecutor == Cardinality(Created) <= 1

\* A BuildRun reported Canceled pushed no image.
CanceledMeansNoImage ==
    cur.cond = "Canceled" => \A n \in Created : ex(n).st # "Succeeded"

\* A completed BuildRun keeps its outcome.
Sticky == [][cur.completed => cur'.cond = cur.cond]_vars

\* A cancel reaches every executor that is still running.
CancelReaches ==
    \A n \in Names :
        (cur.canceled /\ Exists(n) /\ ex(n).st \in {"Pending", "Running"})
          ~> (Exists(n) /\ (ex(n).cancelReq \/ ex(n).st \in Done))

\* Every BuildRun completes (with FairFinish).
Completes == <>[](cur.completed)

\* Reachability checks: the model can get to the situations the bugs need.
NotTwoRunning == Cardinality({n \in Created : ex(n).st = "Running"}) < 2
NotCanceledRunning ==
    ~(cur.cond = "Canceled" /\ \E n \in Created : ex(n).st = "Running")
NotSucceeded == cur.cond # "Succeeded"
NotCanceled == cur.cond # "Canceled"
=============================================================================
