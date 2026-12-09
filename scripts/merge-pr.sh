#!/usr/bin/env bash
# 合并 PR 的唯一入口（代替 GitHub 分支保护，原因见 docs/process-deviations.md）。
#
# 用法：scripts/merge-pr.sh <PR号> [--dry-run] [--fix-main]
#   --dry-run   只检查，不合并；检查全过时退出码 0，否则 1。
#   --fix-main  main 红着时合修 main 的 PR 用（见条件 5）。
#
# 合并条件（缺一样就拒绝）：
#   1. PR 是 open、不是草稿、没有冲突，目标分支是 main。
#   2. server-ci：对 PR 当前 head 提交必须有一次成功的运行（server 工作流对每个 PR 都触发）。
#   3. ios-ci：PR 改了 ios/**、contracts/**、scripts/ci/** 或 .github/workflows/ios.yml 时必须成功；
#      没改这些路径、工作流按 paths 过滤没触发时视为「不需要」。
#      只要 head 上出现过 ios-ci，不管是否需要，都必须是成功。
#   4. PR 评论里，在当前 head 推上来之后：
#      - 必须有以「Codex 审核：通过」开头的评论；
#      - 另外要有以「Opus 审核：通过」或「Fable 审核：通过」开头的评论，二者有一个就行
#        （11/24 起第二路评审由 Fable 换成 Opus；保留 Fable 是为了兼容已经用 Fable 审过的旧 PR）。
#      每一方以最后一条「X 审核：」开头的评论为准（后来又写了「不通过」就不算过）。
#      Opus 和 Fable 都审过时，两方最后一条都必须是通过（任何一方写了「不通过」都拒绝）。
#      有新提交后，旧的「通过」作废，必须重审。
#   5. main 是绿的：ios 工作流在 main 上最近一轮跑完的全量（push / 夜间 schedule / 手动 workflow_dispatch，
#      不算被取消的）结论必须是 success。main 红着时一律拒绝，先修 main。
#      修 main 的 PR 自己也被拦，所以加 --fix-main：要求这个 PR 的 head 上有一轮手动触发的全量
#      （gh workflow run ios.yml --ref <分支>，workflow_dispatch 一律全量）跑成功，才放行。
#      对红的那轮点 Re-run、重跑还没完时按红算。--fix-main 还要求 PR 已 rebase 到红的那次提交之后。
#      Re-run 后又被取消的那轮也按红算；最近 100 条里找不到一轮跑完的全量也按红算（先手动跑一轮）。
#   合并方式：squash，--match-head-commit 防止检查和合并之间有人再推。
set -euo pipefail

REPO="${REPO:-clawchitu/yuanhui-zhangben}"
pr="${1:-}"
dry=0
fix_main=0
shift || true
for a in "$@"; do
  case "$a" in
    --dry-run) dry=1 ;;
    --fix-main) fix_main=1 ;;
    *) echo "不认识的参数：$a" >&2; exit 2 ;;
  esac
done
if ! [[ "$pr" =~ ^[0-9]+$ ]]; then
  echo "用法：$0 <PR号> [--dry-run] [--fix-main]" >&2
  exit 2
fi

fail=0
ok()  { echo "  [通过] $*"; }
bad() { echo "  [拒绝] $*"; fail=1; }

echo "检查 $REPO#$pr"

info=$(gh api "repos/$REPO/pulls/$pr")
state=$(jq -r .state <<<"$info")
draft=$(jq -r .draft <<<"$info")
base=$(jq -r .base.ref <<<"$info")
sha=$(jq -r .head.sha <<<"$info")
echo "  head = $sha"

[ "$state" = "open" ] && ok "PR 是 open" || bad "PR 状态是 $state"
[ "$draft" = "false" ] && ok "不是草稿" || bad "PR 是草稿"
[ "$base" = "main" ] && ok "目标分支 main" || bad "目标分支是 $base，不是 main"

# mergeable 由 GitHub 异步计算，可能先是 null，等一会儿
mergeable=null
for _ in 1 2 3 4 5; do
  mergeable=$(gh api "repos/$REPO/pulls/$pr" --jq '.mergeable')
  [ "$mergeable" != "null" ] && break
  sleep 2
done
[ "$mergeable" = "true" ] && ok "没有冲突" || bad "GitHub 报告不可合并（mergeable=$mergeable）"

