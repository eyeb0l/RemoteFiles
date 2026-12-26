#!/bin/bash
# Offline-folder benchmark (docs/PERFORMANCE.md). Usage: CAND=. BASE=../baseline benchmark-paired.sh OUTPUT RTTS RUNS PORT
# Alternates the baseline checkout (today's code + harness) with the candidate, reversing each pass.
set -u
CAND=${CAND:?the candidate checkout}
BASE=${BASE:?a worktree of the baseline, harness commit included}
out=$1; rtts=$2; runs=$3; port=$4
for pass in 0 1; do
  for rtt in ${rtts//,/ }; do
    if [ $pass = 0 ]; then order="base cand"; else order="cand base"; fi
    for which in $order; do
      if [ $which = base ]; then checkout=$BASE; else checkout=$CAND; fi
      extras=0; if [ $pass = 0 ] && [ $rtt = 40 ]; then extras=1; fi
      echo "$(date +%T) pass $pass rtt $rtt $which extras $extras" >&2
      REMOTEFILES_BENCHMARK_OFFLINE_EXTRAS=$extras REMOTEFILES_BENCHMARK_OFFLINE_ARMS=current \
        python3 -B $CAND/scripts/benchmark_performance.py run --kind transport --skip-build --checkout $checkout \
        --output $out --label $which --rtt $rtt --runs $runs --only offline --port $port >/dev/null 2>&1 || echo "FAILED $which $rtt" >&2
    done
  done
done
