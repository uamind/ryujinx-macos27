#!/bin/bash
# exp-forward-capture.sh — 两段实验，串行执行
#   A: PAL_MachExceptionMode=7 —— 把不可见的 EXC_GUARD 换成带 fault 地址/PC 的崩溃报告
#   B: interposer observe-only —— 命中 forward/RestoreState 时 dump MachExceptionInfo 后退出
#
# 用法: ./exp-forward-capture.sh [每段预算秒数，默认 480]
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
APP=/Applications/Ryujinx.app
GAME="/Volumes/Ventoy/Games/[XCI][Mario Kart 8 Deluxe][3.0.1][1G+1U+1D][11.24 GB].xci"
BUDGET=${1:-480}
OUT=/tmp/ims.exp
mkdir -p "$OUT"

wait_exit() {
  local pid=$1 end=$(( $(date +%s) + $2 ))
  while kill -0 "$pid" 2>/dev/null; do
    [ "$(date +%s)" -ge "$end" ] && return 1
    sleep 3
  done
  return 0
}

echo "=== A: PAL_MachExceptionMode=7  $(date +%T) ==="
A_LOG="$OUT/A-mode7.log"
PAL_MachExceptionMode=7 nohup "$APP/Contents/MacOS/Ryujinx" "$GAME" >"$A_LOG" 2>&1 &
A_PID=$!
A_START=$(date +%s)
if wait_exit "$A_PID" "$BUDGET"; then
  wait "$A_PID" 2>/dev/null; A_EXIT=$?
  echo "A: DIED after $(( $(date +%s) - A_START ))s exit=$A_EXIT"
else
  echo "A: ALIVE after $(( $(date +%s) - A_START ))s -> kill"
  kill -TERM "$A_PID" 2>/dev/null; sleep 3; kill -9 "$A_PID" 2>/dev/null
fi
sleep 5

echo "=== B: interposer observe-only  $(date +%T) ==="
B_ILOG="$OUT/B-interposer.log"
: > "$B_ILOG"
IMS_LOG="$B_ILOG" IMS_VERBOSE=1 IMS_TRACE_MSG=1 IMS_ABORT_ON_FORWARD=1 IMS_ABORT_ON_RESTORE=1 \
DYLD_INSERT_LIBRARIES="$HERE/build/libimsinterposer.dylib" \
  nohup "$APP/Contents/MacOS/Ryujinx" "$GAME" >"$OUT/B-stdout.log" 2>&1 &
B_PID=$!
B_START=$(date +%s)
if wait_exit "$B_PID" "$BUDGET"; then
  wait "$B_PID" 2>/dev/null; B_EXIT=$?
  echo "B: EXITED after $(( $(date +%s) - B_START ))s exit=$B_EXIT"
else
  echo "B: ALIVE after $(( $(date +%s) - B_START ))s -> kill"
  kill -TERM "$B_PID" 2>/dev/null; sleep 3; kill -9 "$B_PID" 2>/dev/null
fi
echo "=== 事件摘录 ==="
grep -E "FORWARD-SEND|EXC=|ABORT-ON|fn=MachExceptionInfo" "$B_ILOG" 2>/dev/null | head -20
echo "=== 新崩溃报告 ==="
ls -t ~/Library/Logs/DiagnosticReports/dotnet*.ips 2>/dev/null | head -2
