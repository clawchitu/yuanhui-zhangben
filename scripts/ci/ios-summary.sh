#!/usr/bin/env bash
# iOS CI 度量：从 xcodebuild 的测试日志和各步骤的时间戳里，摘出「这一轮时间花在哪」，输出 Markdown（写进运行摘要）。
# 只读日志、只加输出，不决定跑什么，也不决定红绿（docs/ci-slim-plan.md 第四节第 1 步）。
#
# 用法（在仓库根下）：
#   scripts/ci/ios-summary.sh --log <xcodebuild.log> [--phases <文件>] [--mode full|select] [--now <秒>]
#   scripts/ci/ios-summary.sh --mark <阶段名>     往 $PHASES 追加一行「阶段名<TAB>现在」；写不进去也退出 0（度量不许影响红绿）
#   scripts/ci/ios-summary.sh --self-test
# --phases：每行「阶段名<TAB>开始时间（date +%s）」，按时间先后；一个阶段的时长 = 下一行的时间 − 这一行的时间，
#           最后一个阶段算到 --now（不给就是现在）。
# 输出：
#   各阶段耗时；xcodebuild test 里单元测试、界面测试各多少条、多少分钟；最慢 10 条用例；红的用例；先红后绿的用例；
#   整轮时长超过预算线（上限的 75%）时多一段警告，并打印一行 ::warning::（Actions 会显示成黄色提示）。
#   上限直接读 .github/workflows/ios.yml 里的 timeout-minutes，不另抄一份。
# 兼容 macOS 自带的 bash 3.2 和 awk。
set -euo pipefail
cd "$(dirname "$0")/../.."
SELF="$PWD/scripts/ci/$(basename "$0")"   # 自检要再调自己；$0 可能是相对路径，cd 之后就不对了
WORKFLOW=.github/workflows/ios.yml   # 自检时用 IOS_WORKFLOW 换成假的
UI_TARGET=YuanhuiZhangbenUITests
BUDGET_PCT=75

timeout_min() {
  local t w="${IOS_WORKFLOW:-$WORKFLOW}"
  t=$(sed -n 's/^[[:space:]]*timeout-minutes:[[:space:]]*\([0-9][0-9]*\).*$/\1/p' "$w" | head -1)
  [ -n "$t" ] || { echo "读不到 $w 里的 timeout-minutes" >&2; return 1; }
  echo "$t"
}

# 秒 → 「12.3」分钟
mins() { awk -v s="$1" 'BEGIN { printf "%.1f", s / 60 }'; }

# 日志 → 每条用例一行：目标<TAB>类<TAB>方法<TAB>结果<TAB>秒
# 行的样子：Test Case '-[YuanhuiZhangbenUITests.S15UITests testFoo]' passed (12.345 seconds).
cases() {
  awk '
    /Test Case .-\[[A-Za-z0-9_]+\.[A-Za-z0-9_]+ [A-Za-z0-9_]+\]. (passed|failed|skipped) \([0-9.]+ seconds\)/ {
      s = $0
      sub(/^.*Test Case .-\[/, "", s)
      id = s; sub(/\].*$/, "", id)              # 目标.类 方法
      rest = s; sub(/^[^\]]*\]. /, "", rest)     # passed (12.345 seconds).
      split(id, a, /[. ]/)
      split(rest, b, /[ (]+/)
      printf "%s\t%s\t%s\t%s\t%s\n", a[1], a[2], a[3], b[1], b[2]
    }' "$1"
}

