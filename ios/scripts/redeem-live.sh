#!/usr/bin/env bash
# H10 换购联调：本机临时 Postgres（SCRAM、TCP）+ 本机服务端 + 一台模拟器跑 RedeemLiveUITests（手机对本机服务端）。
# 用法：scripts/redeem-live.sh <UDID> [用例,…]（先 build-for-testing 到 ${DD}，默认 /tmp/yh-redeem-dd）
#   用例名：1 2 3 4 5 6（不写 = 全部）。4 是「v5 → v6 覆盖升级」，要 OLD_APP=<origin/main 构建的 Debug 模拟器包 YuanhuiZhangben.app>，
#   没给就跳过 4。旧包这样造：git archive origin/main ios | tar -x -C <临时目录>，xcodegen generate，
#   xcodebuild -scheme YuanhuiZhangben -configuration Debug -destination id=<UDID> -derivedDataPath <另一个目录> build。
# 做的事：建临时库 → 迁移（跑两遍，第二遍应「没有新的迁移」）→ 起服务端 → 每条用例新建一家店「E2E-换购联调-<时间>-<n>」和家用号、
# 卸掉模拟器上的 App 从干净安装开始 → 跑这条用例 → psql 读这家店的 redeems / ops 并核对行数 → 最后停服务端、删库（REVIEW.md 12.6）。
# 用例 4 分两段：4a 用改过 UITargetAppPath 的 xctestrun（xcodebuild 装的是旧包）跑 test4aOldAppV5Prepare，
#   4b 用原样的 xctestrun 跑 test4bUpgradeToV6Repull（xcodebuild 把本分支的包覆盖装上，中间不卸载，数据留着）。
# 口令随机生成，只在环境变量里，不写文件、不打印。可调：PGPORT、PORT、DD、OUT（xcresult 放哪）。
set -euo pipefail
export LC_ALL=en_US.UTF-8   # 不设的话 Postgres 启动时报「postmaster became multithreaded during startup」
udid="$1"; cases="${2:-1,2,3,4,5,6}"
DD="${DD:-/tmp/yh-redeem-dd}"
OUT="${OUT:-/tmp/yh-redeem-results}"
PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@16/bin}"
here="$(cd "$(dirname "$0")" && pwd)"
server="${here}/../../server"
work=$(mktemp -d /tmp/yh-redeem-live.XXXXXX)
# 临时库一律建在本次 mktemp 出来的目录里，不认外面的 PGDATA：清理时会整个删掉，认了就可能删到别人的库（#100 Codex 必须修 1）
pgdata="${work}/pg"; unset PGDATA
pgport="${PGPORT:-55610}"; port="${PORT:-8810}"; unset PGPORT
pgpw=$(openssl rand -hex 16); pw=$(openssl rand -hex 12)
export PGPASSWORD="${pgpw}"
stamp=$(date +%Y%m%d-%H%M%S)
log() { echo "REDEEM-LIVE $(date '+%F %T %Z') $*"; }
mkdir -p "${OUT}"

cleanup() {
  set +e
  [[ -n "${spid:-}" ]] && kill "${spid}" 2>/dev/null
  "${PGBIN}/pg_ctl" -D "${pgdata}" -m fast stop >/dev/null 2>&1
  rm -rf "${work}" "${oldrun:-}"
  log "清理：服务端已停、临时库已删（${pgdata}）"
}
trap cleanup EXIT

printf '%s\n' "${pgpw}" > "${work}/pwfile"
"${PGBIN}/initdb" -D "${pgdata}" -U yh --auth=scram-sha-256 --pwfile="${work}/pwfile" >/dev/null
rm -f "${work}/pwfile"
"${PGBIN}/pg_ctl" -D "${pgdata}" -o "-p ${pgport} -k ${work} -c listen_addresses=127.0.0.1" -l "${work}/pg.log" start >/dev/null
"${PGBIN}/createdb" -h 127.0.0.1 -p "${pgport}" -U yh yh_redeem
export DATABASE_URL="postgres://yh:${pgpw}@127.0.0.1:${pgport}/yh_redeem"
psql() { "${PGBIN}/psql" -h 127.0.0.1 -p "${pgport}" -U yh -d yh_redeem -qAt -v ON_ERROR_STOP=1 "$@"; }
cd "${server}"
log "迁移第一遍：$(node scripts/migrate.ts 2>&1 | tr '\n' ' ')"
log "迁移第二遍：$(node scripts/migrate.ts 2>&1 | tr '\n' ' ')"
PORT=${port} HOST=127.0.0.1 node src/server.ts > "${work}/server.log" 2>&1 &
spid=$!
for _ in $(seq 1 50); do curl -fs "http://127.0.0.1:${port}/healthz" >/dev/null && break; sleep 0.2; done
log "服务端起来了：/healthz $(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/healthz")"

