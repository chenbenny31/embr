#!/bin/bash
# second extra set: the pool size on its own, at cap 16 and cap 48 (not part of the 50 runs)
cd ~/embr && SENDER=ec2-user@SENDER SSH_KEY=$HOME/.ssh/bench OUT=$HOME/zcx-results-extra2 SEED=20261130 BUDGET_MIN=40 \
  ROUNDS=0 FILE_GB=8 EXTRA_ROUNDS=5 \
  EXTRA_SPECS="send_zc 16 mru 32;send_zc 16 mru 128;uring_copy 16 mru 32;send_zc 48 mru 32" \
  bash bench/zc_inpath.sh > ~/zcx-extra2.log 2>&1
echo $? > ~/zcx-extra2.rc