summary() {
  local log="$1" phases="$2" mode="$3" now="$4"
  local limit budget tsv
  limit=$(timeout_min)
  budget=$((limit * BUDGET_PCT / 100))
  tsv=$(mktemp -t ios-summary)
  if [ -n "$log" ] && [ -f "$log" ]; then cases "$log" > "$tsv"; fi

  # macOS 自带的 bash 3.2 在 UTF-8 locale 下，变量名后面紧跟中文或全角符号时会把它的字节并进变量名，报 unbound variable：
  # 本文件里这种地方一律写成 ${变量}，也不用 ${mode:+（…）} 这种写法（自检两种 locale 都跑，会拦住）
  local title="### 这一轮时间花在哪"
  if [ -n "$mode" ]; then title="${title}（${mode}）"; fi
  echo "$title"
  echo

  # ---- 各阶段 ----
  local total=0 xcode=0
  if [ -n "$phases" ] && [ -s "$phases" ]; then
    echo "| 阶段 | 分钟 |"
    echo "|---|---|"
    local names=() starts=() n t i end d
    while IFS=$'\t' read -r n t; do
      [ -n "$n" ] && [[ "$t" =~ ^[0-9]+$ ]] || continue
      names+=("$n"); starts+=("$t")
    done < "$phases"
    for ((i = 0; i < ${#names[@]}; i++)); do
      if [ $((i + 1)) -lt ${#names[@]} ]; then end=${starts[$((i + 1))]}; else end=$now; fi
      d=$((end - starts[i])); [ $d -lt 0 ] && d=0
      echo "| ${names[$i]} | $(mins $d) |"
      [ "${names[$i]}" = "xcodebuild test" ] && xcode=$d
    done
    if [ ${#names[@]} -gt 0 ]; then
      total=$((now - starts[0])); [ $total -lt 0 ] && total=0
      echo "| **合计** | **$(mins $total)** |"
    fi
    echo
  else
    echo "（没有各阶段的时间记录）"
    echo
  fi

  # ---- xcodebuild test 里面 ----
  if [ -s "$tsv" ]; then
    echo "xcodebuild test 里面："
    echo
    echo "| 部分 | 实跑条数 | 分钟 | 跳过 | 红 |"
    echo "|---|---|---|---|---|"
    awk -F'\t' -v ui="$UI_TARGET" -v xcode="$xcode" '
      { k = ($1 == ui) ? "界面测试" : "单元测试（" $1 "）"
        if (!(k in seen)) { seen[k] = 1; order[++n] = k }
        id = $1 "." $2 "." $3
        if (!(id in last)) { ids[++m] = id; part[id] = k }
        last[id] = $4
        if ($4 != "skipped") { sec[k] += $5; all += $5 } }
      END {
        # 同一条用例出现多次（失败后重跑）：条数只算一条，红不红看最后一次，时间每次都算
        for (j = 1; j <= m; j++) { id = ids[j]; k = part[id]
          if (last[id] == "skipped") skip[k]++; else ran[k]++
          if (last[id] == "failed") bad[k]++ }
        for (i = 1; i <= n; i++) { k = order[i]
          printf "| %s | %d | %.1f | %d | %d |\n", k, ran[k], sec[k] / 60, skip[k], bad[k] }
        if (xcode > 0 && xcode >= all)
          printf "| 编译和其他（这一步的时长减去用例时长） | | %.1f | | |\n", (xcode - all) / 60
      }' "$tsv"
    echo
    echo "最慢的 10 条用例："
    echo
    echo "| 秒 | 用例 | 结果 |"
    echo "|---|---|---|"
    awk -F'\t' '$4 != "skipped" { printf "%s\t%s.%s\t%s\n", $5, $2, $3, $4 }' "$tsv" \
      | sort -t$'\t' -k1,1nr \
      | awk -F'\t' 'NR <= 10 { printf "| %.0f | `%s` | %s |\n", $1, $2, ($3 == "passed" ? "过" : "红") }'
    echo
    # 红的用例：最后一次结果是 failed 的
    local reds
    reds=$(awk -F'\t' '{ id = $1 "." $2 "." $3; show[id] = $2 "." $3; if (!(id in last)) ids[++m] = id; last[id] = $4; sec[id] = $5 }
      END { for (j = 1; j <= m; j++) if (last[ids[j]] == "failed") printf "- `%s`（%.0f 秒）\n", show[ids[j]], sec[ids[j]] }' "$tsv")
    if [ -n "$reds" ]; then
      echo "红的用例："
      echo
      echo "$reds"
      echo
    fi
    echo "上面的条数和时长只统计 XCTest 格式的用例（日志里的 Test Case 行），ShopCore 里 Swift Testing 写的用例不在表里；Release / Beta 检查里跑的用例不在这份日志里，算在各自的阶段时长里。"
    echo
  else
    echo "（日志里没有读到用例：还没跑到测试，或者编译就失败了）"
    echo
  fi

  # ---- 预算线 ----
  if [ $total -gt 0 ]; then
    local tm=$((total / 60)) left
    left=$((limit - tm))
    if [ $total -gt $((budget * 60)) ]; then   # 按秒判断：超过预算线一秒也算超（分钟数是向下取整的，只用来显示）
      echo "> ⚠️ **这一轮 $tm 分钟，超过预算线 $budget 分钟**（上限 $limit 分钟，还剩 $left 分钟）。先给测试减重，不要先调高上限（docs/ci-slim-plan.md）。"
      echo "::warning title=iOS CI 超过预算线::这一轮 $tm 分钟，预算线 $budget 分钟，上限 $limit 分钟，还剩 $left 分钟" >&2
    else
      echo "整轮 $tm 分钟（从「选测」一步算起，不含它之前拉代码的几秒）；预算线 $budget 分钟（上限 $limit 分钟的 ${BUDGET_PCT}%），离上限还有 $left 分钟。"
    fi
  fi
  # 先红后绿（XCTest 和 Swift Testing 的用例都认，和「偶发台账」一步用同一个脚本）：失败后当场重跑通过的（-retry-tests-on-failure）。这一轮算过，但每一条都要进偶发台账（后面「偶发台账」一步）
  local flaky
  flaky=$("$(dirname "$SELF")/ios-flaky.sh" --list "$log" 2>/dev/null | sed 's/^/- `/; s/$/`/') || flaky="- （ios-flaky.sh 没跑成，看后面「偶发台账」一步）"
  if [ -n "$log" ] && [ -f "$log" ] && [ -n "$flaky" ]; then
    echo "先红后绿的用例（第一次红，当场重跑后通过；算过，但要记偶发台账）："
    echo
    echo "$flaky"
    echo
  fi
  rm -f "$tsv"
}

# 记一个阶段的开始时间。任何情况下都退出 0：PHASES 没定义、文件写不进去，都只是少一行记录
mark() {
  [ -n "${PHASES:-}" ] || return 0
  { printf '%s\t%s\n' "$1" "$(date +%s)" >> "$PHASES"; } 2>/dev/null || true
  return 0
}

self_test() {
  local d fail=0 out i
  # 两种 locale 都跑一遍：runner 上没设 locale（C），本机终端是 UTF-8，bash 3.2 对多字节的处理两边不一样
  if [ -z "${IOS_SUMMARY_SELF_TEST_INNER:-}" ]; then
    local loc
    for loc in C en_US.UTF-8; do
      echo "度量脚本自检（LC_ALL=${loc}）："
      IOS_SUMMARY_SELF_TEST_INNER=1 LC_ALL=$loc "$BASH" "$SELF" --self-test || fail=1
    done
    [ $fail -eq 0 ] && echo "自检通过" || { echo "自检有错"; exit 1; }
    return 0
  fi
  d=$(mktemp -d -t ios-summary-test)
  # 真实日志的样子（run 47932541480 里摘的格式）；数字是编的，方便算
  cat > "$d/x.log" <<'EOF'
Test Suite 'All tests' started at 2026-12-07 15:07:17.123.
Test Case '-[YuanhuiZhangbenTests.MoneyTests testA]' started.
Test Case '-[YuanhuiZhangbenTests.MoneyTests testA]' passed (6.000 seconds).
Test Case '-[ShopCoreTests.RolesTests testB]' passed (12.000 seconds).
	 Executed 2 tests, with 0 failures (0 unexpected) in 18.000 (18.100) seconds
/path/ios/UITests/S15UITests.swift:10: error: -[YuanhuiZhangbenUITests.S15UITests testBad] : XCTAssertTrue failed
Test Case '-[YuanhuiZhangbenUITests.S15UITests testFamilyTraversalReachesEveryPage]' passed (540.000 seconds).
Test Case '-[YuanhuiZhangbenUITests.S15UITests testBad]' failed (60.000 seconds).
Test Case '-[YuanhuiZhangbenUITests.S16UITests testQuick]' passed (30.000 seconds).
Test Case '-[YuanhuiZhangbenUITests.S27LiveUITests testLive]' skipped (0.100 seconds).
EOF
  printf '准备\t1000\nxcodebuild test\t1060\nRelease 构建检查\t1960\n清理\t2200\n' > "$d/p.txt"
  printf 'jobs:\n  a:\n    timeout-minutes: 100  # x\n' > "$d/w100.yml"
  printf 'jobs:\n  a:\n    timeout-minutes: 40\n' > "$d/w40.yml"
  has() { # 描述 期望出现的一行（整行相等）
    grep -qxF -- "$2" <<<"$out" && echo "  [对] $1" || { echo "  [错] $1：没有这一行「$2」"; fail=1; }
  }
  hasnt() { grep -qF -- "$2" <<<"$out" && { echo "  [错] $1：不该出现「$2」"; fail=1; } || echo "  [对] $1"; }
  out=$(IOS_WORKFLOW="$d/w100.yml" summary "$d/x.log" "$d/p.txt" 全量 2260 2>"$d/err")
  has "标题带模式" "### 这一轮时间花在哪（全量）"
  has "准备 60 秒 = 1.0 分钟" "| 准备 | 1.0 |"
  has "xcodebuild test 900 秒 = 15.0 分钟" "| xcodebuild test | 15.0 |"
  has "最后一个阶段算到现在" "| 清理 | 1.0 |"
  has "合计 21 分钟" "| **合计** | **21.0** |"
  has "界面测试 3 条实跑、10.5 分钟、跳过 1、红 1" "| 界面测试 | 3 | 10.5 | 1 | 1 |"
  has "App 单元测试单独一行" "| 单元测试（YuanhuiZhangbenTests） | 1 | 0.1 | 0 | 0 |"
  has "ShopCore 单元测试单独一行" "| 单元测试（ShopCoreTests） | 1 | 0.2 | 0 | 0 |"
  has "编译和其他 = 900 − 648 秒 = 4.2 分钟" "| 编译和其他（这一步的时长减去用例时长） | | 4.2 | | |"
  has "最慢的排第一" "| 540 | \`S15UITests.testFamilyTraversalReachesEveryPage\` | 过 |"
  has "红的用例列出来" "- \`S15UITests.testBad\`（60 秒）"
  hasnt "跳过的不进最慢榜" "S27LiveUITests.testLive"
  has "没超预算时写余量" "整轮 21 分钟（从「选测」一步算起，不含它之前拉代码的几秒）；预算线 75 分钟（上限 100 分钟的 75%），离上限还有 79 分钟。"
  hasnt "没有先红后绿时不出这一段" "先红后绿的用例"
  [ -s "$d/err" ] && { echo "  [错] 没超预算却打印了警告"; fail=1; } || echo "  [对] 没超预算不打印警告"
  # 上限 40 分钟 → 预算线 30 分钟；把现在拨到 31 分钟后
  out=$(IOS_WORKFLOW="$d/w40.yml" summary "$d/x.log" "$d/p.txt" 全量 2860 2>"$d/err")
  grep -qF "超过预算线 30 分钟**（上限 40 分钟，还剩 9 分钟）" <<<"$out" && echo "  [对] 超预算时摘要里有警告" || { echo "  [错] 超预算时摘要里没有警告"; fail=1; }
  grep -q "^::warning " "$d/err" && echo "  [对] 超预算时打印 ::warning::" || { echo "  [错] 超预算时没有 ::warning::"; fail=1; }
  # 同一条用例先红后绿（失败后重跑）：算一条、不算红；最后一次还是红才算红
  cat > "$d/r.log" <<'EOF'
Test Case '-[YuanhuiZhangbenUITests.S16UITests testFlaky]' failed (10.000 seconds).
Test Case '-[YuanhuiZhangbenUITests.S16UITests testFlaky]' passed (20.000 seconds).
Test Case '-[YuanhuiZhangbenUITests.S16UITests testBroken]' failed (30.000 seconds).
Test Case '-[YuanhuiZhangbenUITests.S16UITests testBroken]' failed (30.000 seconds).
EOF
  out=$(IOS_WORKFLOW="$d/w100.yml" summary "$d/r.log" "" "" 0 2>/dev/null)
  has "重跑的用例只算一条，红看最后一次，时间都算" "| 界面测试 | 2 | 1.5 | 0 | 1 |"
  has "两次都红的列为红" "- \`S16UITests.testBroken\`（30 秒）"
  hasnt "先红后绿的不列为红" "- \`S16UITests.testFlaky\`（20 秒）"
  has "先红后绿的单独列一段（名字带测试目标，和台账里的一样）" "- \`YuanhuiZhangbenUITests.S16UITests.testFlaky\`"
  hasnt "两次都红的不算先红后绿" "- \`YuanhuiZhangbenUITests.S16UITests.testBroken\`"
  # Swift Testing 的用例先红后绿也要列出来（哪怕日志里一条 XCTest 用例都没有）
  printf '◇ Test planRejectExamples() started.\n◇ Test planRejectExamples() started (repetition 2).\n✔ Test planRejectExamples() passed after 0.001 seconds.\n' > "$d/st.log"
  out=$(IOS_WORKFLOW="$d/w100.yml" summary "$d/st.log" "" "" 0 2>/dev/null)
  has "Swift Testing 的用例先红后绿也列出来" "- \`SwiftTesting.planRejectExamples()\`"
  # 两个测试目标里同名的类和方法是两条用例：一条红一条绿，红的不能被当成先红后绿藏掉
  printf "Test Case '-[First.Same testX]' failed (7.000 seconds).\nTest Case '-[Second.Same testX]' passed (1.000 seconds).\n" > "$d/two.log"
  out=$(IOS_WORKFLOW="$d/w100.yml" summary "$d/two.log" "" "" 0 2>/dev/null)
  has "不同目标的同名用例：红的照列" "- \`Same.testX\`（7 秒）"
  hasnt "不同目标的同名用例：不算先红后绿" "先红后绿的用例"
  # 用例很多时（排序的输出超过管道缓冲）后面的段落不能丢
  for ((i = 0; i < 3000; i++)); do
    echo "Test Case '-[YuanhuiZhangbenUITests.S99UITests testSomethingWithARealisticLongName$i]' passed (1.000 seconds)."
  done > "$d/big.log"
  echo "Test Case '-[YuanhuiZhangbenUITests.S99UITests testRed]' failed (2.000 seconds)." >> "$d/big.log"
  out=$(IOS_WORKFLOW="$d/w40.yml" summary "$d/big.log" "$d/p.txt" 全量 2860 2>/dev/null) || { echo "  [错] 3000 条用例时脚本中途退出"; fail=1; }
  [ "$(grep -c '^| [0-9][0-9]* | `' <<<"$out")" = 10 ] && echo "  [对] 最慢榜正好 10 行" || { echo "  [错] 最慢榜不是 10 行"; fail=1; }
  [ "$(grep -m1 '^| [0-9][0-9]* | `' <<<"$out")" = '| 2 | `S99UITests.testRed` | 红 |' ] \
    && echo "  [对] 最慢榜第一行是最慢的那条（从大到小）" || { echo "  [错] 最慢榜第一行不是最慢的那条"; fail=1; }
  has "3000 条用例时红的用例还在" "- \`S99UITests.testRed\`（2 秒）"
  grep -qF "超过预算线 30 分钟" <<<"$out" && echo "  [对] 3000 条用例时超预算警告还在" || { echo "  [错] 3000 条用例时超预算警告丢了"; fail=1; }
  # 预算线的边界：正好等于预算线不算超，多一分钟才算（上限 40 → 预算线 30 分钟；阶段从 1000 秒开始）
  out=$(IOS_WORKFLOW="$d/w40.yml" summary "$d/x.log" "$d/p.txt" "" 2800 2>/dev/null)
  hasnt "整轮正好 30 分钟不警告" "超过预算线"
  out=$(IOS_WORKFLOW="$d/w40.yml" summary "$d/x.log" "$d/p.txt" "" 2801 2>"$d/err")
  grep -qF "这一轮 30 分钟，超过预算线 30 分钟" <<<"$out" && echo "  [对] 超过预算线 1 秒，摘要里警告" || { echo "  [错] 超过预算线 1 秒，摘要里没警告"; fail=1; }
  grep -q "^::warning " "$d/err" && echo "  [对] 超过预算线 1 秒，打印 ::warning::" || { echo "  [错] 超过预算线 1 秒，没有 ::warning::"; fail=1; }
  out=$(IOS_WORKFLOW="$d/w40.yml" summary "$d/x.log" "$d/p.txt" "" 2860 2>/dev/null)
  grep -qF "这一轮 31 分钟，超过预算线 30 分钟" <<<"$out" && echo "  [对] 整轮 31 分钟警告" || { echo "  [错] 整轮 31 分钟没警告"; fail=1; }
  # 走真的入口（带 set -euo pipefail，和工作流里一样），不只是在命令替换里调函数
  out=$(IOS_WORKFLOW="$d/w100.yml" "$BASH" "$SELF" --log "$d/x.log" --phases "$d/p.txt" --mode full --now 2260 2>/dev/null) \
    && grep -qxF "| **合计** | **21.0** |" <<<"$out" && grep -qxF "### 这一轮时间花在哪（全量）" <<<"$out" \
    && echo "  [对] 真的入口退出 0，输出完整" || { echo "  [错] 真的入口出错或输出不完整"; fail=1; }
  out=$("$BASH" "$SELF" --log "$d/none.log" --phases /dev/null --mode "" 2>/dev/null) && grep -qF "没有读到用例" <<<"$out" \
    && echo "  [对] 真的入口在没有日志、没有时间记录、模式为空时退出 0" || { echo "  [错] 真的入口在没有日志时出错"; fail=1; }
  # 没有日志、没有时间记录也不报错（编译失败、被取消的那几轮）
  out=$(IOS_WORKFLOW="$d/w100.yml" summary "$d/none.log" "$d/none.txt" "" 0 2>/dev/null) \
    && grep -qF "没有读到用例" <<<"$out" && echo "  [对] 没有日志时照常输出" || { echo "  [错] 没有日志时出错"; fail=1; }
  # 记时间：正常写一行；写不进去、PHASES 没定义都不报错（bash -e 下也不会让所在的步骤失败）
  ( set -e; PHASES="$d/m.txt"; mark "甲"; mark "乙" ) && [ "$(cut -f1 "$d/m.txt" | tr '\n' ' ')" = "甲 乙 " ] \
    && grep -qE "^甲	[0-9]+$" "$d/m.txt" && echo "  [对] --mark 追加一行「阶段名<TAB>时间」" || { echo "  [错] --mark 没有写对"; fail=1; }
  # 下面三条走真的入口看退出码（写成 ( set -e; mark … ) && … 不行：&& 左边 bash 不执行 -e，钉不住）
  PHASES=/dev/null/phase "$BASH" "$SELF" --mark "甲" 2>/dev/null && echo "  [对] --mark 写不进去时退出 0" || { echo "  [错] --mark 写不进去时报错了"; fail=1; }
  env -u PHASES "$BASH" "$SELF" --mark "甲" 2>/dev/null && echo "  [对] --mark 在 PHASES 没定义时退出 0" || { echo "  [错] --mark 在 PHASES 没定义时报错了"; fail=1; }
  mkdir "$d/dir"; PHASES="$d/dir" "$BASH" "$SELF" --mark "甲" 2>/dev/null && echo "  [对] --mark 在 PHASES 是目录时退出 0" || { echo "  [错] --mark 在 PHASES 是目录时报错了"; fail=1; }
  # 工作流里记时间只许用 --mark，并且每一处都带 || true（脚本本身缺了、没有执行权限也不拦原有步骤）
  local w=".github/workflows/ios.yml" nm
  nm=$(grep -c 'ios-summary\.sh --mark ' "$w" || true)
  [ "$nm" -ge 5 ] && ! grep 'ios-summary\.sh --mark ' "$w" | grep -qv '|| true$' \
    && echo "  [对] 工作流里 $nm 处 --mark 都带 || true" || { echo "  [错] 工作流里有 --mark 没带 || true（或少于 5 处）"; fail=1; }
  ! grep -q '>> *"\$PHASES"' "$w" && echo "  [对] 工作流里没有直接往 \$PHASES 写的命令" || { echo "  [错] 工作流里还有直接往 \$PHASES 写的命令"; fail=1; }
  # 上限读的是真的工作流文件
  local real; real=$(timeout_min) && [ "$real" -ge 30 ] && echo "  [对] 读到 $WORKFLOW 的上限 $real 分钟" || { echo "  [错] 读不到 $WORKFLOW 的上限"; fail=1; }
  rm -rf "$d"
  [ $fail -eq 0 ] || exit 1
}

log="" phases="" mode="" now=""
case "${1:-}" in
  --self-test) self_test; exit 0 ;;
  --mark) mark "${2:-}"; exit 0 ;;
  "") sed -n '2,15p' "$0" >&2; exit 2 ;;
esac
while [ $# -gt 0 ]; do
  case "$1" in
    --log) log="${2:?}"; shift 2 ;;
    --phases) phases="${2:?}"; shift 2 ;;
    --mode) mode="${2:-}"; shift 2 ;;
    --now) now="${2:?}"; shift 2 ;;
    *) sed -n '2,15p' "$0" >&2; exit 2 ;;
  esac
done
[ -n "$now" ] || now=$(date +%s)
case "$mode" in full) mode=全量 ;; select) mode=选测 ;; esac
summary "$log" "$phases" "$mode" "$now"
