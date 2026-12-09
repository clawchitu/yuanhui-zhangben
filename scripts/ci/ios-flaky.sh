#!/usr/bin/env bash
# iOS CI 偶发台账：xcodebuild test 开了「失败的用例当场重跑一次」（-retry-tests-on-failure -test-iterations 2）之后，
# 每一条「先红后绿」的用例都要留下记录，不许白重试（docs/ci-slim-plan.md 3.3，REVIEW.md 第 12 节）。
# 只读日志、只加输出和台账评论，不决定跑什么，也不决定红绿。
#
# 用法（在仓库根下）：
#   scripts/ci/ios-flaky.sh --list <xcodebuild.log>
#       这一轮先红后绿的用例，一行一个「目标.类.方法」（同一条用例先 failed、最后一次是 passed）。
#       Swift Testing 的用例（日志行里没有目标和 Suite）记成「SwiftTesting.函数名()」；重跑过但名字认不出来的记成「SwiftTesting.unrecognized」。
#       测试进程崩溃的用例 xcodebuild 不重跑，那一轮直接是红（实测 run 48066260448），不会出现在这里。
#   scripts/ci/ios-flaky.sh --record --log <xcodebuild.log> --issue <台账 issue 号> --run-url <这一轮的链接> [--where <说明>] [--now <秒>]
#       对每条先红后绿的用例：往台账 issue 追加一条评论（用例名、运行链接、时间），并数它 7 天内上了几次台账。
#       标准输出是一段 Markdown（写进运行摘要）。7 天内第 2 次起：摘要里写明必须登记，并打印一行 ::warning::。
#       同一轮（同一个链接）同一条用例已经记过就不重复记。连不上 GitHub、评论发不出去：摘要里照实写「没记上」，退出码仍是 0。
#   scripts/ci/ios-flaky.sh --self-test
# 台账评论里用一行看不见的标记 <!-- flaky:目标.类.方法 --> 来认用例，数次数只认这个标记。
# 兼容 macOS 自带的 bash 3.2。变量后面紧跟中文时一律写成 ${变量}（bash 3.2 在 UTF-8 locale 下的毛病）。
set -euo pipefail
CALLER_PWD=$PWD
cd "$(dirname "$0")/../.."
SELF="$PWD/scripts/ci/$(basename "$0")"
WINDOW_DAYS=7
LIMIT=2          # 7 天内上台账这么多次就必须登记
GH_TIMEOUT=${IOS_FLAKY_GH_TIMEOUT:-40}   # 每次调 gh 最多等这么多秒：卡住了也要来得及在摘要里写「没记上」（步骤自己的超时会把整步砍掉）
# 调用方给的相对路径按它当时所在的目录算（脚本已经 cd 到仓库根）
abspath() { case "$1" in /*|"") echo "$1" ;; *) echo "${CALLER_PWD}/$1" ;; esac; }
# 带超时的 gh（macOS 没有 timeout 命令）
ghx() { perl -e 'alarm shift; exec @ARGV or exit 127' "$GH_TIMEOUT" gh "$@"; }
QUARANTINE=docs/flaky-quarantine.md

# 日志 → 先红后绿的用例。行的样子：Test Case '-[目标.类 方法]' failed (1.234 seconds).
flaky_list() {
  [ -f "$1" ] || return 0
  awk '
    /Test Case .-\[[A-Za-z0-9_]+\.[A-Za-z0-9_]+ [A-Za-z0-9_]+\]. (passed|failed) \([0-9.]+ seconds\)/ {
      s = $0
      sub(/^.*Test Case .-\[/, "", s)
      id = s; sub(/\].*$/, "", id)
      rest = s; sub(/^[^\]]*\]. /, "", rest)
      split(id, a, /[. ]/); split(rest, b, /[ (]+/)
      k = a[1] "." a[2] "." a[3]   # 身份带上测试目标：不同目标里同名的类和方法是两条用例
      if (!(k in last)) order[++n] = k
      last[k] = b[1]
      if (b[1] == "failed") red[k]++
    }
    # Swift Testing 的用例（ShopCoreTests 里有）在同一份日志里是另一种行，行里没有目标和 Suite 的名字（实测 Xcode 27.1，run 48066260448）：
    #   ◇ Test probeFirstRedThenGreen() started.
    #   ✘ Test probeFirstRedThenGreen() recorded an issue at X.swift:10:21: Issue recorded
    #   ◇ Test probeFirstRedThenGreen() started (repetition 2).
    #   ✔ Test probeFirstRedThenGreen() passed after 0.001 seconds.
    # 第一次红没有单独的「failed」行，所以认「started (repetition N)」：重跑过、最后一次是 passed = 先红后绿。名字记成 SwiftTesting.函数名()。
    / Test [A-Za-z_][A-Za-z0-9_]*\([A-Za-z0-9_:]*\) (started \(repetition [0-9]+\)\.|passed after |failed after )/ {
      s = $0
      sub(/^.* Test /, "", s)
      nm = s; sub(/\).*$/, ")", nm)
      k = "SwiftTesting." nm
      if (!(k in last)) { order[++n] = k; last[k] = "" }
      if (s ~ /\) started \(repetition /) red[k]++
      else if (s ~ /\) passed after /) last[k] = "passed"
      else last[k] = "failed"
      next
    }
    # 重跑过、但名字认不出来的（比如用了显示名的 @Test("…")）：不许无声放过，记成一条固定的名字，让人去看日志
    / started \(repetition [0-9]+\)\./ { if (!("SwiftTesting.unrecognized" in last)) order[++n] = "SwiftTesting.unrecognized"; last["SwiftTesting.unrecognized"] = "passed"; red["SwiftTesting.unrecognized"]++ }
    END { for (i = 1; i <= n; i++) { k = order[i]; if (red[k] > 0 && last[k] == "passed") print k } }' "$1"
}

# 秒 → 2026-12-08T01:02:03Z（macOS 的 date 用 -r，GNU 的用 -d @）
iso() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

record() {
  local log="$1" issue="$2" url="$3" where="$4" now="$5" repo="${GITHUB_REPOSITORY:-clawchitu/yuanhui-zhangben}"
  local list t since comments prior dup n body bad=0
  if [ ! -s "$log" ]; then
    echo "> ⚠️ 没读到这一轮的测试日志（\`${log##*/}\` 不存在或是空的），**没法核对有没有先红后绿的用例**。测试一步没跑到的话属正常；跑了却没有日志，请人工看一眼。"
    return 0
  fi
  list=$(flaky_list "$log")
  if [ -z "$list" ]; then
    echo "这一轮没有靠重跑才通过的用例。"
    return 0
  fi
  echo "### 先红后绿的用例（第一次红，当场重跑一次后通过）"
  echo
  echo "每一次都记进偶发台账 #${issue}。同一条用例 ${WINDOW_DAYS} 天内上台账 ${LIMIT} 次：必须在 \`${QUARANTINE}\` 登记，3 个工作日内修好或删掉。"
  echo
  echo "下面每条用例后面都应该写着记账结果。哪一条后面没有，就是这一步中途被打断（比如超时）了，**那一条没记上台账**，请人工补记到 #${issue}。"
  echo
  [[ "$issue" =~ ^[0-9]+$ ]] || { echo "> ⚠️ 没有配置台账 issue 号，下面这些**没记上台账**："; echo; printf '%s\n' "$list" | sed 's/^/- `/; s/$/`/'; return 0; }
  since=$(iso $((now - WINDOW_DAYS * 86400))) || since=""
  # 窗口里所有台账评论：一行「时间<TAB>正文压成一行」。取不到就不知道次数，也没法防重复，但评论照发
  if [ -n "$since" ] && comments=$(ghx api --paginate "repos/$repo/issues/$issue/comments?since=$since&per_page=100" \
       --jq '.[] | [.created_at, (.body | gsub("[\\n\\r\\t]"; " "))] | @tsv' 2>/dev/null); then :; else comments=ERR; fi
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    if [ "$comments" = ERR ]; then
      prior="?"; dup=0
    else
      # since 按「最后修改时间」筛，这里再按「创建时间」卡一遍窗口
      prior=$(printf '%s\n' "$comments" | awk -F'\t' -v m="<!-- flaky:$t -->" -v s="$since" 'index($2, m) && $1 >= s { c++ } END { print c + 0 }')
      dup=$(printf '%s\n' "$comments" | awk -F'\t' -v m="<!-- flaky:$t -->" -v u="$url" 'index($2, m) && index($2, "(" u ")") { c++ } END { print c + 0 }')
    fi
    if [ "$dup" != 0 ]; then
      n=$prior
      echo "- \`${t}\`：这一轮已经记过台账（${WINDOW_DAYS} 天内第 ${n} 次）"
    else
      body=$(printf '<!-- flaky:%s -->\n先红后绿：`%s`\n\n- 运行：[%s](%s)\n- 触发：%s\n- 时间：%s\n' "$t" "$t" "${url##*/actions/}" "$url" "${where:-（没写）}" "$(iso "$now")")
      if ghx api -X POST "repos/$repo/issues/$issue/comments" -f body="$body" >/dev/null 2>&1; then
        if [ "$prior" = "?" ]; then n="?"; echo "- \`${t}\`：已记台账（读不到台账里以前的记录，不知道是 ${WINDOW_DAYS} 天内第几次，**请人工看一眼 #${issue}**）"
        else n=$((prior + 1)); echo "- \`${t}\`：已记台账，${WINDOW_DAYS} 天内第 ${n} 次"; fi
      else
        n="?"; bad=1
        echo "- \`${t}\`：**没记上台账**（评论发不出去），请人工补记到 #${issue}"
      fi
    fi
    if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge $LIMIT ]; then
      echo "  - ⚠️ **${WINDOW_DAYS} 天内已经 ${n} 次：必须在 \`${QUARANTINE}\` 登记，3 个工作日内修好或删掉。**"
      echo "::warning title=偶发用例要登记::${t} ${WINDOW_DAYS} 天内靠重跑通过 ${n} 次，必须在 ${QUARANTINE} 登记，3 个工作日内修好或删掉" >&2
    fi
  done <<<"$list"
  [ $bad -eq 0 ] || echo "::warning title=偶发台账没记上::有先红后绿的用例没能记进台账 #${issue}，请人工补记" >&2
  return 0
}

self_test() {
  local fail=0
  if [ -z "${IOS_FLAKY_SELF_TEST_INNER:-}" ]; then
    local loc
    for loc in C en_US.UTF-8; do
      echo "偶发台账脚本自检（LC_ALL=${loc}）："
      IOS_FLAKY_SELF_TEST_INNER=1 LC_ALL=$loc "$BASH" "$SELF" --self-test || fail=1
    done
    [ $fail -eq 0 ] && echo "自检通过" || { echo "自检有错"; exit 1; }
    return 0
  fi
  ok() { echo "  [对] $1"; }
  no() { echo "  [错] $1"; fail=1; }
  local d; d=$(mktemp -d -t ios-flaky)
  # ---- 从日志里认先红后绿 ----
  cat > "$d/log" <<'LOG'
Test Case '-[YuanhuiZhangbenUITests.S15UITests testA]' started (Iteration 1 of 2).
Test Case '-[YuanhuiZhangbenUITests.S15UITests testA]' passed (1.000 seconds).
Test Case '-[YuanhuiZhangbenUITests.S23bUITests testWrongOldPasswordAndRateLimit]' failed (30.000 seconds).
Test Case '-[YuanhuiZhangbenUITests.S23bUITests testWrongOldPasswordAndRateLimit]' started (Iteration 2 of 2).
Test Case '-[YuanhuiZhangbenUITests.S23bUITests testWrongOldPasswordAndRateLimit]' passed (28.000 seconds).
Test Case '-[YuanhuiZhangbenUITests.S16UITests testReallyBroken]' failed (5.000 seconds).
Test Case '-[YuanhuiZhangbenUITests.S16UITests testReallyBroken]' failed (5.000 seconds).
Test Case '-[YuanhuiZhangbenTests.MoneyTests testRound]' failed (0.010 seconds).
Test Case '-[YuanhuiZhangbenTests.MoneyTests testRound]' passed (0.010 seconds).
Test Case '-[YuanhuiZhangbenUITests.S20UITests testSkipped]' skipped (0.000 seconds).
    t =    12.3s Test Case '-[YuanhuiZhangbenUITests.S15UITests testNoise]' 不是结果行
LOG
  local got; got=$(flaky_list "$d/log" | tr '\n' ' ')
  [ "$got" = "YuanhuiZhangbenUITests.S23bUITests.testWrongOldPasswordAndRateLimit YuanhuiZhangbenTests.MoneyTests.testRound " ] && ok "先红后绿的认出来；一直过的、两次都红的、跳过的不算" || no "认先红后绿得到「${got}」"
  printf "Test Case '-[T.C testX]' passed (1.0 seconds).\nTest Case '-[T.C testX]' failed (1.0 seconds).\n" > "$d/log2"
  [ -z "$(flaky_list "$d/log2")" ] && ok "先绿后红（最后一次是红）不算偶发通过" || no "先绿后红被当成了先红后绿"
  [ -z "$(flaky_list "$d/none")" ] && ok "日志不存在 → 空" || no "日志不存在时有输出"
  printf "Test Case '-[First.Same testX]' failed (1.0 seconds).\nTest Case '-[Second.Same testX]' passed (1.0 seconds).\n" > "$d/log4"
  [ -z "$(flaky_list "$d/log4")" ] && ok "两个测试目标里同名的类和方法是两条用例：一条红、一条绿，不算先红后绿" || no "不同目标的同名用例被并成了一条"
  printf "Test Case '-[First.Same testX]' failed (1.0 seconds).\nTest Case '-[Second.Same testX]' passed (1.0 seconds).\nTest Case '-[First.Same testX]' passed (1.0 seconds).\n" > "$d/log5"
  [ "$(flaky_list "$d/log5")" = "First.Same.testX" ] && ok "先红后绿的名字带测试目标" || no "带目标的名字不对：$(flaky_list "$d/log5")"

  # Swift Testing 的行（照 run 48066260448 的真实日志抄的，第二行开头带一个零宽字符）
  cat > "$d/st.log" <<'LOG'
◇ Suite FlakyProbeSuite started.
◇ Test probeFirstRedThenGreen() started.
✘ Test probeFirstRedThenGreen() recorded an issue at FlakyProbeSwiftTestingTests.swift:10:21: Issue recorded
↳ 探针：第一次故意失败，重跑应通过
◇ Test probeFirstRedThenGreen() started (repetition 2).
✔ Test probeFirstRedThenGreen() passed after 0.001 seconds.
✔ Suite FlakyProbeSuite passed after 0.001 seconds.
◇ Test listDecodes() started.
​✔ Test listDecodes() passed after 0.005 seconds.
◇ Test case passing 1 argument status → 301 to redirectIsNotFollowed(status:) started.
◇ Test redirectIsNotFollowed(status:) started.
✘ Test redirectIsNotFollowed(status:) recorded an issue with 1 argument status → 301 at X.swift:3:5: Expectation failed
◇ Test redirectIsNotFollowed(status:) started (repetition 2).
✔ Test redirectIsNotFollowed(status:) passed after 0.004 seconds.
◇ Test alwaysRed() started.
✘ Test alwaysRed() recorded an issue at X.swift:9:5: Expectation failed
◇ Test alwaysRed() started (repetition 2).
✘ Test alwaysRed() failed after 0.002 seconds with 1 issue.
LOG
  got=$(flaky_list "$d/st.log" | tr '\n' ' ')
  [ "$got" = "SwiftTesting.probeFirstRedThenGreen() SwiftTesting.redirectIsNotFollowed(status:) " ] && ok "Swift Testing 的用例：重跑后通过的认出来（带参数的也认）；一次就过的、重跑还红的不算" || no "Swift Testing 的先红后绿得到「${got}」"
  printf '◇ Test "显示名" started.\n◇ Test "显示名" started (repetition 2).\n✔ Test "显示名" passed after 0.001 seconds.\n' > "$d/st2.log"
  [ "$(flaky_list "$d/st2.log")" = "SwiftTesting.unrecognized" ] && ok "重跑过但名字认不出来的：记成 SwiftTesting.unrecognized，不无声放过" || no "名字认不出来的重跑被漏掉了：$(flaky_list "$d/st2.log")"
  cat "$d/log" "$d/st.log" > "$d/mix.log"
  [ "$(flaky_list "$d/mix.log" | wc -l | tr -d ' ')" = 4 ] && ok "两种格式混在一份日志里：各认各的" || no "混合日志认出 $(flaky_list "$d/mix.log" | wc -l) 条"
  # 崩溃：xcodebuild 不重跑崩溃的用例，日志里没有它的 failed / passed 行（照 run 48066260448 抄的），那一轮是红，这里不该认出什么
  cat > "$d/crash.log" <<'LOG'
Test Case '-[YuanhuiZhangbenTests.FlakyProbeCrashTests testProbeCrashThenGreen]' started (Iteration 1 of 2).
YuanhuiZhangbenTests/FlakyProbeCrashTests.swift:9: Fatal error: x
Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.
Test Suite 'FlakyProbeCrashTests' started at 2026-12-08 05:06:53.206.
Test Suite 'FlakyProbeCrashTests' passed at 2026-12-08 05:06:53.206.
** TEST FAILED **
LOG
  [ -z "$(flaky_list "$d/crash.log")" ] && ok "测试进程崩溃（xcodebuild 不重跑，整轮是红）：不认成先红后绿" || no "崩溃被认成了先红后绿"

  # ---- 记台账：假 gh ----
  mkdir -p "$d/bin"
  cat > "$d/bin/gh" <<'FAKE'
#!/usr/bin/env bash
# 假 gh：只认 api。GET 评论列表回 FAKE_COMMENTS（已经是 --jq 之后的样子：时间<TAB>正文）；POST 记到 FAKE_POSTS
[ "$1" = api ] || exit 2
shift; method=GET; path=""; body=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    -f) body="${2#body=}"; shift 2 ;;
    --jq) shift 2 ;;
    --paginate) shift ;;
    *) path="$1"; shift ;;
  esac
done
echo "$method $path" >> "$FAKE_LOG"
if [ "$method" = POST ]; then
  [ "${FAKE_FAIL:-}" = post ] && { echo "HTTP 403" >&2; exit 1; }
  [ "${FAKE_FAIL:-}" = hang ] && exec sleep 30
  printf '%s\n=====\n' "$body" >> "$FAKE_POSTS"; exit 0
fi
[ "${FAKE_FAIL:-}" = hang ] && exec sleep 30
[ "${FAKE_FAIL:-}" = list ] && { echo "HTTP 500" >&2; exit 1; }
printf '%s' "${FAKE_COMMENTS:-}"
FAKE
  chmod +x "$d/bin/gh"
  export FAKE_LOG="$d/gh.log" FAKE_POSTS="$d/posts"
  local now=1796700000 url=https://github.com/o/r/actions/runs/9/attempts/1 out
  rec() { : > "$FAKE_LOG"; : > "$FAKE_POSTS"; PATH="$d/bin:$PATH" GITHUB_REPOSITORY=o/r record "${1:-$d/log}" "${2-7}" "$url" "pull_request feat/x" "$now" 2>"$d/err"; }
  has() { grep -qF -- "$2" <<<"$out" && ok "$1" || no "$1：输出里没有「$2」"; }
  export FAKE_COMMENTS=""
  out=$(rec)
  has "台账是空的：记一条，写明第 1 次" '`YuanhuiZhangbenUITests.S23bUITests.testWrongOldPasswordAndRateLimit`：已记台账，7 天内第 1 次'
  [ "$(grep -c '^POST repos/o/r/issues/7/comments$' "$FAKE_LOG")" = 2 ] && ok "两条先红后绿各发一条评论" || no "发评论的次数不对：$(tr '\n' ';' < "$FAKE_LOG")"
  grep -qxF "GET repos/o/r/issues/7/comments?since=$(iso $((now - 7 * 86400)))&per_page=100" "$FAKE_LOG" && ok "只查 7 天窗口里的台账评论" || no "查评论的路径不对：$(head -1 "$FAKE_LOG")"
  grep -qxF '<!-- flaky:YuanhuiZhangbenUITests.S23bUITests.testWrongOldPasswordAndRateLimit -->' "$FAKE_POSTS" && grep -qF "]($url)" "$FAKE_POSTS" && grep -qF "触发：pull_request feat/x" "$FAKE_POSTS" \
    && ok "评论里有标记、运行链接、触发来源" || no "评论内容不对"
  grep -q "testReallyBroken\|testA\b" "$FAKE_POSTS" && no "两次都红的或一直过的用例被记进了台账" || ok "两次都红的、一直过的不进台账"
  grep -q "^::warning" "$d/err" && no "第 1 次就打了警告" || ok "第 1 次不警告"
  FAKE_COMMENTS="$(iso $((now - 3 * 86400)))"$'\t''<!-- flaky:YuanhuiZhangbenUITests.S23bUITests.testWrongOldPasswordAndRateLimit --> 先红后绿 (https://github.com/o/r/actions/runs/5/attempts/1)'$'\n'
  out=$(rec)
  has "3 天前记过一次：这次是第 2 次" '`YuanhuiZhangbenUITests.S23bUITests.testWrongOldPasswordAndRateLimit`：已记台账，7 天内第 2 次'
  has "第 2 次：摘要里写明必须登记" "7 天内已经 2 次：必须在 \`docs/flaky-quarantine.md\` 登记，3 个工作日内修好或删掉。"
  grep -q "^::warning title=偶发用例要登记::YuanhuiZhangbenUITests.S23bUITests.testWrongOldPasswordAndRateLimit " "$d/err" && ok "第 2 次：打印 ::warning::" || no "第 2 次没有 ::warning::"
  has "别的用例各数各的" '`YuanhuiZhangbenTests.MoneyTests.testRound`：已记台账，7 天内第 1 次'
  FAKE_COMMENTS="$(iso $((now - 8 * 86400)))"$'\t''<!-- flaky:YuanhuiZhangbenUITests.S23bUITests.testWrongOldPasswordAndRateLimit --> x'$'\n'
  out=$(rec)
  has "8 天前的记录不算（哪怕接口把它返回了）" '`YuanhuiZhangbenUITests.S23bUITests.testWrongOldPasswordAndRateLimit`：已记台账，7 天内第 1 次'
  FAKE_COMMENTS="$(iso $((now - 60)))"$'\t'"<!-- flaky:YuanhuiZhangbenUITests.S23bUITests.testWrongOldPasswordAndRateLimit --> 运行：[runs/9/attempts/1]($url)"$'\n'
  out=$(rec)
  has "同一轮已经记过：不重复记" '`YuanhuiZhangbenUITests.S23bUITests.testWrongOldPasswordAndRateLimit`：这一轮已经记过台账（7 天内第 1 次）'
  [ "$(grep -c '^POST ' "$FAKE_LOG")" = 1 ] && ok "同一轮已经记过的那条不再发评论" || no "重复发了评论"
  FAKE_COMMENTS="$(iso $((now - 60)))"$'\t''<!-- flaky:YuanhuiZhangbenUITests.S23bUITests.testWrongOldPasswordAndRateLimitX --> x'$'\n'
  out=$(rec)
  has "名字只是前缀相同的别的用例不算" '`YuanhuiZhangbenUITests.S23bUITests.testWrongOldPasswordAndRateLimit`：已记台账，7 天内第 1 次'
  FAKE_COMMENTS=""
  out=$(FAKE_FAIL=post rec); local rc=$?
  has "评论发不出去：摘要里照实写没记上" '**没记上台账**（评论发不出去）'
  [ $rc -eq 0 ] && grep -q "^::warning title=偶发台账没记上::" "$d/err" && ok "评论发不出去：退出码 0，打印 ::warning::" || no "评论发不出去时退出码或警告不对"
  out=$(FAKE_FAIL=list rec)
  has "读不到以前的记录：评论照发，写明要人工看" '读不到台账里以前的记录'
  [ "$(grep -c '^POST ' "$FAKE_LOG")" = 2 ] && ok "读不到以前的记录时评论照发" || no "读不到以前的记录时没发评论"
  local t0=$SECONDS
  out=$(GH_TIMEOUT=1 FAKE_FAIL=hang rec); rc=$?
  has "gh 卡住不返回：到时间就放弃，摘要里照实写没记上" '**没记上台账**（评论发不出去）'
  [ $rc -eq 0 ] && [ $((SECONDS - t0)) -lt 20 ] && ok "gh 卡住时不会一直等（每次调用有超时），退出码 0" || no "gh 卡住时等了 $((SECONDS - t0)) 秒，退出码 ${rc}"
  out=$(cd "$d" && "$BASH" "$SELF" --list log | tr '\n' ' ')   # 走脚本的真实入口
  [ "$out" = "YuanhuiZhangbenUITests.S23bUITests.testWrongOldPasswordAndRateLimit YuanhuiZhangbenTests.MoneyTests.testRound " ] && ok "相对路径按调用时所在的目录找日志" || no "相对路径没找到日志：${out}"
  out=$(rec "$d/log" "")
  has "没配台账 issue 号：摘要里写明没记上，用例照列" '没有配置台账 issue 号'
  has "没配台账 issue 号：用例照列" '- `YuanhuiZhangbenTests.MoneyTests.testRound`'
  [ ! -s "$FAKE_LOG" ] && ok "没配台账 issue 号时不调 gh" || no "没配 issue 号还调了 gh"
  printf "Test Case '-[T.C testX]' passed (1.0 seconds).\n" > "$d/log3"
  out=$(rec "$d/log3")
  has "没有先红后绿：一句话" "这一轮没有靠重跑才通过的用例。"
  [ ! -s "$FAKE_LOG" ] && ok "没有先红后绿时不调 gh" || no "没有先红后绿还调了 gh"
  out=$(rec "$d/none")
  has "日志不存在：照实写没法核对" '没法核对有没有先红后绿的用例'
  grep -qF "这一轮没有靠重跑才通过的用例" <<<"$out" && no "日志不存在却说没有偶发" || ok "日志不存在时不说「没有偶发」"
  [ ! -s "$FAKE_LOG" ] && ok "日志不存在时不调 gh" || no "日志不存在还调了 gh"
  out=$(rec)
  has "先写明：哪条后面没有结果就是没记上（这一步被超时打断时摘要里也看得出来）" '那一条没记上台账'
  [ "$(grep -n '那一条没记上台账' <<<"$out" | cut -d: -f1)" -lt "$(grep -n '已记台账' <<<"$out" | awk -F: 'NR==1{print $1}')" ] && ok "这句话写在调 gh 之前" || no "提示写在了记账结果后面"
  rm -rf "$d"

  # ---- 工作流里的接法 ----
  local w=.github/workflows/ios.yml s
  step() { awk -v n="$1" '$0 ~ "^      - name: " n { on = 1; print; next } on && /^      - name: / { exit } on' "$w"; }
  s=$(step "xcodebuild test")
  # 不只看文本：把这一步的脚本原样拿出来，用假的 xcodebuild 真跑一遍，看它实际收到的参数和这一步的退出码
  local x; x=$(mktemp -d -t ios-flaky-x); mkdir -p "$x/bin" "$x/ios"
  awk 'on { print } /^        run: \|$/ { on = 1 }' <<<"$s" | sed -e 's/^          //' \
    -e 's/\${{ steps\.pick\.outputs\.mode }}/select/g' -e "s|\\\${{ steps\\.pick\\.outputs\\.list }}|$x/list|g" -e 's/\${{[^}]*}}/x/g' > "$x/run.sh"
  printf 'YuanhuiZhangbenUITests/S15UITests\n' > "$x/list"
  cat > "$x/bin/xcodebuild" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$FAKE_ARGS"; echo "---" >> "$FAKE_ARGS"
echo "Test Case '-[T.C testX]' ${FAKE_RESULT:-passed} (1.0 seconds)."
[ "${FAKE_RESULT:-passed}" = passed ] && echo "** TEST SUCCEEDED **" || { echo "** TEST FAILED **"; exit 65; }
FAKE
  chmod +x "$x/bin/xcodebuild"
  runstep() { ( cd "$x/ios" && : > "$x/args" && FAKE_ARGS="$x/args" FAKE_RESULT="$1" RUNNER_TEMP="$x" DERIVED="$x/dd" PATH="$x/bin:$PATH" "$BASH" -e "$x/run.sh" >/dev/null 2>&1 ); }
  local rc=0; runstep passed || rc=$?
  local got; got=$(tr '\n' ' ' < "$x/args")
  [ $rc -eq 0 ] && [ "$(grep -c '^---$' "$x/args")" = 1 ] && ok "把「xcodebuild test」一步的脚本真跑一遍（假 xcodebuild）：调了一次，测试过了这一步是绿" || no "真跑「xcodebuild test」一步：退出码 ${rc}，调用次数不对"
  case " $got" in " test "*" -retry-tests-on-failure -test-iterations 2 "*) ok "xcodebuild 实际收到「-retry-tests-on-failure -test-iterations 2」（失败的用例只重跑一次）" ;; *) no "xcodebuild 实际收到的参数里没有「-retry-tests-on-failure -test-iterations 2」：${got}" ;; esac
  [ "$(grep -cE -- '^(-test-iterations|-retry-tests-on-failure)$' "$x/args")" = 2 ] && [ "$(grep -cE -- '^(-run-tests-until-failure|-test-repetition.*)$' "$x/args")" = 0 ] && ok "实际收到的重跑参数只有这一组" || no "xcodebuild 实际收到了别的重跑参数：${got}"
  grep -qxF -- '-only-testing:YuanhuiZhangbenUITests/S15UITests' "$x/args" && ok "选测的参数照旧传给 xcodebuild" || no "选测的参数没传到 xcodebuild：${got}"
  rc=0; runstep failed || rc=$?
  [ $rc -ne 0 ] && ok "真跑一遍：测试最后是红（两次都红），这一步是红" || no "测试红了这一步却是绿"
  [ "$(grep -c '^---$' "$x/args")" = 1 ] && ok "测试红了也只调一次 xcodebuild（没有把整步包进循环里反复跑）" || no "测试红了之后 xcodebuild 被调了 $(grep -c '^---$' "$x/args") 次"
  rm -rf "$x"
  [ "$(grep -v '^[[:space:]]*#' "$w" | grep -c -- '-test-iterations\|-retry-tests\|-run-tests-until-failure\|-test-repetition')" = 1 ] && ok "工作流里只有这一处重跑参数" || no "工作流里别处还有重跑参数"
  grep -qxF '          grep -q "\*\* TEST SUCCEEDED \*\*" "$RUNNER_TEMP/xcodebuild.log"' <<<"$s" && ok "判红绿的那一行还在（两次都红仍然是红）" || no "xcodebuild test 判红绿的那一行变了"
  [ "$(awk '/^        (if|continue-on-error):/' <<<"$s")" = "        if: \${{ !(steps.fp.outcome == 'success' && steps.fp.outputs.skip == 'true') }}" ] && ok "「xcodebuild test」一步只有「同一份输入测过就跳过」这一个 if，没有 continue-on-error" || no "「xcodebuild test」一步的 if 变了，或被加了 continue-on-error"
  s=$(step "偶发台账")
  [ -n "$s" ] && grep -qxF '        if: always()' <<<"$s" && grep -qxF '        continue-on-error: true' <<<"$s" && grep -qE '^        timeout-minutes: [0-9]+$' <<<"$s" \
    && ok "「偶发台账」一步：总是跑、出错不影响红绿、有超时" || no "「偶发台账」一步缺 always() / continue-on-error / 超时"
  grep -qF 'scripts/ci/ios-flaky.sh --record --log "$RUNNER_TEMP/xcodebuild.log" --issue "$FLAKY_ISSUE"' <<<"$s" && ok "「偶发台账」一步用这一轮的测试日志记台账" || no "「偶发台账」一步调脚本的写法变了"
  grep -qE '^          FLAKY_ISSUE: [0-9]+' <<<"$s" && ok "工作流里配了台账 issue 号" || no "工作流里没有配台账 issue 号"
  grep -qE '^  issues: write' "$w" && ok "工作流有写 issue 评论的权限" || no "工作流没有 issues: write"
  grep -qE '^ +scripts/ci/ios-flaky\.sh --self-test$' "$w" && ok "工作流里跑着本自检" || no "工作流里没有跑 scripts/ci/ios-flaky.sh --self-test"
  [ "$(grep -v '^[[:space:]]*#' ios/scripts/release-check.sh | grep -cE -- '-test-iterations|-retry-tests|-run-tests-until-failure|-test-repetition')" = 0 ] && ok "Release / Beta 检查（release-check.sh）没有重跑参数：那里红一次就是红" || no "ios/scripts/release-check.sh 里出现了重跑参数"
  [ -f "$QUARANTINE" ] && ok "登记用的文件 ${QUARANTINE} 在" || no "没有 ${QUARANTINE}"
  [ $fail -eq 0 ] || exit 1
}

usage() { sed -n '2,14p' "$SELF" >&2; exit 2; }
case "${1:-}" in
  --list) flaky_list "$(abspath "${2:?}")" ;;
  --record)
    shift; log="" issue="" url="" where="" now=$(date +%s)
    while [ $# -gt 0 ]; do
      case "$1" in
        --log) log="${2:-}"; shift 2 ;;
        --issue) issue="${2:-}"; shift 2 ;;
        --run-url) url="${2:-}"; shift 2 ;;
        --where) where="${2:-}"; shift 2 ;;
        --now) now="${2:-}"; shift 2 ;;
        *) usage ;;
      esac
    done
    [ -n "$log" ] && [ -n "$url" ] || usage
    record "$(abspath "$log")" "$issue" "$url" "$where" "$now" ;;
  --self-test) self_test ;;
  *) usage ;;
esac
