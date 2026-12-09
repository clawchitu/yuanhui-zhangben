#!/usr/bin/env bash
# 商店截图（S30，plan-v2 §8 S30「演示店截图脚本」）：本机临时 Postgres + 本机服务端（演示入口开）+ 演示小店（种子就是线上审核店那一份
# server/src/demo/seed.ts），Debug 包连本机 8787，从登录页「看看演示」进去逐页截整屏（StoreShotsUITests）。
# 用法：scripts/store-shots.sh <UDID> <输出目录>（先 build-for-testing 到 ${DD}，默认 /tmp/yh-shots-dd）；scripts/store-shots.sh --self-test
# 输出目录里只清本脚本产出的同名文件，别的不动。
#   UDID 用 scripts/sim-create.sh 建的、本次专用的模拟器：6.9 寸 iPhone-17-Pro-Max（1320×2868）、6.3 寸 iPhone-17-Pro（1206×2622）、
#   6.5 寸 iPhone-14-Plus（1284×2778）。脚本会把它的系统语言设成简体中文、给本 App 相机权限、状态栏固定 9:41 满电。
# 输出：00-login … 09-settings.png（设备原始分辨率）和同名 .tree.txt（界面树，核对用）；02-sell 另出一张 02-sell-cam.png：
#   模拟器没有相机，取景框是黑的，用 store-shots-camfill.py 把黑框换成「对着一张条码」的合成画面（码是审核条码页上的矿泉水）。
# TEST=testReviewWalkthrough 时改跑审核走查（按 docs/appstore/submission.md 的 Review Notes 走一遍，截图 w01…w10）。
# 口令随机生成，只在环境变量里（数据库口令建库时在 0700 临时目录里短暂落一次盘、用完即删），不打印。结束时停服务端、删临时库。只关、只动传进来的这台模拟器。
set -euo pipefail
export LC_ALL=en_US.UTF-8

# 只清本脚本产出的文件（固定的这些名字），输出目录里别的东西一律不动
SHOTS=(00-login 01-home 02-sell 03-stockIn 04-reports 05-records 06-products 07-expiry 08-count 09-settings
       w01-sell w02-undo w03-reports w04-records w05-stock w06-delete)
clear_shots() {
  local n
  for n in "${SHOTS[@]}"; do rm -f "$1/$n.png" "$1/$n.tree.txt"; done
  rm -f "$1/02-sell-cam.png"
}
# 用例结果判定（只看 xcodebuild 的结果行）：要有 passed，且没有 failed、skipped（被跳过不算走查过）
judge_result() {
  if grep -qE "Test skipped|Test Case .*skipped" "$1"; then echo "用例被跳过（原因见上面的 Test skipped 行，比如走查要北京时间 03:40 以后跑）" >&2; return 1; fi
  if grep -qE "Test Case .*failed|error:" "$1" || ! grep -qE "Test Case .*passed" "$1"; then echo "用例没通过" >&2; return 1; fi
}
if [[ "${1:-}" == "--self-test" ]]; then
  d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
  printf "%s\n" "Test Case '-[X testReviewWalkthrough]' passed (1.0 seconds)." > "$d/r-pass"
  printf "%s\n" "X.swift:95: -[X testReviewWalkthrough] : Test skipped - 北京时间 03:40 以后再跑" "Test Case '-[X testReviewWalkthrough]' skipped (0.1 seconds)." > "$d/r-skip"
  printf "%s\n" "X.swift:1: error: -[X t] : XCTAssertEqual failed" "Test Case '-[X t]' failed (2.0 seconds)." > "$d/r-fail"
  : > "$d/r-empty"
  # 一条跳过、一条通过：也不算过（不能只看有没有 passed）
  cat "$d/r-skip" > "$d/r-mixed"; printf "%s\n" "Test Case '-[X testStoreShots]' passed (9.0 seconds)." >> "$d/r-mixed"
  judge_result "$d/r-pass" || { echo "自检失败：passed 判成没通过"; exit 1; }
  for r in r-skip r-fail r-empty r-mixed; do
    if judge_result "$d/$r" 2>/dev/null; then echo "自检失败：$r 判成通过"; exit 1; fi
  done
  rm -f "$d"/r-*
  touch "$d/keep.md" "$d/README.png" "$d/99-family.png" "$d/01-home-old.png" "$d/w07-mine.png" \
        "$d/01-home.png" "$d/01-home.tree.txt" "$d/02-sell-cam.png" "$d/w03-reports.png"; mkdir "$d/sub"; touch "$d/sub/02-sell.png"
  clear_shots "$d"
  left=$(cd "$d" && find . -type f | LC_ALL=C sort | tr '\n' ' ')
  [[ "$left" == "./01-home-old.png ./99-family.png ./README.png ./keep.md ./sub/02-sell.png ./w07-mine.png " ]] && { echo "自检通过"; exit 0; } || { echo "自检失败：剩下 $left"; exit 1; }
