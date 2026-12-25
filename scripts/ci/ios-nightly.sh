#!/usr/bin/env bash
# 夜里要不要跑 iOS 全量（.github/workflows/ios-nightly.yml 用）。
#
# 用法（仓库根下）：
#   scripts/ci/ios-nightly.sh --decide --cron <触发的那条 cron> --sha <main 当前提交>
#       只判断，输出一行「RUN <原因>」或「SKIP <原因>」，退出码都是 0。
#   scripts/ci/ios-nightly.sh --run --cron … --sha … [--summary <文件>]
#       判断，把结果写进摘要；要跑就触发 ios 工作流在 main 上的一轮全量（workflow_dispatch，永远真跑）。触发失败退出 1。
#   scripts/ci/ios-nightly.sh --self-test        假 gh，不连 GitHub
#
# 只有下面几条全部成立才跳过，其余（包括查不到、API 出错）一律跑：
#   1. 不是每周固定那一次（北京时间周一凌晨）；
#   2. 上一轮夜间全量跑完了、是绿的，测的就是 main 当前这个提交；
#   3. 那一轮离现在不到 7 天半（周一那次被 GitHub 丢掉时，隔一两天补上）；
#   4. main 上最近一轮跑完的全量也是绿的（同一个提交后来又红过，就不能跳；挑法和 merge-pr.sh 的红锁一样）。
# 「夜间全量」= ios 工作流在 main 上由定时触发的（改成这样之前的老记录），或由 github-actions[bot] 触发的手动运行（本脚本触发的）。
# 人手动触发的不算。
# 兼容 macOS 自带的 bash 3.2；变量后面紧跟中文时一律写成 ${变量}。
set -euo pipefail
cd "$(dirname "$0")/../.."
SELF="$PWD/scripts/ci/$(basename "$0")"
WEEKLY_CRON="7 19 * * 0"
MAX_AGE=648000   # 7 天半（秒）

decide() { # cron sha
  local cron="$1" sha="$2" repo="${GITHUB_REPOSITORY:-clawchitu/yuanhui-zhangben}" row st co last age url why
  [ "$cron" != "$WEEKLY_CRON" ] || { echo "RUN 每周固定的一次（北京时间周一凌晨），有没有变化都跑"; return 0; }
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "RUN 不知道 main 当前是哪个提交"; return 0; }
  # 两种来源分开查：每次只要最新一轮，不受手动触发的多少影响
  row=$(
    { gh api "repos/$repo/actions/workflows/ios.yml/runs?branch=main&event=schedule&per_page=1" --jq '.workflow_runs[]' \
      && gh api "repos/$repo/actions/workflows/ios.yml/runs?branch=main&event=workflow_dispatch&actor=github-actions%5Bbot%5D&per_page=1" --jq '.workflow_runs[]'; } 2>/dev/null \
    | jq -rs --argjson now "${IOS_NIGHTLY_NOW:-$(date +%s)}" 'sort_by(.created_at) | last | if . == null then "none" else [.status, (.conclusion // "-"), .head_sha, ($now - (.created_at | fromdateiso8601)), .html_url] | @tsv end' 2>/dev/null
  ) || { echo "RUN 查不到上一轮夜间全量（API 出错）"; return 0; }
  [ "$row" != none ] || { echo "RUN 没有找到以前的夜间全量"; return 0; }
  IFS=$'\t' read -r st co last age url <<<"$row"
  [ "$st" = completed ] || { echo "RUN 上一轮夜间全量还没跑完（${url}）"; return 0; }
  [ "$co" = success ] || { echo "RUN 上一轮夜间全量不是绿的（${co}，${url}）"; return 0; }
  [ "$last" = "$sha" ] || { echo "RUN main 有新提交：上一轮夜间全量测的是 ${last:0:7}，现在是 ${sha:0:7}"; return 0; }
  [ "$age" -lt "$MAX_AGE" ] || { echo "RUN 上一轮夜间全量已经过了 $((age / 86400)) 天（${url}）"; return 0; }
  why=$(scripts/ci/ios-fingerprint.sh --main-green 2>/dev/null) || { echo "RUN ${why:-查不到 main 最近一轮全量是不是绿的}"; return 0; }
  echo "SKIP main 还是 ${sha:0:7}，上一轮夜间全量已经测过这个提交、是绿的（${url}）"
}