# ---- 改动路径 ----
# 改名 / 移动的文件新旧路径都算（previous_filename）
files=$(gh api --paginate "repos/$REPO/pulls/$pr/files" --jq '.[] | .filename, (.previous_filename // empty)')
ios_needed=0
if grep -qE '^(ios/|contracts/|scripts/ci/|\.github/workflows/ios\.yml$)' <<<"$files"; then ios_needed=1; fi

# ---- CI ----
runs=$(gh api --paginate "repos/$REPO/commits/$sha/check-runs?per_page=100" --jq '.check_runs[] | {name, status, conclusion, id, started_at}' | jq -s .)

# 取某个检查在 head 上最近一次运行的结果；没有则输出空
latest_run() {
  jq -r --arg n "$1" '[.[] | select(.name == $n)] | sort_by(.started_at) | last | if . == null then "" else "\(.status)/\(.conclusion)" end' <<<"$runs"
}

check_ci() {
  local name="$1" needed="$2" r
  r=$(latest_run "$name")
  if [ -z "$r" ]; then
    if [ "$needed" = 1 ]; then
      bad "$name 在 head 上没有运行（应该触发却没跑：runner 离线或还没排上？）"
    else
      ok "$name 没触发，本 PR 没改相关路径，不需要"
    fi
  elif [ "$r" = "completed/success" ]; then
    ok "$name 成功"
  else
    bad "$name 状态 $r"
  fi
}
check_ci server-ci 1
check_ci ios-ci "$ios_needed"

# ---- main 是否绿（ios 全量） ----
# ios 工作流在 main 上只有 push / schedule / workflow_dispatch 三种触发，都是全量；12/9 起 push 那一轮在「同一份输入账上已经全量通过过、
# 而且 main 上最近一轮跑完的全量是绿的」时跳过测试直接成功（scripts/ci/ios-fingerprint.sh 的 main_green，挑哪一轮用的是下面同一组筛选条件，
# 改这里要一起改那边，那边的自检会核对）。main 是红的时候 push 那一轮不跳过，所以红不会被一轮没测过的 success 盖住。取最新一轮没被取消的：
#   跑完了 → 看结论；
#   还在跑、run_attempt > 1（有人对红的那轮点了 Re-run）→ 按红算，重跑期间不解锁；
#   还在跑、第一次跑 → 看再早一轮跑完的；
#   Re-run 的那轮（run_attempt > 1）后来被取消 → 也按红算（API 只给最后一次 attempt 的结论，看不到它重跑前是红的，PR #73 评审）；
#   最近 100 条里一轮可用的都找不到 → 按红算，不放行（先手动跑一轮全量）。
main_run=$(gh api "repos/$REPO/actions/workflows/ios.yml/runs?branch=main&per_page=100" \
  --jq '[.workflow_runs[] | select(.event == "push" or .event == "schedule" or .event == "workflow_dispatch")
                         | select(.conclusion != "skipped")
                         | select(.conclusion != "cancelled" or .run_attempt > 1)
                         | select(.status == "completed" or .run_attempt > 1)]
        | sort_by(.created_at) | last
        | if . == null then "" else "\(if .status == "completed" then .conclusion else "rerunning" end) \(.head_sha) \(.event) \(.html_url)" end')
if [ -z "$main_run" ]; then
  bad "main 上找不到跑完的 ios 全量，按红算：先手动跑一轮 gh workflow run ios.yml --ref main"
