#!/bin/zsh
# Shipwright scenarios on the kind stand of ../../tekton-tla/kind (up.zsh up).
#   ./scenarios.zsh cancel-pipelinerun   BUILDRUN_EXECUTOR=PipelineRun, cancel while it builds
#   ./scenarios.zsh cancel-finished      TaskRun finishes while the controller is down, then cancel
#   ./scenarios.zsh cancel-completed     cancel a BuildRun that already completed
set -eu
cd ${0:A:h}
STAND=${STAND:-${0:A:h}/../../tekton-tla/kind}
export KUBECONFIG=$STAND/kubeconfig
IMG=${IMG:-busybox:1.37}
ns=tla-shp

setup() {  # a strategy that only sleeps; nothing is pushed.  The PipelineRun
           # executor needs a source (without one its first task has no steps).
  kubectl delete ns $ns --ignore-not-found --wait=true >/dev/null
  kubectl create ns $ns >/dev/null
  kubectl -n $ns apply -f - >/dev/null <<YAML
apiVersion: shipwright.io/v1beta1
kind: BuildStrategy
metadata: {name: sleep}
spec:
  parameters: [{name: secs, description: build time, default: "30"}]
  steps:
  - name: build
    image: $IMG
    command: [sh, -c]
    args: ["echo building \$(params.shp-output-image); sleep \$(params.secs); echo built"]
---
apiVersion: shipwright.io/v1beta1
kind: Build
metadata: {name: b}
spec:
  source: {type: Git, git: {url: "https://github.com/shipwright-io/sample-go"}}
  strategy: {name: sleep, kind: BuildStrategy}
  output: {image: registry.invalid/tla/b:latest}
YAML
  for i in {1..30}; do [[ $(kubectl -n $ns get build b -o jsonpath='{.status.registered}') == True ]] && break; sleep 1; done
}
executor() {
  [[ $(kubectl -n shipwright-build get deploy shipwright-build-controller -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="BUILDRUN_EXECUTOR")].value}') == $1 ]] && return
  kubectl -n shipwright-build set env deploy/shipwright-build-controller BUILDRUN_EXECUTOR=$1 >/dev/null
  kubectl -n shipwright-build rollout status deploy/shipwright-build-controller --timeout=180s >/dev/null
}
buildrun() {  # name secs
  kubectl -n $ns create -f - >/dev/null <<YAML
apiVersion: shipwright.io/v1beta1
kind: BuildRun
metadata: {name: $1}
spec:
  build: {name: b}
  paramValues: [{name: secs, value: "$2"}]
YAML
}
c() {  # kind name -> "status reason"
  kubectl -n $ns get $1 $2 -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status} {.status.conditions[?(@.type=="Succeeded")].reason}' 2>/dev/null
}
execname() { kubectl -n $ns get buildrun $1 -o jsonpath='{.status.executor.kind}/{.status.executor.name}'; }
cancel() { kubectl -n $ns patch buildrun $1 --type merge -p '{"spec":{"state":"BuildRunCanceled"}}' >/dev/null; }
waitrunning() {  # buildrun -> waits until the build pod runs
  local i
  for i in {1..120}; do
    kubectl -n $ns get pods -l buildrun.shipwright.io/name=$1 -o jsonpath='{.items[*].status.phase}' 2>/dev/null | grep -q Running && return 0
    sleep 1
  done
  return 1
}
ctrl() { kubectl -n shipwright-build scale deploy/shipwright-build-controller --replicas=$1 >/dev/null; }
ctrlerrs() {
  kubectl -n shipwright-build logs deploy/shipwright-build-controller --since=${1}s 2>/dev/null | grep -c 'failed to cancel executor' || true
}

case ${1:?scenario} in

cancel-pipelinerun)
  setup; executor PipelineRun
  buildrun br 40; waitrunning br
  ex=$(execname br); pr=${ex#*/}
  # wait until the last pipeline task (the strategy's build step) runs
  for i in {1..120}; do
    kubectl -n $ns get pods -l tekton.dev/pipelineRun=$pr -o jsonpath='{range .items[*]}{.status.containerStatuses[*].name}={.status.phase} {end}' | grep -q 'step-build[^ ]*=Running' && break
    sleep 1
  done
  print "$(date +%T) running: BuildRun $(c buildrun br), $ex $(c pipelinerun $pr)"
  cancel br
  for i in {1..25}; do
    print "$(date +%T) BuildRun $(c buildrun br) | PipelineRun $pr $(c pipelinerun $pr) spec.status=$(kubectl -n $ns get pipelinerun $pr -o jsonpath='{.spec.status}') | TaskRuns $(kubectl -n $ns get taskruns -l tekton.dev/pipelineRun=$pr -o jsonpath='{range .items[*]}{.status.conditions[0].reason} {end}')"
    [[ $(c pipelinerun $pr) == True* || $(c pipelinerun $pr) == False* ]] && break
    sleep 3
  done | uniq -f1
  print "build log: $(kubectl -n $ns logs -l tekton.dev/pipelineRun=$pr -c step-build 2>/dev/null | tr '\n' ' ')"
  ;;

cancel-finished)
  setup; executor TaskRun
  buildrun br 15; waitrunning br
  tr=$(kubectl -n $ns get buildrun br -o jsonpath='{.status.taskRunName}')
  print "$(date +%T) running: BuildRun $(c buildrun br), TaskRun $tr $(c taskrun $tr)"
  ctrl 0; print "$(date +%T) controller scaled to 0"
  for i in {1..60}; do [[ $(c taskrun $tr) == True* ]] && break; sleep 2; done
  print "$(date +%T) TaskRun $tr $(c taskrun $tr), BuildRun $(c buildrun br)"
  cancel br; print "$(date +%T) BuildRun canceled by the user"
  ctrl 1; kubectl -n shipwright-build rollout status deploy/shipwright-build-controller --timeout=180s >/dev/null
  print "$(date +%T) controller back"
  sleep ${WAIT:-90}
  print "$(date +%T) BuildRun $(c buildrun br) completionTime=$(kubectl -n $ns get buildrun br -o jsonpath='{.status.completionTime}')"
  print "controller errors 'failed to cancel executor' in the last ${WAIT:-90} s: $(ctrlerrs ${WAIT:-90})"
  kubectl -n shipwright-build logs deploy/shipwright-build-controller --since=${WAIT:-90}s | grep -m1 'failed to cancel executor' | cut -c1-400 || true
  ;;

cancel-completed)
  setup; executor TaskRun
  buildrun br 5
  for i in {1..90}; do [[ $(c buildrun br) == True* ]] && break; sleep 2; done
  print "$(date +%T) BuildRun $(c buildrun br)"
  cancel br; sleep ${WAIT:-60}
  print "$(date +%T) BuildRun $(c buildrun br); controller errors in ${WAIT:-60} s: $(ctrlerrs ${WAIT:-60})"
  executor PipelineRun
  buildrun br2 5
  for i in {1..90}; do [[ $(c buildrun br2) == True* ]] && break; sleep 2; done
  print "$(date +%T) PipelineRun executor: BuildRun br2 $(c buildrun br2)"
  cancel br2; sleep 10
  print "$(date +%T) after cancel: BuildRun br2 $(c buildrun br2)"
  ;;

*) print "unknown scenario $1"; exit 2 ;;
esac
