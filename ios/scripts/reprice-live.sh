#!/usr/bin/env bash
# H11 改进价联调：本机临时 Postgres（SCRAM、TCP）+ 本机服务端 + 一台模拟器跑 CostEditLiveUITests（手机对本机服务端）。
# 用法：scripts/reprice-live.sh <UDID> [用例,…]（先 build-for-testing 到 ${DD}，默认 /tmp/yh-reprice-dd）
#   用例名：A B C D E（不写 = 全部）。
# 做的事：建临时库 → 迁移（跑两遍，第二遍应「没有新的迁移」）→ 起服务端 → 每条用例新建一家店「E2E-改进价联调-<时间>-<n>」和家用号、
# 卸掉模拟器上的 App 从干净安装开始 → 跑这条用例（数据由测试进程走接口铺，手机上只做改价）→ psql 读这家店的商品、流水、ops 并核对
# → 最后停服务端、删库（REVIEW.md 12.6）。
# 口令随机生成，只在环境变量里，不写文件、不打印。可调：PGPORT、PORT、DD、OUT（xcresult 放哪）。
set -euo pipefail
export LC_ALL=en_US.UTF-8   # 不设的话 Postgres 启动时报「postmaster became multithreaded during startup」
udid="$1"; cases="${2:-A,B,C,D,E}"
DD="${DD:-/tmp/yh-reprice-dd}"
OUT="${OUT:-/tmp/yh-reprice-results}"
PGBIN="${PGBIN:-/opt/homebrew/opt/postgresql@16/bin}"
here="$(cd "$(dirname "$0")" && pwd)"
server="${here}/../../server"
work=$(mktemp -d /tmp/yh-reprice-live.XXXXXX)
# 临时库一律建在本次 mktemp 出来的目录里，不认外面的 PGDATA：清理时会整个删掉，认了就可能删到别人的库（同 redeem-live.sh）
pgdata="${work}/pg"; unset PGDATA
pgport="${PGPORT:-55612}"; port="${PORT:-8812}"; unset PGPORT
pgpw=$(openssl rand -hex 16); pw=$(openssl rand -hex 12)
export PGPASSWORD="${pgpw}"
stamp=$(date +%Y%m%d-%H%M%S)
log() { echo "REPRICE-LIVE $(date '+%F %T %Z') $*"; }
mkdir -p "${OUT}"

cleanup() {
  set +e
  [[ -n "${spid:-}" ]] && kill "${spid}" 2>/dev/null
  "${PGBIN}/pg_ctl" -D "${pgdata}" -m fast stop >/dev/null 2>&1
  rm -rf "${work}"
  log "清理：服务端已停、临时库已删（${pgdata}）"
}
trap cleanup EXIT

printf '%s\n' "${pgpw}" > "${work}/pwfile"
"${PGBIN}/initdb" -D "${pgdata}" -U yh --auth=scram-sha-256 --pwfile="${work}/pwfile" >/dev/null
rm -f "${work}/pwfile"
"${PGBIN}/pg_ctl" -D "${pgdata}" -o "-p ${pgport} -k ${work} -c listen_addresses=127.0.0.1" -l "${work}/pg.log" start >/dev/null
"${PGBIN}/createdb" -h 127.0.0.1 -p "${pgport}" -U yh yh_reprice
export DATABASE_URL="postgres://yh:${pgpw}@127.0.0.1:${pgport}/yh_reprice"
psql() { "${PGBIN}/psql" -h 127.0.0.1 -p "${pgport}" -U yh -d yh_reprice -qAt -v ON_ERROR_STOP=1 "$@"; }
cd "${server}"
log "迁移第一遍：$(node scripts/migrate.ts 2>&1 | tr '\n' ' ')"
log "迁移第二遍：$(node scripts/migrate.ts 2>&1 | tr '\n' ' ')"
PORT=${port} HOST=127.0.0.1 node src/server.ts > "${work}/server.log" 2>&1 &
spid=$!
for _ in $(seq 1 50); do curl -fs "http://127.0.0.1:${port}/healthz" >/dev/null && break; sleep 0.2; done
log "服务端起来了：/healthz $(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/healthz")"