run() { # cron sha summary
  local res repo="${GITHUB_REPOSITORY:-clawchitu/yuanhui-zhangben}" text
  res=$(decide "$1" "$2")
  case "$res" in
    SKIP\ *) text="今晚不跑 iOS 全量：${res#SKIP }。这不算一次测试结果，main 是红是绿仍看上一轮真跑的全量。" ;;
    *) text="今晚跑 iOS 全量：${res#RUN }。" ;;
  esac
  echo "$text"
  [ -z "$3" ] || printf '### 夜间 iOS 全量\n\n%s\n' "$text" >> "$3"
  case "$res" in SKIP\ *) return 0 ;; esac
  gh workflow run ios.yml --repo "$repo" --ref main
}

self_test() {
  local d fail=0 a=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa b=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb day="7 19 * * 1-6" got
  d=$(mktemp -d "${TMPDIR:-/tmp}/ios-nightly.XXXXXX")
  ok() { echo "  [对] $1"; }
  no() { echo "  [错] $1"; fail=1; }
  mkdir "$d/bin"
  # 假 gh：按 URL 里的 branch / event / actor 真的筛一遍，再按时间倒序取 per_page 条
  cat > "$d/bin/gh" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1 $2" = "workflow run" ]; then echo "$*" >> "$FAKE_DISPATCH"; [ "${FAKE_FAIL:-}" != dispatch ]; exit; fi
[ "$1" = api ] && [ "$3" = --jq ] || exit 1
p="$2"; [ "${FAKE_FAIL:-}" != api ] || exit 1
case "$p" in *actor=*) [ "${FAKE_FAIL:-}" != bot ] || exit 1 ;; *event=schedule*) [ "${FAKE_FAIL:-}" != sched ] || exit 1 ;; esac
case "$p" in repos/o/r/actions/workflows/ios.yml/runs\?*) ;; *) exit 1 ;; esac
[ "${FAKE_FAIL:-}" != main ] || case "$p" in *event=*) ;; *) exit 1 ;; esac
q() { sed -n "s/.*[?&]$1=\([^&]*\).*/\1/p" <<<"$p" | sed 's/%5B/[/; s/%5D/]/'; }
jq --arg br "$(q branch)" --arg ev "$(q event)" --arg ac "$(q actor)" --argjson n "$(q per_page)" \
  '{workflow_runs: ([.[] | select($br == "" or .head_branch == $br) | select($ev == "" or .event == $ev) | select($ac == "" or .actor.login == $ac)]
    | sort_by(.created_at) | reverse | .[:$n])}' "$FAKE_RUNS" | jq -r "$4"
