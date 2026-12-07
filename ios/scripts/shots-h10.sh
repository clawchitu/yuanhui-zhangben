#!/usr/bin/env bash
# H10 换购截图：首页（家用、收银员）、面板（空、点了 8 元、满百确认）、记完后的首页、撤销面板、记的账。
# 用法（在 ios/ 下）：SHOTS_UDID=<模拟器> SHOTS_APP=<.app 路径> scripts/shots-h10.sh <前缀> [large|axmax] [输出目录]
#   前缀：文件名开头（i17 / se）；axmax = 系统最大辅助字号（用启动参数给，不改模拟器的系统设置）。大字模式一律开（默认）。
# 只用现成的模拟器和编好的 App，不建不删模拟器。拍完用 scripts/compare-h10.py 拼成一张 jpg。
set -euo pipefail
cd "$(dirname "$0")/.."
prefix=$1; size=${2:-large}; out="${3:-../docs/screenshots/h10-redeem/raw}"
mkdir -p "$out"; out=$(cd "$out" && pwd)
bundle=cn.yuanhuishop.zhangben
udid=$SHOTS_UDID
xcrun simctl install "$udid" "$SHOTS_APP"
xcrun simctl status_bar "$udid" override --time 19:48 --batteryState discharging --batteryLevel 90 \
  --cellularMode active --cellularBars 4 --wifiBars 3 || true
extra=()
[ "$size" = axmax ] && extra=(-UIPreferredContentSizeCategoryName UICTContentSizeCategoryAccessibilityXXXL)
shoot() {
  local name=$1; shift
  xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
  xcrun simctl launch "$udid" "$bundle" -uiLargeText on "$@" ${extra[@]+"${extra[@]}"} >/dev/null
  sleep 5
  xcrun simctl io "$udid" screenshot "$out/$prefix-$size-$name.png" >/dev/null 2>&1
  echo "截图 $out/$prefix-$size-$name.png" >&2
}
fam=(-uiFixture home -uiRecords)
cash=(-uiFixture home -uiRole cashier -uiRecords)
shoot 1-home-family    "${fam[@]}"
shoot 2-home-cashier   "${cash[@]}"
shoot 3-panel-empty    "${fam[@]}" -uiRedeemOpen -
shoot 4-panel-8        "${fam[@]}" -uiRedeemOpen 8
shoot 5-panel-confirm  "${fam[@]}" -uiRedeemOpen 150=
shoot 6-home-after     "${fam[@]}" -uiRedeemSeed last -uiScrollTo bottom
shoot 7-undo           "${fam[@]}" -uiRedeemSeed last -uiRoute undoLast
shoot 8-records        "${fam[@]}" -uiRedeemSeed -uiRoute records
xcrun simctl terminate "$udid" "$bundle" >/dev/null 2>&1 || true
xcrun simctl status_bar "$udid" clear || true
