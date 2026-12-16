#!/bin/zsh
# Run TLC on one config: ./run.zsh PRCancel
# tla2tools.jar from ~/.cache/tla-tools, Java from the eclipse-temurin image.
set -eu
cd ${0:A:h}
cfg=${1:?config name}
tools=${TLA_TOOLS_DIR:-$HOME/.cache/tla-tools}
module=${MODULE:-BuildRunExecutor}
exec docker run --rm --network none -v $PWD:/spec:ro -v $tools:/tools:ro -w /tmp \
  eclipse-temurin:21-jre java -XX:+UseParallelGC -cp /tools/tla2tools.jar tlc2.TLC \
  -workers auto -deadlock -metadir /tmp/states \
  -config /spec/cfg/$cfg.cfg /spec/$module.tla