FAKE
  chmod +x "$d/bin/gh"
  export IOS_NIGHTLY_NOW=1797447600   # 2026-12-16T19:00:00Z
  export FAKE_RUNS="$d/runs.json" FAKE_DISPATCH="$d/dispatch"
  r() { # 触发 触发人 结论 提交 日 [状态] [分支] [第几次跑]
    local c="\"$3\""; [ "$3" != null ] || c=null
    printf '{"event":"%s","actor":{"login":"%s"},"conclusion":%s,"head_sha":"%s","created_at":"2026-12-%sT19:00:00Z","status":"%s","head_branch":"%s","run_attempt":%s,"html_url":"https://x/%s"}' \
      "$1" "$2" "$c" "$4" "$5" "${6:-completed}" "${7:-main}" "${8:-1}" "$5"
  }
  runs() { local IFS=,; echo "[$*]" > "$FAKE_RUNS"; }
  want() { # 描述 期望开头 cron sha
    got=$(PATH="$d/bin:$PATH" GITHUB_REPOSITORY=o/r "$BASH" "$SELF" --decide --cron "$3" --sha "$4") || got="退出码不是 0"
    case "$got" in "$2"*) ok "$1" ;; *) no "$1：得到「${got}」" ;; esac
  }
  local bot='github-actions[bot]'
  echo "夜间判断自检："
  runs "$(r schedule me success $a 10)"
  want "没变化、上次是绿的（老的定时记录）→ 跳过" "SKIP " "$day" $a
  want "周一那一次：没变化也跑" "RUN 每周固定" "$WEEKLY_CRON" $a
  want "main 有新提交 → 跑" "RUN main 有新提交" "$day" $b
  want "提交号是空的 → 跑" "RUN 不知道 main" "$day" ""
  FAKE_FAIL=api want "API 出错 → 跑" "RUN 查不到上一轮" "$day" $a
  FAKE_FAIL=sched want "只有查定时记录那一次出错 → 跑" "RUN 查不到上一轮" "$day" $a
  FAKE_FAIL=bot want "只有查机器人触发那一次出错 → 跑" "RUN 查不到上一轮" "$day" $a
  IOS_NIGHTLY_NOW=$((IOS_NIGHTLY_NOW + 86400)) want "离上次整 7 天（周日晚的正常情况）→ 跳过" "SKIP " "$day" $a
  IOS_NIGHTLY_NOW=$((IOS_NIGHTLY_NOW + 172800)) want "周一那次丢了、离上次 8 天 → 跑" "RUN 上一轮夜间全量已经过了 8 天" "$day" $a
  FAKE_FAIL=main want "查不到 main 是不是绿的 → 跑" "RUN 查 main 最近一轮全量的 API 出错" "$day" $a
  runs "$(r workflow_dispatch "$bot" success $a 11)" "$(r schedule me failure $b 10)"
  want "没变化、上次是绿的（本脚本触发的）→ 跳过" "SKIP " "$day" $a
  runs "$(r workflow_dispatch "$bot" failure $a 11)" "$(r schedule me success $a 10)"
  want "上次是红的（更早一次是绿的）→ 跑" "RUN 上一轮夜间全量不是绿的（failure" "$day" $a
  runs "$(r workflow_dispatch "$bot" cancelled $a 11)" "$(r schedule me success $a 10)"
  want "上次被取消 → 跑" "RUN 上一轮夜间全量不是绿的（cancelled" "$day" $a
  runs "$(r workflow_dispatch "$bot" null $a 11 in_progress)" "$(r schedule me success $a 10)"
  want "上次还在跑 → 跑" "RUN 上一轮夜间全量还没跑完" "$day" $a
  runs "$(r workflow_dispatch me success $a 11)" "$(r push me success $a 10)"
  want "只有人手动触发的和 push 的，没有夜间的 → 跑" "RUN 没有找到以前的夜间全量" "$day" $a
  runs "$(r workflow_dispatch "$bot" success $a 11 completed feat)"
  want "别的分支上的不算 → 跑" "RUN 没有找到以前的夜间全量" "$day" $a
  runs "$(r schedule me success $a 11 completed feat)"
  want "别的分支上的定时记录不算 → 跑" "RUN 没有找到以前的夜间全量" "$day" $a
  runs "$(r push me failure $a 12)" "$(r workflow_dispatch "$bot" success $a 11)"
  want "夜间绿过、同一个提交后来又红了 → 跑" "RUN main 上最近一轮跑完的全量不是绿的" "$day" $a
  echo '不是 JSON' > "$FAKE_RUNS"
  want "回来的不是 JSON → 跑" "RUN 查不到上一轮" "$day" $a

  # 真的走一遍 --run：跳过时不触发、写明原因；要跑时只触发一次 main 上的 ios.yml；触发失败要红
  go() { rm -f "$FAKE_DISPATCH" "$d/sum"; PATH="$d/bin:$PATH" GITHUB_REPOSITORY=o/r "$BASH" "$SELF" --run --cron "$1" --sha $a --summary "$d/sum" >/dev/null 2>&1; }
  runs "$(r schedule me success $a 10)"
  go "$day" && [ ! -e "$FAKE_DISPATCH" ] && grep -q "今晚不跑 iOS 全量：main 还是 aaaaaaa" "$d/sum" && ok "跳过：退出 0、没有触发、摘要写明原因" || no "跳过时的行为不对"
  go "$WEEKLY_CRON" && [ "$(cat "$FAKE_DISPATCH")" = "workflow run ios.yml --repo o/r --ref main" ] && grep -q "今晚跑 iOS 全量：每周固定" "$d/sum" && ok "要跑：触发一次 main 上的 ios 全量" || no "要跑时的行为不对"
  export FAKE_FAIL=dispatch; ! go "$WEEKLY_CRON" && ok "触发失败 → 这一步是红的" || no "触发失败却没有红"; unset FAKE_FAIL

  # 工作流里的接法
  local n=.github/workflows/ios-nightly.yml w=.github/workflows/ios.yml
  [ "$(grep -cE '^ +- cron:' $n)" = 2 ] && grep -qF -- "- cron: \"$WEEKLY_CRON\"" $n && grep -qF -- "- cron: \"$day\"" $n && ok "两条 cron 和脚本里认的一样" || no "ios-nightly.yml 的 cron 和脚本里的对不上"
  ! grep -qE '^ +(schedule|- cron):' $w && ok "ios.yml 没有自己的定时（不然每晚照旧跑）" || no "ios.yml 里还有定时触发"
  grep -qE '^  workflow_dispatch:' $w && grep -qxF '        run: scripts/ci/ios-nightly.sh --self-test' .github/workflows/server.yml && ok "ios.yml 能被触发，server-ci 每个 PR 都跑本自检" || no "ios.yml 缺 workflow_dispatch 或 server-ci 没跑本自检"
  # 作业部分整段一字不差：cron 传成空、少了令牌、加了 if 或 || true，都会变成没人发现的漏跑
  got=$(sed -n '/^jobs:$/,$p' $n)
  [ "$got" = 'jobs:
  decide:
    runs-on: ubuntu-latest
    timeout-minutes: 5
    steps:
      - uses: actions/checkout@v4
      - name: 判断今晚跑不跑，要跑就触发 ios 全量
        env:
          GH_TOKEN: ${{ github.token }}
          CRON: ${{ github.event.schedule }}
          SHA: ${{ github.sha }}
        run: scripts/ci/ios-nightly.sh --run --cron "$CRON" --sha "$SHA" --summary "$GITHUB_STEP_SUMMARY"' ] \
    && grep -qE '^  actions: write' $n && ok "ios-nightly.yml 有触发权限，作业部分一字不差" || no "ios-nightly.yml 的权限或作业部分变了（有意改的话，连自检里的原文一起改）"
  # 跳过的那一晚不能出现在红锁看的地方：merge-pr.sh 只查 ios.yml 的运行、只认叫 ios-ci 的检查
  ! grep -q 'ios-nightly' scripts/merge-pr.sh && ! grep -q 'ios-ci' <<<"$(grep -v '^ *#' $n)" && ok "红锁不看 ios-nightly，它也没有叫 ios-ci 的作业" || no "ios-nightly 会混进红锁看的结果"
  rm -rf "$d"
  [ $fail -eq 0 ] && echo "自检通过" || { echo "自检有错"; exit 1; }
}

usage() { sed -n '4,10p' "$SELF" >&2; exit 2; }
mode="${1:-}"; [ $# -eq 0 ] || shift
cron="" sha="" sum=""
while [ $# -gt 0 ]; do
  case "$1" in
    --cron) cron="${2:-}"; shift 2 ;;
    --sha) sha="${2:-}"; shift 2 ;;
    --summary) sum="${2:-}"; shift 2 ;;
    *) usage ;;
  esac
done
case "$mode" in
  --decide) decide "$cron" "$sha" ;;
  --run) run "$cron" "$sha" "$sum" ;;
  --self-test) self_test ;;
  *) usage ;;
esac
