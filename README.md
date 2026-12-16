# shipwright-tla

An experiment in finding defects in the Shipwright Build controller with TLA+,
the same way as [gecube/flux-tla](https://github.com/gecube/flux-tla),
[gecube/ack-tla](https://github.com/gecube/ack-tla) and [gecube/kargo-tla](https://github.com/gecube/kargo-tla): model the
code, let TLC look for the interleavings that break it, then check each
finding against the real code (Go tests that drive the real `Reconcile`) and
on a kind cluster running released Shipwright and Tekton.

Pinned revision: shipwright-io/build `c88baba5b` (main, 2026-12-09). The files
the model follows (`pkg/reconciler/buildrun/buildrun.go`, `controller.go`) are
the same in the v0.22.2 release, which runs on the kind stand with Tekton
Pipelines v1.19.0. The header of `BuildRunExecutor.tla` maps each step to a
line of the code. The Tekton side is in [../tekton-tla](../tekton-tla).

Reported in [shipwright-io/build#2467](https://github.com/shipwright-io/build/issues/2467) (overview) and, one per finding below, [#2464](https://github.com/shipwright-io/build/issues/2464), [#2465](https://github.com/shipwright-io/build/issues/2465), [#2466](https://github.com/shipwright-io/build/issues/2466).

| # | Finding | Model (cfg) | Go test | kind |
|---|---|---|---|---|
| 1 | `BUILDRUN_EXECUTOR=PipelineRun`: cancel marks the BuildRun canceled at once and never reaches the PipelineRun, which builds and pushes to the end; canceling a completed BuildRun rewrites `Succeeded` to `BuildRunCanceled` | `PRCancel`, `PRCancelReaches`, `PRSticky` | `TestTLACancelPipelineRun` | `cancel-pipelinerun`, `cancel-completed` |
| 2 | A cancel that arrives after the TaskRun finished leaves the BuildRun `Running` forever: the Tekton webhook refuses the cancel patch and the reconcile returns before it syncs the status | `TRCancelComplete` | | `cancel-finished`, `cancel-completed` |
| 3 | One BuildRun, two TaskRuns (or PipelineRuns): a Create that succeeds on the server but returns an error, or a lost status write and a restart, run the create branch again, and `GenerateName` gives a new executor | `TRAmbiguous`, `PRAmbiguous`, `TRCrash` | `TestTLAAmbiguousCreate`, `TestTLARestartAfterLostStatus` | not reproduced |

The models are hand-written and bounded. A passing configuration means TLC
found no counterexample within its bounds; it is not a proof about the Go code.

## The model

`BuildRunExecutor.tla`: one BuildRun and the executors the controller creates
for it, with

- two informer caches that lag behind the API server independently (the
  BuildRun cache and the executor cache), each delivering every version in
  order, filtered by the predicates of `controller.go`;
- one worker (`MaxConcurrentReconciles` defaults to 1), one API call or cache
  read per step;
- executor events queued under the executor's own name and BuildRun events
  under the BuildRun's name, as `controller.go` does;
- writes that carry the resourceVersion of the cached object (conflicts), and
  writes that change nothing and so send no event;
- an abstract executor: Pending, Running, Succeeded (the image is pushed),
  Failed, Cancelled; the Tekton webhook refuses a spec change once it is done;
- faults: a Create that lands but returns an error (`MaxAmbiguous`), a failed
  status write right after the Create (`MaxStatusFail`), a restart
  (`MaxCrash`); a user cancel at any moment.

`SlowBuild` is an assumption, and it matters: a build takes seconds, handling
an event milliseconds. Tekton moves an executor forward only when the
controller has handled every event about it, and a cancel request reaches
Tekton before the build can finish. Without it TLC reports traces in which a
build finishes inside the few milliseconds an event waits in the queue; those
are not reported here.

Properties: `OneExecutor`, `CanceledMeansNoImage` (a BuildRun reported
Canceled pushed no image), `Sticky` (a completed BuildRun keeps its outcome),
`CancelReaches` (a cancel reaches every running executor), `Completes`.

Fixes in the model:

- `FixLookup`: find the executor through `status.executor` (kind and name) for
  both executor kinds, not only through `status.taskRunName`;
- `FixDone`: a cancel patch that the webhook refuses because the executor is
  done counts as done (Tekton's own `pipelinerun/timeout.go` 148-150 ignores
  this error the same way);
- `FixName`: an executor name derived from the BuildRun, read from the API
  server in the create branch before anything else; AlreadyExists adopts it.
  This is what Tekton does for pods (`pkg/pod/pod.go` 520-532: "in case of
  stale informer cache, we never create duplicate Pods").

For a violated config TLC stops at the first counterexample, and with several
workers the state count differs a little from run to run.

| Config | Result | Distinct states |
|---|---|---:|
| TRCancel | TaskRun executor, cancel: all properties hold | 918 |
| TRComplete | completes | 85 |
| TRCancelComplete | `Completes` violated: cancel after the TaskRun finished | 918 |
| TRCancelCompleteFix | holds with `FixDone` | 976 |
| PRComplete | PipelineRun executor without cancel: holds | 85 |
| PRCancel | `CanceledMeansNoImage` violated | 808 |
| PRCancelReaches | `CancelReaches` violated | 815 |
| PRCancelProgress | violated also when the PipelineRun reports progress | 2060 |
| PRSticky | `Sticky` violated: cancel after completion | 813 |
| PRCancelFixLookup, PRCompleteFixLookup | hold with `FixLookup` + `FixDone` | 976 |
| TRAmbiguous, PRAmbiguous | `OneExecutor` violated | 161, 152 |
| TRCrash | `OneExecutor` violated | 268 |
| TRStatusFail | a lost status write alone is harmless | 1369 |
| TRFixName, PRFixName, PRFixNameComplete | all faults, all properties hold with the three fixes | 7504 |
| ReachTRSucceeded, ReachFixNameCanceled | the passing configs reach success and cancel | 84, 157 |

## Findings

### 1. PipelineRun executor: the cancel does not reach the PipelineRun

A BuildRun event is queued under the BuildRun's name. The reconcile looks
the executor up by that name (`buildrun.go` 146, never found: the executor has
a generated name) and then by `status.taskRunName` (196). That field is only
set for TaskRuns (486-489, 586-594). With `BUILDRUN_EXECUTOR=PipelineRun` the
cancel event therefore always takes the "executor not found" branch, which
for a canceled BuildRun writes `Succeeded=False, reason BuildRunCanceled` and
a `completionTime` (282-289) and returns. The PipelineRun gets no
`spec.status`. The next PipelineRun event that passes the predicate patches
it, but a running PipelineRun sends one only when its condition message
changes, which is when one of its tasks finishes.

**How you get there in operation:** any cancel with the PipelineRun
executor. If it lands while the strategy's task runs (the last task), the
build runs to the end. If it lands during source acquisition, the cancel is
applied when that task finishes.

**Impact:** the BuildRun says canceled, with a completion time, the moment the
user cancels; the build keeps the node and pushes the image. A cancel of a
BuildRun that already succeeded takes the same branch and rewrites its
`Succeeded=True` to `False/BuildRunCanceled`.

**Evidence:** TLC `PRCancel`, `PRCancelReaches`, `PRSticky`;
`TestTLACancelPipelineRun` (real `Reconcile`, fake client: BuildRun
`False/BuildRunCanceled` with a completion time, PipelineRun `spec.status`
empty); kind `cancel-pipelinerun`, 4 of 4 runs (logs in `kind/logs/`):

```
17:16:05 running: BuildRun Unknown Running, PipelineRun/br-4tqj4 Unknown Running
17:16:06 BuildRun False BuildRunCanceled | PipelineRun br-4tqj4 Unknown Running spec.status= | TaskRuns Running Succeeded
17:16:48 BuildRun False BuildRunCanceled | PipelineRun br-4tqj4 True Succeeded spec.status= | TaskRuns Succeeded Succeeded
```

In 3 runs the cancel landed during the strategy's task and the PipelineRun
ran to `Succeeded`; in one it landed during source acquisition and the
PipelineRun was patched 16 s later, when the source task finished. `cancel-completed`: a Succeeded
BuildRun became `False BuildRunCanceled` 10 s after the cancel.

**Fix:** look the executor up through `status.executor` for both kinds
(`FixLookup`), and take the "not found" branch only when no executor is
recorded.

### 2. Cancel after the TaskRun finished: the BuildRun never completes

The exists branch patches `spec.status=TaskRunCancelled` whenever the BuildRun
is canceled and the TaskRun is not (546-551). The Tekton webhook refuses any
spec change of a TaskRun that is done (`taskrun_validation.go` 158-175; the
same for PipelineRuns). The reconcile returns that error before it checks
`completionTime` (557) and before it copies the TaskRun's result into the
BuildRun, and it does so on every retry.

**How you get there in operation:** the user cancels between the moment the
TaskRun finishes and the moment the controller has written the result to the
BuildRun. Normally that is milliseconds. While the Shipwright controller is
not running (rollout, upgrade, node drain, crash loop) it is the whole
downtime.

**Impact:** the BuildRun stays `Unknown/Running` without a completion time,
forever, although the build succeeded and the image was pushed. TTL and limit
retention only act on completed BuildRuns, so it is never cleaned up. The
controller logs `failed to cancel executor` on every retry. Canceling a
BuildRun that already completed gives the same endless retries (it keeps its
status).

**Evidence:** TLC `TRCancelComplete`; kind `cancel-finished`, 3 of 3 runs
(controller scaled to 0 while the TaskRun finished; 14-15 errors a minute):

```
17:17:59 TaskRun br-x7g22 True Succeeded, BuildRun Unknown Running
17:17:59 BuildRun canceled by the user
17:18:11 controller back
17:19:41 BuildRun Unknown Running completionTime=
controller errors 'failed to cancel executor' in the last 90 s: 15
... "error":"failed to cancel executor: admission webhook \"validation.webhook.pipeline.tekton.dev\" denied the request: validation failed: invalid value: ...
```

`cancel-completed`: 7 such errors in the minute after canceling a completed
BuildRun.

**Fix:** do not patch an executor that is done, or treat the immutable error as
done (`FixDone`), and go on to sync the status.

### 3. Two executors for one BuildRun

The executor is created with `GenerateName` (`resource_builders.go` 286). The
create branch finds an existing executor only through the BuildRun name or the
BuildRun status (146, 196). Two ways back into the create branch after an
executor exists:

- the Create succeeds on the server but returns an error to the client (475).
  The BuildRun is requeued and, 5 ms later, creates a second executor. The
  first executor's create event does not help unless Tekton has already set a
  condition on it;
- the status write that records the executor fails; the error is ignored on
  purpose (492-497; the comment names the restart risk). A restart before
  the first executor's condition event reaches the controller lists the
  BuildRun without an executor and creates another.

**How you get there in operation:** the ambiguous Create is what an apiserver
restart or rolling update does to a request in flight (connection reset,
`the server was unable to return a response in the time allotted`). The
restart path needs a failed status write and a restart within a narrow window,
as the code comment already says.

**Impact:** two builds of the same BuildRun run in parallel and push the same
tag. Both send events that update the one BuildRun. Which image ends up under
the tag is not defined.

**Evidence:** TLC `TRAmbiguous`, `PRAmbiguous`, `TRCrash`;
`TestTLAAmbiguousCreate` and `TestTLARestartAfterLostStatus` (real
`Reconcile`, fake client with an interceptor) end with two TaskRuns. Not
reproduced on kind: there is no way to make the API server drop a response
after the write without patching it.

**Fix:** a name derived from the BuildRun, read from the API server (not the
cache) in the create branch; AlreadyExists means it exists (`FixName`).

### Side observation, not from the model

With `BUILDRUN_EXECUTOR=PipelineRun` a Build without `spec.source` does not
start: the source acquisition pipeline task is generated without steps and
the Tekton webhook refuses the PipelineRun (`missing field(s):
spec.pipelineSpec.tasks[0].taskSpec.steps`); the reconcile retries forever.
Seen once on kind; not looked into further.

## Run

```sh
./check.zsh                 # all configs, ~30 s; every bug config must still find its bug
./run.zsh PRCancel          # one config, with the trace
./trace.py logs/PRCancel.log
repro/run.zsh ~/src/shipwright-build    # Go tests in an exported copy of c88baba5b (go test -mod=mod)
../tekton-tla/kind/up.zsh up            # kind: Tekton v1.19.0, Shipwright v0.22.2
kind/scenarios.zsh cancel-pipelinerun
kind/scenarios.zsh cancel-finished
kind/scenarios.zsh cancel-completed
```

TLC is `tla2tools.jar` from `~/.cache/tla-tools`, run in the
`eclipse-temurin:21-jre` image.