# 每条用例一家新店
new_store() {
  local name="E2E-换购联调-${stamp}-$1"
  user="e2e-redeem-$(date +%H%M%S)-$1"
  sid=$(node scripts/create-store.ts --name "${name}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
  ACCOUNT_PASSWORD="${pw}" node scripts/create-account.ts --store "${sid}" --username "${user}" >/dev/null
  log "用例 $1：建店 ${name}（${sid}）、家用号 ${user}"
}

xctestrun=$(ls "${DD}"/Build/Products/*.xctestrun | head -1)
# 用例 4a 的 xctestrun：被测 App 换成旧包（别的原样）
old_xctestrun() {
  oldrun="${xctestrun%.xctestrun}-redeem-old.xctestrun"
  python3 - "${xctestrun}" "${oldrun}" "${OLD_APP}" <<'PY'
import plistlib, sys
src, dst, old = sys.argv[1:]
new = "__TESTROOT__/Debug-iphonesimulator/YuanhuiZhangben.app"
def swap(v):
    if isinstance(v, dict): return {k: swap(x) for k, x in v.items()}
    if isinstance(v, list): return [swap(x) for x in v]
    return old if v == new else v
with open(src, "rb") as f: d = plistlib.load(f)
with open(dst, "wb") as f: plistlib.dump(swap(d), f)
PY
}

export TEST_RUNNER_YH_LIVE_BASE="http://localhost:${port}" TEST_RUNNER_YH_LIVE_PASSWORD="${pw}"
export TEST_RUNNER_YH_SIM_DATA="${HOME}/Library/Developer/CoreSimulator/Devices/${udid}/data"
export TEST_RUNNER_YH_REDEEM_STATE="${work}/upgrade-state.json"
failed=0
# run <测试方法> [xctestrun]
run() {
  local rc
  set +e
  TEST_RUNNER_YH_LIVE_USER="${user}" xcodebuild -xctestrun "${2:-${xctestrun}}" -destination "id=${udid}" \
    -collect-test-diagnostics never -resultBundlePath "${OUT}/${stamp}-$1.xcresult" test-without-building \
    "-only-testing:YuanhuiZhangbenUITests/RedeemLiveUITests/$1" 2>&1 \
    | grep --line-buffered -E "error:|REDEEM-LIVE|Test Case .*(passed|failed|skipped)|Executed|\*\* TEST"
  rc=${PIPESTATUS[0]}
  set -e
  if [[ ${rc} -ne 0 ]]; then failed=1; log "$1 没过（xcodebuild 退出码 ${rc}）"; fi
  return 0
}
# check <期望的 redeems 行数>：psql 读这家店
check() {
  local n
  n=$(psql -c "SELECT count(*) FROM redeems WHERE store_id = '${sid}'")
  log "psql redeems（${n} 行，期望 $1）：$(psql -c "SELECT coalesce(string_agg(r.amount_fen || '分 ' || d.label
      || CASE WHEN r.reverses_id IS NOT NULL THEN ' 冲销行' ELSE '' END || CASE WHEN r.voided_at IS NOT NULL THEN ' 已撤' ELSE '' END
      || CASE WHEN r.flags <> '{}' THEN ' ' || r.flags::text ELSE '' END, '；' ORDER BY r.rev), '（空）')
    FROM redeems r JOIN devices d ON d.store_id = r.store_id AND d.id = r.device_id WHERE r.store_id = '${sid}'")"
  log "psql ops：$(psql -c "SELECT string_agg(type || '/' || status || ' ×' || c, '，' ORDER BY type, status)
    FROM (SELECT type, status, count(*) c FROM ops WHERE store_id = '${sid}' GROUP BY 1, 2) t")"
  if [[ "${n}" != "$1" ]]; then failed=1; log "redeems 行数不对"; fi
}
fresh() { xcrun simctl uninstall "${udid}" cn.yuanhuishop.zhangben 2>/dev/null || true; }

IFS=',' read -ra list <<< "${cases}"
for c in "${list[@]}"; do
  case "${c}" in
    1) new_store 1; fresh; run test1FamilyRecordAndUndo; check 2 ;;
    2) new_store 2; fresh; run test2CashierSeesFamilyVoid; check 3 ;;
    3) new_store 3; fresh; run test3OfflineThreeThenReplay; check 3 ;;
    4) if [[ -z "${OLD_APP:-}" ]]; then log "用例 4：没给 OLD_APP，跳过"; continue; fi
       new_store 4; fresh; old_xctestrun
       run test4aOldAppV5Prepare "${oldrun}"
       run test4bUpgradeToV6Repull; check 2
       log "psql 流水：$(psql -c "SELECT string_agg(type || CASE WHEN reverses_entry_id IS NOT NULL THEN '(冲销)' ELSE '' END || ' ×' || c, '，')
         FROM (SELECT type, reverses_entry_id IS NOT NULL AS rv, count(*) c, max(reverses_entry_id::text) reverses_entry_id FROM entries WHERE store_id = '${sid}' GROUP BY 1, 2) t")" ;;
    5) new_store 5; fresh; run test5KickedFamilyLateRedeemAndHeldVoid; check 3 ;;
    6) new_store 6; fresh; run test6ReportTodayIncludesRedeem; check 1 ;;
    *) log "不认识的用例：${c}"; failed=1 ;;
  esac
done
log "服务端日志里的 5xx / error 级：$(grep -cE '"level":(50|60)|"statusCode":5' "${work}/server.log" || true) 条"
if [[ ${failed} -ne 0 ]]; then log "有没过的；服务端日志最后 20 行："; tail -20 "${work}/server.log" | cut -c1-300; exit 1; fi
log "全部通过"