fi
udid="${1:?需要模拟器 UDID}"; out="${2:?需要输出目录}"
mkdir -p "${out}"; out=$(cd "${out}" && pwd)   # 下面会 cd 到 server/，相对路径要先转成绝对路径
DD="${DD:-/tmp/yh-shots-dd}"
TEST="${TEST:-testStoreShots}"
PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@16/bin}"
here="$(cd "$(dirname "$0")" && pwd)"
server="${here}/../../server"
work=$(mktemp -d /tmp/yh-store-shots.XXXXXX)
pgport=55690; port=8787   # 8787 是 Debug 包的默认地址
pgpw=$(openssl rand -hex 16); pw=$(openssl rand -hex 12)
export PGPASSWORD="${pgpw}"
log() { echo "STORE-SHOTS $(date '+%F %T %Z') $*"; }
cleanup() {
  set +e
  [[ -n "${spid:-}" ]] && kill "${spid}" 2>/dev/null
  "${PGBIN}/pg_ctl" -D "${work}/pg" -m fast stop >/dev/null 2>&1
  rm -rf "${work}"
  log "清理：服务端已停、临时库已删"
}
trap cleanup EXIT

printf '%s\n' "${pgpw}" > "${work}/pwfile"
"${PGBIN}/initdb" -D "${work}/pg" -U yh --auth=scram-sha-256 --pwfile="${work}/pwfile" >/dev/null
rm -f "${work}/pwfile"
"${PGBIN}/pg_ctl" -D "${work}/pg" -o "-p ${pgport} -k ${work} -c listen_addresses=127.0.0.1" -l "${work}/pg.log" start >/dev/null
"${PGBIN}/createdb" -h 127.0.0.1 -p ${pgport} -U yh yh_shots
export DATABASE_URL="postgres://yh:${pgpw}@127.0.0.1:${pgport}/yh_shots"
cd "${server}"
node scripts/migrate.ts >/dev/null
demo=$(printf '%s\n' "${pw}" | node scripts/create-demo-store.ts --username store-shots)   # 失败时 set -e 在这里停
log "演示小店：${demo}"
# 端口被别的服务端占着时，新起的会绑定失败退出，而 healthz 由旧的回 200：先确认端口空着
if curl -fs "http://127.0.0.1:${port}/healthz" >/dev/null 2>&1; then log "端口 ${port} 已经有服务在跑，先停掉它"; exit 1; fi
DEMO_LOGIN_ENABLED=1 PORT=${port} HOST=127.0.0.1 node src/server.ts > "${work}/server.log" 2>&1 &
spid=$!
for _ in $(seq 1 50); do curl -fs "http://127.0.0.1:${port}/healthz" >/dev/null && break; sleep 0.2; done
curl -fs "http://127.0.0.1:${port}/healthz" >/dev/null && kill -0 "${spid}" 2>/dev/null || { log "服务端没起来"; tail -20 "${work}/server.log"; exit 1; }
log "配置：$(curl -s "http://127.0.0.1:${port}/v1/config")"

xcrun simctl boot "${udid}" 2>/dev/null || true
xcrun simctl bootstatus "${udid}" -b >/dev/null
xcrun simctl spawn "${udid}" defaults write "Apple Global Domain" AppleLanguages -array zh-Hans-CN
xcrun simctl spawn "${udid}" defaults write "Apple Global Domain" AppleLocale zh_CN
xcrun simctl shutdown "${udid}"; xcrun simctl boot "${udid}"; xcrun simctl bootstatus "${udid}" -b >/dev/null
xcrun simctl status_bar "${udid}" override --time "9:41" --dataNetwork wifi --wifiMode active --wifiBars 3 \
  --cellularMode active --cellularBars 4 --batteryState discharging --batteryLevel 100
xcrun simctl uninstall "${udid}" cn.yuanhuishop.zhangben 2>/dev/null || true
xcrun simctl install "${udid}" "${DD}/Build/Products/Debug-iphonesimulator/YuanhuiZhangben.app"
xcrun simctl privacy "${udid}" grant camera cn.yuanhuishop.zhangben
clear_shots "${out}"
# xcodebuild 跑完用例后偶尔挂着不退：截图在用例里已经写完，给它 7 分钟上限
tmo=(); command -v timeout >/dev/null && tmo=(timeout 420)
set +e
(cd "${here}/.." && TEST_RUNNER_YH_SHOTS_BASE="http://localhost:${port}" TEST_RUNNER_YH_SHOTS_OUT="${out}" TEST_RUNNER_YH_SHOTS_USER=store-shots TEST_RUNNER_YH_SHOTS_PASSWORD="${pw}" ${tmo[@]+"${tmo[@]}"} \
  xcodebuild -project YuanhuiZhangben.xcodeproj -scheme YuanhuiZhangben -destination "id=${udid}" -derivedDataPath "${DD}" \
  -collect-test-diagnostics never test-without-building "-only-testing:YuanhuiZhangbenUITests/StoreShotsUITests/${TEST}" 2>&1 \
  | grep --line-buffered -E "error:|Test skipped|Test Case .*(passed|failed|skipped)" | tee "${work}/result")
set -e
judge_result "${work}/result" || exit 1
[[ "${TEST}" == testStoreShots ]] || exit 0
n=0; for x in "${SHOTS[@]:0:10}"; do [[ -f "${out}/${x}.png" ]] && n=$((n + 1)); done
log "截了 ${n} 张（应为 10）"
[[ "${n}" == 10 ]] || exit 1
# 要 Pillow（pip3 install --user pillow）
python3 "${here}/store-shots-camfill.py" "${out}/02-sell.png" "${out}/02-sell-cam.png" 2100000000036