else
  read -r main_concl main_sha main_event main_url <<<"$main_run"
  if [ "$main_concl" = success ]; then
    ok "main 的 ios 全量是绿的（${main_sha:0:7}，$main_event）"
  elif [ "$fix_main" = 1 ]; then
    # 修 main 的 PR：① 已经包含 main 红的那次提交（rebase 过）；② head 上有一轮手动触发的全量跑成功
    cmp=$(gh api "repos/$REPO/compare/$main_sha...$sha" --jq .status 2>/dev/null || echo error)
    fix_ok=$(gh api "repos/$REPO/actions/workflows/ios.yml/runs?head_sha=$sha&event=workflow_dispatch&status=completed&per_page=30" \
      --jq '[.workflow_runs[] | select(.conclusion == "success")] | length')
    if [ "$cmp" != ahead ] && [ "$cmp" != identical ]; then
      bad "main 的 ios 全量是红的（$main_concl，${main_sha:0:7}）；--fix-main 要求本 PR 已 rebase 到红的那次提交之后（compare：$cmp）"
    elif [ "${fix_ok:-0}" -gt 0 ]; then
      ok "main 的 ios 全量是红的（$main_concl，${main_sha:0:7}），--fix-main：本 PR 包含它，head 上手动全量已通过，放行"
    else
      bad "main 的 ios 全量是红的（$main_concl，${main_sha:0:7}）；--fix-main 要求本 PR head 上有一轮手动全量成功：gh workflow run ios.yml --ref <分支>"
    fi
  else
    bad "main 的 ios 全量是红的（$main_concl，${main_sha:0:7}，$main_url），先把 main 修绿；修 main 的 PR 用 --fix-main"
  fi
fi

# ---- 评审评论 ----
# 「当前 head 推上来的时间」：取 head 提交上最早的 check suite 创建时间（每次推送都会触发 server 工作流）；
# 拿不到就退回用提交时间。评审评论必须晚于这个时间。
pushed_at=$(gh api "repos/$REPO/commits/$sha/check-suites" --jq '[.check_suites[].created_at] | min // empty')
if [ -z "$pushed_at" ]; then
  pushed_at=$(gh api "repos/$REPO/commits/$sha" --jq '.commit.committer.date')
fi
echo "  head 推送时间约 $pushed_at"

comments=$(gh api --paginate "repos/$REPO/issues/$pr/comments?per_page=100" --jq '.[] | {created_at, body, user: .user.login}' | jq -s .)

# 某评审方在 head 推送之后的最后一条「X 审核：」评论（去掉开头空白）；没有则输出空
last_review() {
  jq -r --arg who "$1" --arg t "$pushed_at" '
    [ .[] | select(.created_at > $t)
          | .body |= sub("^\\s+"; "")
          | select(.body | startswith($who + " 审核："))
    ] | sort_by(.created_at) | last | if . == null then "" else .body end' <<<"$comments"
}

# 某评审方当前 head 上的结论：pass / fail / stale（只有早于 head 的评论）/ none（从没评过）
review_state() {
  local who="$1" last stale
  last=$(last_review "$who")
  if [ -z "$last" ]; then
    stale=$(jq -r --arg who "$who" '[.[] | select((.body | sub("^\\s+"; "")) | startswith($who + " 审核："))] | length' <<<"$comments")
    if [ "$stale" -gt 0 ]; then echo stale; else echo none; fi
  elif [[ "$last" == "$who 审核：通过"* ]]; then
    echo pass
  else
    echo fail
  fi
}

report_review() {
  local who="$1" st="$2"
  case "$st" in
    pass)  ok "$who 审核：通过" ;;
    stale) bad "$who 的审核评论都早于当前 head，需要重审" ;;
    none)  bad "没有「$who 审核：通过」评论" ;;
    *)     bad "$who 最后一条审核评论不是通过：$(last_review "$who" | head -c 80 | head -n1)" ;;
  esac
}

# 第一路：Codex，必须通过
report_review Codex "$(review_state Codex)"

# 第二路：Opus 或 Fable 其一通过；当前 head 上任一方写了「不通过」都拒绝
opus=$(review_state Opus)
fable=$(review_state Fable)
if [ "$opus" = fail ]; then
  report_review Opus fail
elif [ "$fable" = fail ]; then
  report_review Fable fail
elif [ "$opus" = pass ]; then
  report_review Opus pass
elif [ "$fable" = pass ]; then
  report_review Fable pass
elif [ "$opus" = stale ] || [ "$fable" = stale ]; then
  bad "Opus / Fable 的审核评论都早于当前 head，需要重审"
else
  bad "没有「Opus 审核：通过」或「Fable 审核：通过」评论"
fi

if [ "$fail" -ne 0 ]; then
  echo "结论：不能合并"
  exit 1
fi
if [ "$dry" -eq 1 ]; then
  echo "结论：可以合并（--dry-run，未合并）"
  exit 0
fi
echo "结论：可以合并，开始 squash 合并"
gh pr merge "$pr" --repo "$REPO" --squash --delete-branch --match-head-commit "$sha"