# 每条用例一家新店
new_store() {
  local name="E2E-改进价联调-${stamp}-$1"
  user="e2e-reprice-$(date +%H%M%S)-$(echo "$1" | tr 'A-Z' 'a-z')"
  sid=$(node scripts/create-store.ts --name "${name}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
  ACCOUNT_PASSWORD="${pw}" node scripts/create-account.ts --store "${sid}" --username "${user}" >/dev/null
  log "用例 $1：建店 ${name}（${sid}）、家用号 ${user}"
}

xctestrun=$(ls "${DD}"/Build/Products/*.xctestrun | head -1)
export TEST_RUNNER_YH_LIVE_BASE="http://localhost:${port}" TEST_RUNNER_YH_LIVE_PASSWORD="${pw}"
failed=0
# run <测试方法>
run() {
  local rc
  set +e
  TEST_RUNNER_YH_LIVE_USER="${user}" xcodebuild -xctestrun "${xctestrun}" -destination "id=${udid}" \
    -collect-test-diagnostics never -resultBundlePath "${OUT}/${stamp}-$1.xcresult" test-without-building \
    "-only-testing:YuanhuiZhangbenUITests/CostEditLiveUITests/$1" 2>&1 \
    | grep --line-buffered -E "error:|REPRICE-LIVE|Test Case .*(passed|failed|skipped)|Executed|\*\* TEST"
  rc=${PIPESTATUS[0]}
  set -e
  if [[ ${rc} -ne 0 ]]; then failed=1; log "$1 没过（xcodebuild 退出码 ${rc}）"; fi
  return 0
}
# check <期望的「数量 货值」> <期望的流水（按 seq）> <期望的 reprice ops>：psql 读这家店（每条用例一家店、只有一个商品）
check() {
  local got entries ops
  got=$(psql -c "SELECT stock_qty || ' ' || stock_value_fen FROM products WHERE store_id = '${sid}'")
  entries=$(psql -c "SELECT coalesce(string_agg(type || CASE WHEN reverses_entry_id IS NOT NULL THEN '(冲销)' ELSE '' END
      || CASE WHEN type = 'cost_fix' THEN ' cogs ' || cogs_fen WHEN type = 'sale' THEN ' ' || qty_delta ELSE ' ' || value_delta_fen END
      || CASE WHEN voided_at IS NOT NULL THEN ' 已撤' ELSE '' END, '；' ORDER BY seq), '（空）') FROM entries WHERE store_id = '${sid}'")
  ops=$(psql -c "SELECT coalesce(string_agg(status || ' ×' || c, '，' ORDER BY status), '没有')
    FROM (SELECT status, count(*) c FROM ops WHERE store_id = '${sid}' AND type = 'reprice' GROUP BY 1) t")
  log "psql 商品（数量 货值）：${got}（期望 $1）"
  log "psql 流水：${entries}"
  log "psql reprice 的 ops：${ops}（期望 $3）；全部 ops：$(psql -c "SELECT string_agg(type || '/' || status || ' ×' || c, '，' ORDER BY type, status)
    FROM (SELECT type, status, count(*) c FROM ops WHERE store_id = '${sid}' GROUP BY 1, 2) t")"
  log "psql 流水类型：$(psql -c "SELECT string_agg(DISTINCT type, '，') FROM entries WHERE store_id = '${sid}'")；不变量 货值 = Σvalue_delta：$(psql -c "SELECT (SELECT sum(stock_value_fen) FROM products WHERE store_id = '${sid}') = (SELECT sum(value_delta_fen) FROM entries WHERE store_id = '${sid}')")"
  if [[ "${got}" != "$1" ]]; then failed=1; log "核对失败：商品的数量 / 货值不对"; fi
  if [[ "${entries}" != "$2" ]]; then failed=1; log "核对失败：流水不对，期望 $2"; fi
  if [[ "${ops}" != "$3" ]]; then failed=1; log "核对失败：reprice 的 ops 不对"; fi
}
fresh() { xcrun simctl uninstall "${udid}" cn.yuanhuishop.zhangben 2>/dev/null || true; }

four="stock_in 85000；stock_in(冲销) -58000；cost_adjust"
IFS=',' read -ra list <<< "${cases}"
for c in "${list[@]}"; do
  case "${c}" in
    A) new_store A; fresh; run testA_newGoodsRepriceTo85
       check "4 34000" "stock_in 58000 已撤；sale -6；${four} -16200；cost_fix cogs 16200" "applied ×1" ;;
    B) new_store B; fresh; run testB_wholeCaseRepriceTo5280
       check "120 26400" "stock_in 24000 已撤；stock_in 26400；stock_in(冲销) -24000" "applied ×1" ;;
    C) new_store C; fresh; run testC_staleThenApplied
       check "3 25500" "stock_in 58000 已撤；sale -6；sale -1；${four} -18900；cost_fix cogs 18900" "applied ×1" ;;
    D) new_store D; fresh; run testD_notLatestSwitchesTarget
       check "7 41200" "stock_in 58000；sale -6；stock_in 18000" "没有" ;;
    E) new_store E; fresh; run testE_secondDeviceSeesOnlyOldTypes
       check "4 34000" "stock_in 58000 已撤；sale -6；${four} -16200；cost_fix cogs 16200" "applied ×1" ;;
    *) log "不认识的用例：${c}"; failed=1 ;;
  esac
done
log "服务端日志里的 5xx / error 级：$(grep -cE '"level":(50|60)|"statusCode":5' "${work}/server.log" || true) 条"
if [[ ${failed} -ne 0 ]]; then log "有没过的；服务端日志最后 20 行："; tail -20 "${work}/server.log" | cut -c1-300; exit 1; fi
log "全部通过"
