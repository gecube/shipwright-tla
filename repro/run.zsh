#!/bin/zsh
# Runs tla_test.go in an exported copy of shipwright-io/build at the pinned
# revision; the checkout stays untouched.  ./run.zsh [/path/to/shipwright-build]
set -eu
here=${0:A:h}
src=${1:-$HOME/src/shipwright-build}
rev=${REV:-c88baba5b}
work=${WORK:-$here/../work/build-$rev}
if [[ ! -d $work ]]; then
  mkdir -p $work
  git -C $src archive $rev | tar -x -C $work
fi
cp $here/tla_test.go $work/pkg/reconciler/buildrun/tla_test.go
cd $work
go test -mod=mod -count=${COUNT:-1} -run 'TestTLA' -v ./pkg/reconciler/buildrun/ 2>&1 | grep -E '^(=== RUN|--- |    tla_test|PASS|FAIL|ok|# )' 
