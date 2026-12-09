#!/opt/homebrew/bin/bash
#
# IEC 全量重建驱动（15 步）。
#
# 不 vendor 源码：IEC_ROOT 由 build-iec.sh 指向从上游拉下来的树。
#   IEC_ROOT=/path/to/Guncat-Work-for-hmos/third_party/bettersh/iec ./run-all-iec.sh
#
set -uo pipefail

: "${IEC_ROOT:?需要 IEC_ROOT 指向 bettersh/iec 目录}"
export OHOS_SDK="${OHOS_SDK:-$HOME/Downloads/command-line-tools/sdk/default/openharmony}"
export JOBS="${JOBS:-8}"

cd "$IEC_ROOT/scripts" || exit 1

LOG_DIR=${IEC_LOG_DIR:-$HOME/ohos-build/iec-logs}
mkdir -p "$LOG_DIR"

# 依赖在前：openssl → pcre2 → curl → git；其余命令库彼此独立。
STEPS=(
  "optional/build_openssl.sh"
  "optional/build_pcre2.sh"
  "optional/build_curl.sh"
  "optional/build_git.sh"
  "optional/build_curlcmd.sh"
  "build_toybox.sh"
  "build_mksh.sh"
  "build_libarchive.sh"
  "optional/build_jq.sh"
  "optional/build_bc.sh"
  "optional/build_dropbear.sh"
  "optional/build_sftp.sh"
  "build_extra_commands.sh"
  "optional/build_node.sh"
  "optional/build_python.sh"
)

: > "$LOG_DIR/summary.txt"
fail=0
for step in "${STEPS[@]}"; do
  name="$(basename "$step" .sh)"
  log="$LOG_DIR/$name.log"
  start=$(date +%s)
  printf '>>> %s START %s\n' "$name" "$(date +%H:%M:%S)" | tee -a "$LOG_DIR/summary.txt"
  /opt/homebrew/bin/bash "$step" > "$log" 2>&1
  rc=$?
  dur=$(( $(date +%s) - start ))
  if [ $rc -eq 0 ]; then
    printf '    %-24s OK    %ss\n' "$name" "$dur" | tee -a "$LOG_DIR/summary.txt"
  else
    fail=$((fail + 1))
    printf '    %-24s FAIL  %ss  (rc=%d, see %s)\n' "$name" "$dur" "$rc" "$log" | tee -a "$LOG_DIR/summary.txt"
  fi
done

printf '>>> ALL DONE %s  失败 %d 个\n' "$(date +%H:%M:%S)" "$fail" | tee -a "$LOG_DIR/summary.txt"
