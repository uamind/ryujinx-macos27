#!/bin/bash
# run-with-interposer.sh — 用 DYLD interposer 启动 Ryujinx 并测量存活时长
#
# 用法：./run-with-interposer.sh [MINUTES] [IMS_FAKE]
#   MINUTES  观察时长（默认 20）
#   IMS_FAKE off|coreclr|restore|all（默认 restore：只伪造 RestoreState 的调用）
#
# 产物：
#   /tmp/ims.ryu-<ts>.log       interposer 事件日志
#   /tmp/ims.ryu-<ts>.summary   存活时长 / 退出方式 / 事件统计
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
DYLIB="$HERE/build/libimsinterposer.dylib"
APP=/Applications/Ryujinx.app
GAME="${RYU_GAME:-/Volumes/Ventoy/Games/[XCI][Mario Kart 8 Deluxe][3.0.1][1G+1U+1D][11.24 GB].xci}"
MINUTES="${1:-20}"
FAKE="${2:-off}"   # 默认只观测；off=不伪造（restore/all 仅用于复现失败模式，t8 已否决 no-op 规避）
TS=$(date +%Y%m%d-%H%M%S)
LOG="/tmp/ims.ryu-$TS.log"
SUM="/tmp/ims.ryu-$TS.summary"

[ -x "$DYLIB" ] || { echo "缺少 $DYLIB，先编译" >&2; exit 1; }

echo "== 启动：fake=$FAKE 观察 ${MINUTES}min ==" | tee "$SUM"
echo "log: $LOG" | tee -a "$SUM"

START=$(date +%s)
IMS_LOG="$LOG" IMS_FAKE="$FAKE" \
DYLD_INSERT_LIBRARIES="$DYLIB" \
  nohup "$APP/Contents/MacOS/Ryujinx" "$GAME" >/tmp/ims.ryu-stdout-$TS.txt 2>&1 &
PID=$!
disown 2>/dev/null || true
echo "pid=$PID" | tee -a "$SUM"
echo "$TS" > /tmp/ims.ryu.current

END=$(( START + MINUTES*60 ))
while kill -0 "$PID" 2>/dev/null; do
  NOW=$(date +%s)
  [ "$NOW" -ge "$END" ] && break
  sleep 5
done

NOW=$(date +%s)
ALIVE=$(( NOW - START ))
if kill -0 "$PID" 2>/dev/null; then
  echo "RESULT=ALIVE survival=${ALIVE}s (>${MINUTES}min) 手动结束" | tee -a "$SUM"
  kill -TERM "$PID" 2>/dev/null
  sleep 3
  kill -9 "$PID" 2>/dev/null
else
  wait "$PID" 2>/dev/null
  echo "RESULT=DIED survival=${ALIVE}s" | tee -a "$SUM"
fi

echo "--- interposer 事件统计 ---" | tee -a "$SUM"
printf 'TSS calls : %s\n' "$(grep -c TSS "$LOG" 2>/dev/null || echo 0)" | tee -a "$SUM"
printf 'FAKE calls: %s\n' "$(grep -c FAKE "$LOG" 2>/dev/null || echo 0)" | tee -a "$SUM"
grep "fn=MachExceptionInfo::RestoreState" "$LOG" 2>/dev/null | head -5 | tee -a "$SUM"
echo "--- 新崩溃报告 ---" | tee -a "$SUM"
ls -t ~/Library/Logs/DiagnosticReports/dotnet*.ips 2>/dev/null | head -3 | tee -a "$SUM"
