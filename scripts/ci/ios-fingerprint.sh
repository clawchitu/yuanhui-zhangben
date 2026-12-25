#!/usr/bin/env bash
# iOS CI 的「输入指纹」和「全量通过的账」（docs/ci-slim-plan.md 3.1）。
#
# 指纹 = 测试的全部输入：ios/、contracts/、scripts/ci/ 三个目录的 git 树哈希 + .github/workflows/ios.yml 的内容哈希
#        + 工具链（Xcode 版本、装着的 iOS 模拟器运行时、macOS 版本、xcodegen 版本）。指纹相同，测试的输入就相同。
#        一律从当前检出的提交（HEAD）算：PR 上 HEAD 是 GitHub 做的合并提交，也就是这一轮真正测的那份代码。
# 账   = 运行产物。一轮全量全部步骤成功后，工作流上传一个名叫 ios-full-pass-<指纹> 的产物（里面是指纹原文和文件清单）。
#        查账 = 按名字找产物，再用 API 核实产出它的那轮运行：是本仓库的 ios 工作流、已经跑完、结论是 success。
#        核实不过、API 出错，一律当作「账上没有」。
#
# 用法（在仓库根下）：
#   scripts/ci/ios-fingerprint.sh --print                 打印指纹原文（最后一行是「指纹 <32 位十六进制>」）
#   scripts/ci/ios-fingerprint.sh --lookup <指纹>         查账：输出「HIT <run id> <链接>」或「MISS <原因>」，退出码都是 0
#   scripts/ci/ios-fingerprint.sh --check --event <事件> --ref <ref> --switch <off|dryrun|on> --entry-dir <目录> [--summary <文件>]
#       工作流用：算指纹、把账的内容写到 <目录>（fingerprint.txt、manifest.txt）、查账、按开关和触发方式定这一轮跳不跳。
#       标准输出是给 $GITHUB_OUTPUT 的几行：fp=…、hit_run=…、skip=true|false；说明文字追加到 --summary（没给就打到标准错误）。
#   scripts/ci/ios-fingerprint.sh --baseline --branch <分支名> --out <目录>
#       增量基线用：找这个分支上最近一轮「全量通过并记了账」的运行（同样经过核实，工具链还得和现在一样），
#       把它账里的 fingerprint.txt、manifest.txt 下到 <目录>。找到输出「HIT <run id> <链接>」，否则「MISS <原因>」，退出码都是 0。
#   scripts/ci/ios-fingerprint.sh --changed-since <manifest 文件>
#       当前 HEAD 相对那份文件清单改了哪些文件（内容或权限变了的、新加的、删掉的），一行一个路径。
#   scripts/ci/ios-fingerprint.sh --main-green
#       main 上最近一轮跑完的全量是绿的 → 退出 0；不是绿、查不到 → 输出原因，退出 1（ios-nightly.sh 用）。
#   scripts/ci/ios-fingerprint.sh --self-test
#
# 谁查账（--check 的规则）：
#   pull_request、push 到 main  → 查。开关 on 且账上有 → skip=true；开关 dryrun → 只写「转正后会跳过」，skip=false。
#       push 到 main 还要 main 上最近一轮跑完的全量是绿的才跳过（main 是红的时候，这一轮必须真跑，不能用一轮没测过的 success 把红盖住）。
#   schedule（夜间）、workflow_dispatch（手动）→ 不跳过，永远照跑（夜间那轮专门用来发现环境变化和偶发）。
#       开关不是 off 时也查一次账、写进摘要，只为多一个对账样本。
#   开关 off → 不查账，skip=false。
# 任何一步出错（算不出指纹、工作区有没提交的改动、API 不通）→ skip=false，照常全测。
# 兼容 macOS 自带的 bash 3.2；变量后面紧跟中文时一律写成 ${变量}（bash 3.2 在 UTF-8 locale 下的毛病）。
set -euo pipefail
cd "$(dirname "$0")/../.."
SELF="$PWD/scripts/ci/$(basename "$0")"
PATHS="ios contracts scripts/ci .github/workflows/ios.yml"
ART_PREFIX=ios-full-pass-
WORKFLOW_PATH=.github/workflows/ios.yml

note() { echo "指纹：$*" >&2; }

# 工具链：自检时用 IOS_FP_TOOLCHAIN 顶替
toolchain() {
  if [ -n "${IOS_FP_TOOLCHAIN:-}" ]; then printf '%s\n' "$IOS_FP_TOOLCHAIN"; return 0; fi
  local x r m g
  x=$(xcodebuild -version | tr '\n' ' ' | sed 's/ *$//')
  # 装着、能用的 iOS 运行时全列上（sim-create.sh 从新到旧挨个试，用哪个事先不知道；多装、少装、升级一个都算工具链变了）
  r=$(xcrun simctl list runtimes -j | /usr/bin/python3 -c '
import json,sys
rs=[r for r in json.load(sys.stdin)["runtimes"] if r.get("platform")=="iOS" and r.get("isAvailable")]
print(" ".join(sorted(r["identifier"].rsplit(".",1)[-1]+"@"+r.get("buildversion","?") for r in rs)))')
  m=$(sw_vers -buildVersion)
  g=$(xcodegen --version | tr '\n' ' ' | sed 's/ *$//')   # 工程文件每轮由它生成，升级后构建设置可能变
  [ -n "$x" ] && [ -n "$r" ] && [ -n "$m" ] && [ -n "$g" ] || return 1
  printf 'xcode %s\nruntimes %s\nmacos %s\nxcodegen %s\n' "$x" "$r" "$m" "$g"
}

# 指纹原文（仓库目录作参数，默认当前目录）
fp_doc() {
  local repo="${1:-.}" p h
  # 这几个路径里有没提交的东西（改了、删了、暂存了没提交、多了没跟踪又没被 .gitignore 忽略的文件）
  # → HEAD 不等于真正要测的东西，不出指纹。xcodegen 生成的工程在 .gitignore 里，不算
  h=$(git -C "$repo" status --porcelain -- $PATHS) || { note "git status 出错"; return 1; }
  [ -z "$h" ] || { note "ios/、contracts/、scripts/ci/ 或 ios.yml 有没提交的改动或没跟踪的文件，不出指纹"; return 1; }
  echo "v1"
  for p in $PATHS; do
    h=$(git -C "$repo" rev-parse --verify --quiet "HEAD:$p") || { note "HEAD 里没有 $p"; return 1; }
    echo "$p $h"
  done
  toolchain || { note "读不到工具链版本"; return 1; }
}

fp_of() { shasum -a 256 | cut -c1-32; }

# 文件清单：以后「只补跑改到的部分」要拿它和新的一轮逐个文件比
manifest() { git -C "${1:-.}" -c core.quotepath=off ls-tree -r HEAD -- $PATHS; }

# 核实一轮运行能不能当证据：本仓库的 ios 工作流、已经跑完、结论 success、不是 fork 来的。能 → 输出它的链接，退出 0
verify_run() {
  local run="$1" repo="${GITHUB_REPOSITORY:-clawchitu/yuanhui-zhangben}" info st co pa rp hr url
  [[ "$run" =~ ^[0-9]+$ ]] || return 1
  info=$(gh api "repos/$repo/actions/runs/$run" \
    --jq '[.status, (.conclusion // "-"), .path, .repository.full_name, (.head_repository.full_name // "-"), .html_url] | @tsv' 2>/dev/null) || return 1
  IFS=$'\t' read -r st co pa rp hr url <<<"$info"
  [ "$st" = completed ] && [ "$co" = success ] && [ "$pa" = "$WORKFLOW_PATH" ] && [ "$rp" = "$repo" ] && [ "$hr" = "$repo" ] || return 1
  echo "$url"
}

# 查账
lookup() {
  local fp="$1" repo="${GITHUB_REPOSITORY:-clawchitu/yuanhui-zhangben}" arts run url n=0
  [[ "$fp" =~ ^[0-9a-f]{32}$ ]] || { echo "MISS 指纹格式不对"; return 0; }
  arts=$(gh api "repos/$repo/actions/artifacts?name=${ART_PREFIX}${fp}&per_page=100" \
    --jq '.artifacts | sort_by(.created_at) | reverse | .[] | select(.expired == false) | .workflow_run.id' 2>/dev/null) \
    || { echo "MISS 查产物的 API 出错"; return 0; }
  for run in $arts; do
    [[ "$run" =~ ^[0-9]+$ ]] || continue
    n=$((n + 1))
    if url=$(verify_run "$run"); then echo "HIT $run $url"; return 0; fi
  done
  if [ $n -eq 0 ]; then echo "MISS 账上没有这个指纹"; else echo "MISS 账上有 $n 条，但产出它的运行都没通过核实（没跑完、不是 success、或不是本仓库的 ios 工作流）"; fi
}

# 增量基线：这个分支上最近一轮全量通过并记了账的运行
baseline() {
  local branch="$1" out="$2" repo="${GITHUB_REPOSITORY:-clawchitu/yuanhui-zhangben}" runs run aid url tc n=0
  [ -n "$branch" ] || { echo "MISS 没给分支名"; return 0; }
  tc=$(toolchain) || { echo "MISS 读不到现在的工具链版本"; return 0; }
  # 分支名只用来查 API，先转义（分支名里可以有 /、# 等）
  local q; q=$(printf '%s' "$branch" | jq -sRr @uri) || { echo "MISS 分支名转义出错"; return 0; }
  runs=$(gh api "repos/$repo/actions/workflows/ios.yml/runs?branch=$q&status=success&per_page=30" \
    --jq '.workflow_runs | sort_by(.created_at) | reverse | .[] | .id' 2>/dev/null) || { echo "MISS 查运行的 API 出错"; return 0; }
  mkdir -p "$out" || { echo "MISS 建不了目录"; return 0; }
  for run in $runs; do
    [[ "$run" =~ ^[0-9]+$ ]] || continue
    n=$((n + 1))
    url=$(verify_run "$run") || continue
    aid=$(gh api "repos/$repo/actions/runs/$run/artifacts?per_page=100" \
      --jq "[.artifacts[] | select(.expired == false) | select(.name | startswith(\"$ART_PREFIX\"))] | sort_by(.created_at) | last | .id // empty" 2>/dev/null) || continue
    [[ "$aid" =~ ^[0-9]+$ ]] || continue     # 这一轮没记账（选测，或者被跳过的）
    rm -f "$out/a.zip" "$out/fingerprint.txt" "$out/manifest.txt"
    gh api "repos/$repo/actions/artifacts/$aid/zip" > "$out/a.zip" 2>/dev/null || continue
    unzip -p "$out/a.zip" fingerprint.txt > "$out/fingerprint.txt" 2>/dev/null && unzip -p "$out/a.zip" manifest.txt > "$out/manifest.txt" 2>/dev/null || continue
    rm -f "$out/a.zip"
    [ -s "$out/manifest.txt" ] || continue
    # 账里的工具链要和现在一模一样：工具链变了，那轮全量就不能当基线
    [ "$(grep -E '^(xcode|runtimes|macos|xcodegen) ' "$out/fingerprint.txt")" = "$tc" ] || continue
    # 账里的文件清单要和账里的指纹对得上（防止产物内容不是这个脚本写的）
    [ "$(sed '$d' "$out/fingerprint.txt" | fp_of)" = "$(sed -n '$s/^指纹 //p' "$out/fingerprint.txt")" ] || continue
    echo "HIT $run $url"; return 0
  done
  rm -f "$out/a.zip" "$out/fingerprint.txt" "$out/manifest.txt"
  if [ $n -eq 0 ]; then echo "MISS 这个分支上没有成功的运行"; else echo "MISS 这个分支上最近 $n 轮成功的运行里，没有全量通过并记了账、工具链也和现在一样的"; fi
}

# 当前 HEAD 相对一份文件清单改了哪些文件
changed_since() {
  local old="$1"
  [ -s "$old" ] || { note "文件清单是空的或不存在：$old"; return 1; }
  manifest > "$old.now" || return 1
  # 清单每行「权限 类型 哈希<TAB>路径」：两边都有且前半段一样的不算，其余的路径都输出
  awk -F'\t' 'NR == FNR { a[$2] = $1; next } { if (!($2 in a) || a[$2] != $1) print $2; seen[$2] = 1 }
              END { for (p in a) if (!(p in seen)) print p }' "$old" "$old.now" | LC_ALL=C sort -u
  rm -f "$old.now"
}

# main 上最近一轮跑完的全量是不是绿的。挑哪一轮和 scripts/merge-pr.sh 的红锁用同一个办法（自检核对两边的筛选条件一字不差）：
# push / 夜间 / 手动三种触发里最新的一轮，不算被取消的；点过 Re-run 还没跑完的按红算。正在跑的这一轮自己是第一次跑、还没跑完，不在里面。
# 绿 → 退出 0；不是绿、一轮都找不到、API 出错 → 输出原因，退出 1（调用方据此不跳过）。
main_green() {
  local repo="${GITHUB_REPOSITORY:-clawchitu/yuanhui-zhangben}" c
  c=$(gh api "repos/$repo/actions/workflows/ios.yml/runs?branch=main&per_page=100" \
    --jq '[.workflow_runs[] | select(.event == "push" or .event == "schedule" or .event == "workflow_dispatch")
                         | select(.conclusion != "skipped")
                         | select(.conclusion != "cancelled" or .run_attempt > 1)
                         | select(.status == "completed" or .run_attempt > 1)]
        | sort_by(.created_at) | last
        | if . == null then "none" elif .status == "completed" then (.conclusion // "none") else "rerunning" end' 2>/dev/null) \
    || { echo "查 main 最近一轮全量的 API 出错"; return 1; }
  case "$c" in
    success) return 0 ;;
    none|"") echo "main 上找不到跑完的全量" ;;
    rerunning) echo "main 上最近一轮全量在重跑" ;;
    *) echo "main 上最近一轮跑完的全量不是绿的（${c}）" ;;
  esac
  return 1
}

# 这类触发查不查账
consults() { # 事件 ref
  case "$1" in
    pull_request) return 0 ;;
    push) [ "$2" = refs/heads/main ] ;;
    *) return 1 ;;
  esac
}

check() {
  local event="$1" ref="$2" sw="$3" dir="$4" sum="$5"
  local doc fp res hit="" url="" why="" skip=false
  say() { if [ -n "$sum" ]; then echo "$*" >> "$sum"; else echo "$*" >&2; fi; }
  out() { echo "fp=${fp:-}"; echo "hit_run=$hit"; echo "skip=$skip"; }
  fp=""
  case "$sw" in off|dryrun|on) ;; *) note "开关「${sw}」不认识，当作 off"; sw=off ;; esac
  doc=$(fp_doc) || { say "### 输入指纹：算不出来，这一轮照常跑、不记账"; out; return 0; }
  fp=$(printf '%s\n' "$doc" | fp_of)
  mkdir -p "$dir"
  { printf '%s\n' "$doc"; echo "指纹 $fp"; } > "$dir/fingerprint.txt"
  manifest > "$dir/manifest.txt"
  say "### 输入指纹 \`$fp\`"
  say ""
  if [ "$sw" = off ]; then
    say "去重开关是 off：不查账，照常跑。"
    out; return 0
  fi
  res=$(lookup "$fp")
  case "$res" in
    HIT\ *) read -r _ hit url <<<"$res" ;;
    *) why="${res#MISS }" ;;
  esac
  if [ -z "$hit" ]; then
    say "账上没有：${why}。这一轮照常跑。"
  elif ! consults "$event" "$ref"; then
    say "账上有：同一份输入已由 [run $hit]($url) 全量通过。这类触发（${event}）永远不跳过，照常跑。"
  elif [ "$event" = push ] && ! why=$(main_green); then   # on 和 dryrun 都看：空跑的摘要要如实预言转正后跳不跳
    say "账上有：同一份输入已由 [run $hit]($url) 全量通过。但${why}：**不跳过，这一轮照常跑**（main 是红的时候，要一轮真跑的全量才算修绿）。"
  elif [ "$sw" = on ]; then
    skip=true
    say "**跳过测试：同一份输入已由 [run $hit]($url) 全量通过。** 这一轮不建模拟器、不跑 xcodebuild，直接以成功结束。"
  else
    say "账上有：同一份输入已由 [run $hit]($url) 全量通过。**空跑模式：转正后这一轮会跳过**；现在照常跑，用来对账（这一轮必须是绿的）。"
  fi
  # 一行固定格式，对账时从日志里 grep
  echo "去重记录：switch=$sw event=$event fp=$fp hit=${hit:-none} skip=$skip" >&2
  out
}

self_test() {
  local fail=0
  if [ -z "${IOS_FP_SELF_TEST_INNER:-}" ]; then
    local loc
    for loc in C en_US.UTF-8; do
      echo "指纹脚本自检（LC_ALL=${loc}）："
      IOS_FP_SELF_TEST_INNER=1 LC_ALL=$loc "$BASH" "$SELF" --self-test || fail=1
    done
    [ $fail -eq 0 ] && echo "自检通过" || { echo "自检有错"; exit 1; }
    return 0
  fi
  local d g base f2 x
  d=$(mktemp -d -t ios-fp-test)
  g="$d/repo"
  export IOS_FP_TOOLCHAIN="xcode 假 1.0"
  gitc() { git -C "$g" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
  mkdir -p "$g/ios/App" "$g/contracts" "$g/scripts/ci" "$g/.github/workflows" "$g/docs" "$g/server" "$g/scripts"
  git -C "$g" init -q
  echo a > "$g/ios/App/A.swift"; echo c > "$g/contracts/c.json"; echo s > "$g/scripts/ci/map.txt"
  echo w > "$g/.github/workflows/ios.yml"; echo o > "$g/.github/workflows/server.yml"
  echo d > "$g/docs/d.md"; echo v > "$g/server/s.ts"; echo m > "$g/scripts/merge-pr.sh"
  echo "ios/*.xcodeproj/" > "$g/.gitignore"
  gitc add -A; gitc commit -qm base
  fpg() { local doc; doc=$(fp_doc "$g" 2>/dev/null) || { echo ERR; return 0; }; printf '%s\n' "$doc" | fp_of; }
  base=$(fpg)
  ok() { echo "  [对] $1"; }
  no() { echo "  [错] $1"; fail=1; }
  same() { f2=$(fpg); [ "$f2" = "$base" ] && ok "$1" || no "$1：指纹变了"; }
  diff_() { f2=$(fpg); [ "$f2" != "$base" ] && [ "$f2" != ERR ] && ok "$1" || no "$1：指纹没变（或算不出）"; }
  back() { gitc reset -q --hard HEAD~1; }
  [[ "$base" =~ ^[0-9a-f]{32}$ ]] && ok "指纹是 32 位十六进制" || no "指纹格式不对：$base"
  same "同一个提交算两次，指纹一样"
  # 不该变的
  echo d2 > "$g/docs/d.md"; gitc commit -qam x; same "只改 docs/ → 指纹不变"; back
  echo v2 > "$g/server/s.ts"; gitc commit -qam x; same "只改 server/ → 指纹不变"; back
  echo o2 > "$g/.github/workflows/server.yml"; gitc commit -qam x; same "只改别的工作流 → 指纹不变"; back
  echo m2 > "$g/scripts/merge-pr.sh"; gitc commit -qam x; same "只改 scripts/ 下不在 ci/ 里的脚本 → 指纹不变"; back
  gitc commit -q --allow-empty -m empty; same "空提交（提交号变了、文件没变）→ 指纹不变"; back
  # 该变的
  echo a2 > "$g/ios/App/A.swift"; gitc commit -qam x; diff_ "改 ios/ 下一个文件 → 指纹变"; back
  echo n > "$g/ios/App/New.swift"; gitc add -A; gitc commit -qm x; diff_ "ios/ 下加一个文件 → 指纹变"; back
  gitc mv ios/App/A.swift ios/App/B.swift; gitc commit -qm x; diff_ "ios/ 下文件改名 → 指纹变"; back
  chmod +x "$g/ios/App/A.swift"; gitc commit -qam x; diff_ "ios/ 下文件加执行权限 → 指纹变"; back
  echo c2 > "$g/contracts/c.json"; gitc commit -qam x; diff_ "改 contracts/ → 指纹变"; back
  echo s2 > "$g/scripts/ci/map.txt"; gitc commit -qam x; diff_ "改 scripts/ci/ → 指纹变"; back
  echo w2 > "$g/.github/workflows/ios.yml"; gitc commit -qam x; diff_ "改 ios.yml → 指纹变"; back
  IOS_FP_TOOLCHAIN="xcode 假 1.1"; diff_ "工具链版本变 → 指纹变"; IOS_FP_TOOLCHAIN="xcode 假 1.0"
  same "改回来 → 指纹回到原值"
  # 合并前后：分支上两次提交，main 上 squash 成一次，文件一样 → 指纹一样
  gitc checkout -q -b feat; echo a3 > "$g/ios/App/A.swift"; gitc commit -qam 1; echo a4 > "$g/ios/App/A.swift"; gitc commit -qam 2
  x=$(fpg); gitc checkout -q -; gitc merge -q --squash feat >/dev/null 2>&1; gitc commit -qm squash
  [ "$(fpg)" = "$x" ] && [ "$x" != "$base" ] && ok "分支最后一次提交和 squash 合并后的 main，指纹一样" || no "squash 合并前后指纹不一样"
  back
  # 没提交的改动：不出指纹
  echo dirty > "$g/ios/App/A.swift"; [ "$(fpg)" = ERR ] && ok "ios/ 里有没提交的改动 → 不出指纹" || no "有没提交的改动还出了指纹"
  gitc checkout -q -- ios/App/A.swift
  echo staged > "$g/ios/App/A.swift"; gitc add ios/App/A.swift; [ "$(fpg)" = ERR ] && ok "ios/ 里有暂存了没提交的改动 → 不出指纹" || no "有暂存的改动还出了指纹"
  gitc reset -q --hard HEAD
  echo u > "$g/ios/App/Untracked.swift"; [ "$(fpg)" = ERR ] && ok "ios/ 里多了没跟踪的源文件（会被编进去）→ 不出指纹" || no "有没跟踪的源文件还出了指纹"
  rm "$g/ios/App/Untracked.swift"
  mkdir "$g/ios/Gen.xcodeproj"; echo x > "$g/ios/Gen.xcodeproj/project.pbxproj"; same "ios/ 里多了 xcodegen 生成的工程（在 .gitignore 里）→ 指纹不变"; rm -rf "$g/ios/Gen.xcodeproj"
  echo u > "$g/docs/untracked.md"; same "docs/ 里多了没跟踪的文件 → 指纹不变"; rm "$g/docs/untracked.md"
  rm -rf "$g/contracts"; gitc add -A; gitc commit -qm x; [ "$(fpg)" = ERR ] && ok "HEAD 里缺一个目录 → 不出指纹" || no "缺目录还出了指纹"; back
  # 文件清单
  [ "$(manifest "$g" | wc -l | tr -d ' ')" = 4 ] && manifest "$g" | grep -q "	ios/App/A.swift$" && ! manifest "$g" | grep -q "docs/" \
    && ok "文件清单只有四个路径下的文件" || no "文件清单不对"
  # 真的仓库、真的工具链：能算出来，连算两次一样（本机没有 xcodebuild 时跳过）
  unset IOS_FP_TOOLCHAIN
  if command -v xcodebuild >/dev/null 2>&1 && toolchain >/dev/null 2>&1; then
    x=$(toolchain); [ "$(toolchain)" = "$x" ] && grep -q "^xcode Xcode [0-9.]* Build version [0-9A-Za-z]*$" <<<"$x" \
      && grep -qE "^runtimes iOS-[0-9-]+@[0-9A-Za-z]+( iOS-[0-9-]+@[0-9A-Za-z]+)*$" <<<"$x" && grep -q "^macos [0-9A-Za-z]*$" <<<"$x" && grep -q "^xcodegen .*[0-9]" <<<"$x" \
      && ok "真的工具链读得到，连读两次一样" || no "真的工具链读不对：$x"
  else
    echo "  [跳过] 本机读不到 Xcode / 模拟器运行时"
  fi
  export IOS_FP_TOOLCHAIN="xcode 假 1.0"

  # ---- 查账：假 gh ----
  mkdir -p "$d/bin"
  cat > "$d/bin/gh" <<'FAKE'
#!/usr/bin/env bash
# 假 gh：FAKE_ARTS 是产物列表的 JSON；FAKE_RUN_<id> 是那轮运行的 JSON；FAKE_FAIL=arts|runs 模拟 API 出错
set -euo pipefail
[ "$1" = api ] || { echo "假 gh 不认识：$*" >&2; exit 1; }
shift
path="" jqf="."
while [ $# -gt 0 ]; do
  case "$1" in
    --jq) jqf="$2"; shift 2 ;;
    *) path="$1"; shift ;;
  esac
done
echo "$path" >> "$FAKE_LOG"
case "$path" in
  repos/o/r/actions/artifacts\?name=ios-full-pass-*)
    [ "${FAKE_FAIL:-}" = arts ] && { echo "HTTP 500" >&2; exit 1; }
    body="$FAKE_ARTS" ;;
  repos/o/r/actions/workflows/ios.yml/runs\?branch=main\&per_page=100)
    [ "${FAKE_FAIL:-}" = main ] && { echo "HTTP 500" >&2; exit 1; }
    body="${FAKE_MAIN_RUNS:-}" ;;
  repos/o/r/actions/workflows/ios.yml/runs\?branch=*)
    [ "${FAKE_FAIL:-}" = list ] && { echo "HTTP 500" >&2; exit 1; }
    body="$FAKE_BRANCH_RUNS" ;;
  repos/o/r/actions/runs/*/artifacts*)
    id="${path#repos/o/r/actions/runs/}"; id="${id%%/*}"; v="FAKE_RUNARTS_$id"; body="${!v:-}"
    [ -n "$body" ] || body='{"artifacts":[]}' ;;
  repos/o/r/actions/artifacts/*/zip)
    id="${path#repos/o/r/actions/artifacts/}"; id="${id%%/*}"
    [ -f "$FAKE_ZIPS/$id.zip" ] || { echo "HTTP 404" >&2; exit 1; }
    cat "$FAKE_ZIPS/$id.zip"; exit 0 ;;
  repos/o/r/actions/runs/*)
    [ "${FAKE_FAIL:-}" = runs ] && { echo "HTTP 500" >&2; exit 1; }
    v="FAKE_RUN_${path##*/}"; body="${!v:-}"
    [ -n "$body" ] || { echo "HTTP 404" >&2; exit 1; } ;;
  *) echo "假 gh 没有这个路径：$path" >&2; exit 1 ;;
esac
jq -r "$jqf" <<<"$body"
FAKE
  chmod +x "$d/bin/gh"
  export FAKE_LOG="$d/gh.log"; : > "$FAKE_LOG"
  local fp=0123456789abcdef0123456789abcdef
  run_json() { # 状态 结论 工作流路径 仓库 head仓库
    printf '{"status":"%s","conclusion":%s,"path":"%s","repository":{"full_name":"%s"},"head_repository":{"full_name":"%s"},"html_url":"https://x/runs/N"}' \
      "$1" "$2" "$3" "$4" "$5"
  }
  art() { printf '{"created_at":"%s","expired":%s,"workflow_run":{"id":%s}}' "$1" "$2" "$3"; }
  lk() { PATH="$d/bin:$PATH" GITHUB_REPOSITORY=o/r lookup "$1"; }
  expect() { # 描述 期望的开头
    local got; got=$(lk "$fp")
    case "$got" in "$2"*) ok "$1" ;; *) no "$1：得到「${got}」" ;; esac
  }
  local good bad_fail bad_run bad_wf bad_repo bad_fork
  good=$(run_json completed '"success"' .github/workflows/ios.yml o/r o/r)
  export FAKE_ARTS='{"artifacts":[]}'
  expect "账上没有 → MISS" "MISS 账上没有"
  export FAKE_ARTS="{\"artifacts\":[$(art 2026-12-08T01:00:00Z false 11)]}"
  export FAKE_RUN_11="$good"
  expect "有产物、那轮是本仓库 ios 工作流的 success → HIT" "HIT 11 https://x/runs/N"
  export FAKE_RUN_11; FAKE_RUN_11=$(run_json completed '"failure"' .github/workflows/ios.yml o/r o/r)
  expect "那轮结论是 failure（记账后清理失败、或重跑变红）→ MISS" "MISS 账上有 1 条"
  FAKE_RUN_11=$(run_json completed '"cancelled"' .github/workflows/ios.yml o/r o/r)
  expect "那轮被取消 → MISS" "MISS 账上有 1 条"
  FAKE_RUN_11=$(run_json in_progress null .github/workflows/ios.yml o/r o/r)
  expect "那轮还没跑完 → MISS" "MISS 账上有 1 条"
  FAKE_RUN_11=$(run_json in_progress '"success"' .github/workflows/ios.yml o/r o/r)
  expect "那轮状态不是 completed（哪怕结论栏写着 success）→ MISS" "MISS 账上有 1 条"
  FAKE_RUN_11=$(run_json completed '"success"' .github/workflows/other.yml o/r o/r)
  expect "产物是别的工作流传的 → MISS" "MISS 账上有 1 条"
  FAKE_RUN_11=$(run_json completed '"success"' .github/workflows/ios.yml o/r evil/r)
  expect "那轮来自 fork → MISS" "MISS 账上有 1 条"
  FAKE_RUN_11=$(run_json completed '"success"' .github/workflows/ios.yml x/y x/y)
  expect "那轮不是本仓库的 → MISS" "MISS 账上有 1 条"
  FAKE_RUN_11=$(run_json completed '"success"' .github/workflows/ios.yml x/y o/r)
  expect "那轮所属仓库不是本仓库（head 仓库是）→ MISS" "MISS 账上有 1 条"
  FAKE_RUN_11="$good"
  FAKE_ARTS='{"artifacts":[{"created_at":"2026-12-08T01:00:00Z","expired":false,"workflow_run":{"id":"11x"}}]}'
  expect "产物里的 run id 不是数字 → MISS，不拿去拼 API 路径" "MISS 账上没有"
  grep -q "runs/11x" "$FAKE_LOG" && no "用不是数字的 run id 调了 API" || ok "不是数字的 run id 没有拿去调 API"
  FAKE_RUN_11="$good"
  FAKE_ARTS="{\"artifacts\":[$(art 2026-12-08T01:00:00Z true 11)]}"
  expect "产物过期了 → MISS" "MISS 账上没有"
  FAKE_ARTS="{\"artifacts\":[$(art 2026-12-08T01:00:00Z false 11),$(art 2026-12-08T03:00:00Z false 12),$(art 2026-12-08T02:00:00Z false 13)]}"
  export FAKE_RUN_12; FAKE_RUN_12=$(run_json completed '"failure"' .github/workflows/ios.yml o/r o/r)
  export FAKE_RUN_13="$good"
  expect "三条里最新的没通过核实 → 用次新的那条" "HIT 13 "
  unset FAKE_RUN_13
  expect "某一轮查不到（404）→ 跳过它接着看下一条" "HIT 11 "
  FAKE_FAIL=arts expect "查产物的 API 出错 → MISS" "MISS 查产物的 API 出错"
  FAKE_FAIL=runs expect "查运行的 API 出错 → MISS" "MISS 账上有 3 条"
  x=$(lk "abc; rm -rf /"); [ "$x" = "MISS 指纹格式不对" ] && ok "指纹格式不对 → MISS，不去调 API" || no "指纹格式不对时得到「${x}」"
  : > "$FAKE_LOG"; lk "$fp" >/dev/null
  grep -qxF "repos/o/r/actions/artifacts?name=ios-full-pass-${fp}&per_page=100" "$FAKE_LOG" && ok "按「ios-full-pass-<指纹>」这个名字查产物" || no "查产物的路径不对：$(head -1 "$FAKE_LOG")"

  # ---- 相对一份文件清单改了哪些文件 ----
  local cs="$d/cs"; mkdir -p "$cs"
  csf() { ( cd "$g" && changed_since "$cs/m.txt" 2>/dev/null | tr '\n' ' ' ); }
  manifest "$g" > "$cs/m.txt"
  [ -z "$(csf)" ] && ok "和清单一样 → 没有改动" || no "和清单一样却报了改动：$(csf)"
  echo a9 > "$g/ios/App/A.swift"; gitc commit -qam x
  [ "$(csf)" = "ios/App/A.swift " ] && ok "改了一个文件 → 只报这一个" || no "改一个文件得到「$(csf)」"; back
  echo n > "$g/ios/App/New.swift"; gitc add -A; gitc commit -qm x
  [ "$(csf)" = "ios/App/New.swift " ] && ok "新加的文件报出来" || no "新加文件得到「$(csf)」"; back
  gitc rm -q contracts/c.json; mkdir -p "$g/contracts"; echo keep > "$g/contracts/k.json"; gitc add -A; gitc commit -qm x
  [ "$(csf)" = "contracts/c.json contracts/k.json " ] && ok "删掉的文件也报出来（旧路径）" || no "删文件得到「$(csf)」"; back
  gitc mv ios/App/A.swift ios/App/B.swift; gitc commit -qm x
  [ "$(csf)" = "ios/App/A.swift ios/App/B.swift " ] && ok "改名：新旧两个路径都报" || no "改名得到「$(csf)」"; back
  chmod +x "$g/scripts/ci/map.txt"; gitc commit -qam x
  [ "$(csf)" = "scripts/ci/map.txt " ] && ok "只改了权限也报" || no "改权限得到「$(csf)」"; back
  echo d9 > "$g/docs/d.md"; gitc commit -qam x
  [ -z "$(csf)" ] && ok "只改 docs/ → 没有改动（不在清单范围里）" || no "只改 docs 得到「$(csf)」"; back
  echo 中 > "$g/ios/App/中文 名.swift"; gitc add -A; gitc commit -qm x
  [ "$(csf)" = "ios/App/中文 名.swift " ] && ok "中文和带空格的路径原样报出" || no "中文路径得到「$(csf)」"; back
  printf t > "$g/ios/App/$(printf 'a\tb').swift"; gitc add -A; gitc commit -qm x
  [ "$(csf)" = '"ios/App/a\tb.swift" ' ] && ok "路径里有制表符：按 git 的引号转义写法原样报出（选测脚本见到带引号的路径一律全量）" || no "带制表符的路径得到「$(csf)」"; back
  ( cd "$g" && changed_since "$cs/none.txt" >/dev/null 2>&1 ) && no "清单不存在时没有报错" || ok "清单不存在 → 报错（调用方据此退回全量）"
  : > "$cs/empty.txt"; ( cd "$g" && changed_since "$cs/empty.txt" >/dev/null 2>&1 ) && no "清单是空的时没有报错" || ok "清单是空的 → 报错"
  [ ! -e "$cs/m.txt.now" ] && ok "不留临时文件" || no "留下了临时文件"

  # ---- 找增量基线：假 gh + 真的 zip ----
  export FAKE_ZIPS="$d/zips"; mkdir -p "$FAKE_ZIPS"
  mkzip() { # 产物 id、工具链那一行、[坏指纹]
    local z="$d/mk"; rm -rf "$z"; mkdir -p "$z"
    { echo v1; echo "ios 1111"; echo "$2"; } > "$z/doc"
    { cat "$z/doc"; echo "指纹 ${3:-$(fp_of < "$z/doc")}"; } > "$z/fingerprint.txt"
    manifest "$g" > "$z/manifest.txt"
    ( cd "$z" && zip -q "$FAKE_ZIPS/$1.zip" fingerprint.txt manifest.txt )
  }
  bl() { rm -rf "$d/bl"; PATH="$d/bin:$PATH" GITHUB_REPOSITORY=o/r baseline "$1" "$d/bl"; }
  bexp() { local got; got=$(bl "${3-feat/x}"); case "$got" in "$2"*) ok "$1" ;; *) no "$1：得到「${got}」" ;; esac; }
  rart() { printf '{"artifacts":[{"id":%s,"name":"%s","expired":%s,"created_at":"2026-12-08T01:00:00Z"}]}' "$1" "$2" "$3"; }
  export FAKE_BRANCH_RUNS='{"workflow_runs":[{"id":21,"created_at":"2026-12-08T01:00:00Z"},{"id":22,"created_at":"2026-12-08T03:00:00Z"},{"id":23,"created_at":"2026-12-08T02:00:00Z"}]}'
  export FAKE_RUN_21="$good" FAKE_RUN_22="$good" FAKE_RUN_23="$good"
  export FAKE_RUNARTS_21 FAKE_RUNARTS_22 FAKE_RUNARTS_23
  FAKE_RUNARTS_21=$(rart 121 ios-full-pass-aaa false); mkzip 121 "xcode 假 1.0"
  FAKE_RUNARTS_22='{"artifacts":[]}'
  FAKE_RUNARTS_23=$(rart 123 ios-full-pass-bbb false); mkzip 123 "xcode 假 1.0"
  bexp "最新的一轮是选测（没记账）→ 用次新的、记了账的那轮" "HIT 23 https://x/runs/N"
  [ -s "$d/bl/manifest.txt" ] && cmp -s "$d/bl/manifest.txt" <(manifest "$g") && [ -s "$d/bl/fingerprint.txt" ] && [ ! -e "$d/bl/a.zip" ] \
    && ok "基线的文件清单和指纹原文下到了指定目录" || no "基线目录里的内容不对"
  : > "$FAKE_LOG"; bl "feat/x #1" >/dev/null
  grep -qxF "repos/o/r/actions/workflows/ios.yml/runs?branch=feat%2Fx%20%231&status=success&per_page=30" "$FAKE_LOG" && ok "分支名转义后只查这个分支上成功的运行" || no "查运行的路径不对：$(head -1 "$FAKE_LOG")"
  FAKE_RUN_23=$(run_json completed '"failure"' .github/workflows/ios.yml o/r o/r)
  bexp "记了账的那轮后来变红 → 不用它，再往前找" "HIT 21 "
  FAKE_RUN_23=$(run_json completed '"success"' .github/workflows/ios.yml o/r evil/r)
  bexp "记了账的那轮来自 fork → 不用它" "HIT 21 "
  FAKE_RUN_23="$good"
  FAKE_RUNARTS_23=$(rart 123 ios-full-pass-bbb true)
  bexp "那轮的产物过期了 → 不用它" "HIT 21 "
  FAKE_RUNARTS_23=$(rart 123 other-artifact false)
  bexp "那轮的产物不是账（名字不对）→ 不用它" "HIT 21 "
  FAKE_RUNARTS_23=$(rart 123 ios-full-pass-bbb false)
  mkzip 123 "xcode 假 0.9"
  bexp "那轮的工具链和现在不一样 → 不用它" "HIT 21 "
  mkzip 123 "xcode 假 1.0" 00000000000000000000000000000000
  bexp "产物里的指纹和内容对不上 → 不用它" "HIT 21 "
  rm "$FAKE_ZIPS/123.zip"
  bexp "产物下不下来 → 不用它" "HIT 21 "
  printf 'not a zip' > "$FAKE_ZIPS/123.zip"
  bexp "下来的不是 zip → 不用它" "HIT 21 "
  rm "$FAKE_ZIPS/121.zip" "$FAKE_ZIPS/123.zip"
  bexp "一轮能用的都没有 → MISS" "MISS 这个分支上最近 3 轮成功的运行里"
  [ ! -e "$d/bl/manifest.txt" ] && ok "MISS 时目录里不留文件清单" || no "MISS 时留下了文件清单"
  FAKE_BRANCH_RUNS='{"workflow_runs":[]}'
  bexp "这个分支上没有成功的运行 → MISS" "MISS 这个分支上没有成功的运行"
  FAKE_FAIL=list bexp "查运行的 API 出错 → MISS" "MISS 查运行的 API 出错"
  bexp "没给分支名 → MISS" "MISS 没给分支名" ""

  # ---- 定跳不跳：在假仓库里跑真的入口 ----
  mkdir -p "$g/scripts/ci"; cp "$SELF" "$g/scripts/ci/ios-fingerprint.sh"
  gitc add -A; gitc commit -qm "脚本"   # 要提交：没跟踪的文件会让它不出指纹
  FAKE_ARTS="{\"artifacts\":[$(art 2026-12-08T01:00:00Z false 11)]}"; FAKE_RUN_11="$good"
  chk() { # 事件 ref 开关 → 输出 skip=…,hit_run=… 和摘要
    rm -rf "$d/entry" "$d/sum.md"
    PATH="$d/bin:$PATH" GITHUB_REPOSITORY=o/r "$BASH" "$g/scripts/ci/ios-fingerprint.sh" --check --event "$1" --ref "$2" --switch "$3" \
      --entry-dir "$d/entry" --summary "$d/sum.md" 2>"$d/chk.err" | tr '\n' ' '
  }
  want() { # 描述 事件 ref 开关 期望的 skip 期望的 hit_run
    local got; got=$(chk "$2" "$3" "$4")
    case "$got" in *"hit_run=$6 skip=$5 "*) ok "$1" ;; *) no "$1：得到「${got}」" ;; esac
  }
  want "on + PR + 账上有 → 跳过" pull_request refs/pull/9/merge on true 11
  grep -q "跳过测试：同一份输入已由 \[run 11\](https://x/runs/N) 全量通过" "$d/sum.md" && ok "跳过时摘要里带被引用的 run 链接" || no "跳过时摘要里没有 run 链接"
  # main 上最近的全量：一条一条造，mr <触发> <状态> <结论> <第几次跑> <时间>
  mr() { printf '{"event":"%s","status":"%s","conclusion":%s,"run_attempt":%s,"created_at":"%s"}' "$1" "$2" "$3" "$4" "$5"; }
  mruns() { local IFS=,; FAKE_MAIN_RUNS="{\"workflow_runs\":[$*]}"; }
  export FAKE_MAIN_RUNS
  mruns "$(mr schedule completed '"success"' 1 2026-12-08T01:00:00Z)"
  : > "$FAKE_LOG"; want "on + push main + 账上有 + main 最近一轮全量是绿的 → 跳过" push refs/heads/main on true 11
  grep -qxF 'repos/o/r/actions/workflows/ios.yml/runs?branch=main&per_page=100' "$FAKE_LOG" && ok "push 到 main 要跳过之前查了 main 最近一轮全量" || no "push 到 main 跳过之前没有查 main"
  mruns "$(mr push completed '"success"' 1 2026-12-08T01:00:00Z)" "$(mr schedule completed '"failure"' 1 2026-12-08T02:00:00Z)"
  want "on + push main + 账上有 + main 最近一轮（夜间）是红的 → 不跳过" push refs/heads/main on false 11
  grep -qF "main 上最近一轮跑完的全量不是绿的（failure）：**不跳过，这一轮照常跑**" "$d/sum.md" && ok "main 是红的时候摘要写明为什么不跳过" || no "main 是红的时候摘要没写原因"
  grep -q "^去重记录：switch=on event=push fp=[0-9a-f]\{32\} hit=11 skip=false$" "$d/chk.err" && ok "main 是红的时候去重记录是 hit=11 skip=false" || no "main 是红的时候去重记录不对"
  want "dryrun + push main + 账上有 + main 是红的 → 不跳过，摘要也不说「转正后会跳过」" push refs/heads/main dryrun false 11
  grep -qF "**不跳过，这一轮照常跑**" "$d/sum.md" && ! grep -qF "转正后这一轮会跳过" "$d/sum.md" && ok "空跑时 main 是红的：摘要如实写转正后也不跳过" || no "空跑时 main 是红的，摘要还写「转正后会跳过」"
  : > "$FAKE_LOG"; want "on + PR + 账上有 + main 是红的 → 照样跳过（PR 上的运行不解 main 的红锁）" pull_request refs/pull/9/merge on true 11
  ! grep -q 'branch=main' "$FAKE_LOG" && ok "PR 上的运行不查 main" || no "PR 上的运行也查了 main"
  mruns "$(mr schedule completed '"failure"' 1 2026-12-08T02:00:00Z)" "$(mr push completed '"success"' 1 2026-12-08T03:00:00Z)"
  want "main 红过、之后已经有一轮跑完的绿 → 跳过" push refs/heads/main on true 11
  mruns "$(mr push completed '"success"' 1 2026-12-08T01:00:00Z)" "$(mr schedule completed '"timed_out"' 1 2026-12-08T02:00:00Z)"
  want "main 最近一轮超时 → 不跳过" push refs/heads/main on false 11
  mruns "$(mr schedule completed '"failure"' 1 2026-12-08T02:00:00Z)" "$(mr push completed '"cancelled"' 1 2026-12-08T03:00:00Z)" "$(mr push in_progress null 1 2026-12-08T04:00:00Z)"
  want "红的后面只有被取消的和正在跑的（这一轮自己）→ 还是看那轮红的，不跳过" push refs/heads/main on false 11
  mruns "$(mr push completed '"success"' 1 2026-12-08T01:00:00Z)" "$(mr push in_progress null 1 2026-12-08T04:00:00Z)"
  want "绿的后面只有正在跑的（这一轮自己）→ 跳过" push refs/heads/main on true 11
  mruns "$(mr push completed '"success"' 1 2026-12-08T01:00:00Z)" "$(mr schedule completed '"cancelled"' 2 2026-12-08T02:00:00Z)" "$(mr push in_progress null 1 2026-12-08T04:00:00Z)"
  want "绿之后有一轮点过 Re-run 又被取消的（按红算，和红锁一样）→ 不跳过" push refs/heads/main on false 11
  mruns "$(mr push completed '"success"' 1 2026-12-08T01:00:00Z)" "$(mr schedule in_progress null 2 2026-12-08T02:00:00Z)"
  want "main 最近一轮在重跑（点过 Re-run）→ 不跳过" push refs/heads/main on false 11
  mruns "$(mr pull_request completed '"success"' 1 2026-12-08T05:00:00Z)"
  want "main 上一轮可用的全量都找不到 → 不跳过" push refs/heads/main on false 11
  mruns "$(mr push completed '"success"' 1 2026-12-08T01:00:00Z)"
  FAKE_FAIL=main want "查 main 的 API 出错 → 不跳过" push refs/heads/main on false 11
  FAKE_MAIN_RUNS='不是 JSON' want "查 main 得到的不是 JSON → 不跳过" push refs/heads/main on false 11
  mruns "$(mr push completed '"success"' 1 2026-12-08T01:00:00Z)"
  # 挑 main 上哪一轮，和 merge-pr.sh 的红锁必须是同一个办法：四行筛选条件两边一字不差
  local sel
  for sel in '[.workflow_runs[] | select(.event == "push" or .event == "schedule" or .event == "workflow_dispatch")' '| select(.conclusion != "skipped")' \
             '| select(.conclusion != "cancelled" or .run_attempt > 1)' '| select(.status == "completed" or .run_attempt > 1)]'; do
    # 只在 main_green 的函数体里数（自检自己的这几行也含同样的字符串，不能在整个文件里数）
    [ "$(sed -n '/^main_green() {$/,/^}$/p' "$SELF" | grep -cF -- "$sel")" = 1 ] && [ "$(grep -cF -- "$sel" scripts/merge-pr.sh)" = 1 ] || { no "挑 main 上哪一轮的条件和 scripts/merge-pr.sh 不一样了：${sel}"; sel=""; break; }
  done
  [ -n "$sel" ] && ok "挑 main 上哪一轮全量：和 scripts/merge-pr.sh 的红锁是同一组筛选条件"
  # 整段筛选（从 [.workflow_runs[] 到 sort_by … | last）两边逐行一样：多加、少一条、换个顺序都算不一样
  jqpart() { awk 'index($0, "[.workflow_runs[]") { on = 1 } on { sub(/^[[:space:]]*(--jq[[:space:]]*\047)?/, ""); print } on && index($0, "| sort_by(.created_at) | last") { exit }'; }
  local mine theirs
  mine=$(sed -n '/^main_green() {$/,/^}$/p' "$SELF" | jqpart); theirs=$(jqpart < scripts/merge-pr.sh)
  [ -n "$mine" ] && [ "$mine" = "$theirs" ] && [ "$(wc -l <<<"$mine" | tr -d ' ')" = 5 ] \
    && ok "挑 main 上哪一轮全量：整段筛选和 scripts/merge-pr.sh 逐行一样（5 行）" || no "挑 main 上哪一轮全量：整段筛选和 scripts/merge-pr.sh 不一样了"
  want "on + 夜间 + 账上有 → 不跳过" schedule refs/heads/main on false 11
  want "on + 手动触发 + 账上有 → 不跳过" workflow_dispatch refs/heads/main on false 11
  want "on + push 到别的分支 + 账上有 → 不跳过" push refs/heads/other on false 11
  want "dryrun + PR + 账上有 → 不跳过（只记录）" pull_request refs/pull/9/merge dryrun false 11
  grep -q "空跑模式：转正后这一轮会跳过" "$d/sum.md" && ok "空跑时摘要写「转正后会跳过」" || no "空跑时摘要没写「转正后会跳过」"
  grep -q "^去重记录：switch=dryrun event=pull_request fp=[0-9a-f]\{32\} hit=11 skip=false$" "$d/chk.err" && ok "日志里有一行固定格式的去重记录" || no "日志里没有去重记录"
  want "dryrun + push main + 账上有 → 不跳过" push refs/heads/main dryrun false 11
  want "dryrun + 夜间 + 账上有 → 不跳过，但查了账" schedule refs/heads/main dryrun false 11
  grep -q "这类触发（schedule）永远不跳过，照常跑" "$d/sum.md" && ok "夜间的摘要写明不跳过" || no "夜间的摘要没写不跳过"
  : > "$FAKE_LOG"; want "off + PR + 账上有 → 不跳过，也不查账" pull_request refs/pull/9/merge off false ""
  [ ! -s "$FAKE_LOG" ] && ok "off 时没有调 API" || no "off 时还是调了 API"
  want "不认识的开关当作 off" pull_request refs/pull/9/merge yes false ""
  FAKE_ARTS='{"artifacts":[]}'
  want "on + PR + 账上没有 → 不跳过" pull_request refs/pull/9/merge on false ""
  FAKE_ARTS="{\"artifacts\":[$(art 2026-12-08T01:00:00Z false 11)]}"
  FAKE_FAIL=arts want "on + PR + API 出错 → 不跳过" pull_request refs/pull/9/merge on false ""
  FAKE_RUN_11=$(run_json completed '"failure"' .github/workflows/ios.yml o/r o/r)
  want "on + PR + 那轮没通过核实 → 不跳过" pull_request refs/pull/9/merge on false ""
  FAKE_RUN_11="$good"
  # 账的内容
  chk pull_request refs/pull/9/merge dryrun >/dev/null
  x=$(sed -n 's/^指纹 //p' "$d/entry/fingerprint.txt")
  [ "$x" = "$(fpg)" ] && grep -q "^ios " "$d/entry/fingerprint.txt" && grep -q "^xcode 假 1.0$" "$d/entry/fingerprint.txt" && [ "$(wc -l < "$d/entry/manifest.txt" | tr -d ' ')" = 5 ] \
    && ok "账的内容：指纹原文 + 文件清单" || no "账的内容不对"
  grep -q "fp=$x " <<<"$(chk pull_request refs/pull/9/merge dryrun)" && ok "输出的 fp 就是账里的指纹" || no "输出的 fp 和账里的不一样"
  # 算不出指纹：不跳过、fp 为空（工作流据此不记账）、退出 0
  echo dirty > "$g/ios/App/A.swift"
  x=$(chk pull_request refs/pull/9/merge on) && [ "$x" = "fp= hit_run= skip=false " ] && ok "算不出指纹 → 不跳过、fp 为空、退出 0" || no "算不出指纹时得到「${x}」"
  gitc checkout -q -- ios/App/A.swift

  # ---- 工作流里的接法 ----
  local w=.github/workflows/ios.yml sw
  sw=$(sed -n 's/^[[:space:]]*IOS_DEDUP:[[:space:]]*\([a-z]*\).*$/\1/p' "$w" | head -1)
  case "$sw" in off|dryrun|on) ok "工作流里的开关 IOS_DEDUP 是「${sw}」" ;; *) no "工作流里读不到 IOS_DEDUP（读到「${sw}」）" ;; esac
  grep -q "name: ${ART_PREFIX}\${{ steps.fp.outputs.fp }}" "$w" && ok "记账的产物名是 ${ART_PREFIX}<指纹>" || no "工作流里记账的产物名不对"
  grep -q "actions: read" "$w" && ok "工作流有 actions: read 权限（查账要用）" || no "工作流没有 actions: read 权限"
  # 取一个步骤的原文：从「      - name: <开头>」到下一个「      - 」之前
  step() { awk -v n="$1" 'index($0, "      - name: " n) == 1 { on = 1; print; next } on && /^      - / { exit } on { print }' "$w"; }
  line_of() { awk -v n="$1" 'index($0, "      - name: " n) == 1 { print NR; exit }' "$w"; }
  local fps rec
  fps=$(step "输入指纹和账"); rec=$(step "记账")
  [ -n "$fps" ] && [ -n "$rec" ] && ok "工作流里有「输入指纹和账」「记账」两步" || no "工作流里找不到「输入指纹和账」或「记账」"
  # 什么时候往账上写：只在全量、前面每一步都成功、指纹算出来了的时候。这一行写错（比如选测也记、失败也记）将来就是漏测
  grep -qxF "        if: success() && steps.pick.outputs.mode == 'full' && steps.fp.outputs.fp != '' && steps.fp.outputs.skip != 'true'" <<<"$rec" \
    && ok "记账的条件：success() + 全量 + 有指纹 + 这一轮没被跳过（原文一字不差）" || no "记账一步的 if 条件变了"
  # 指纹一步的输出一共用在 11 处，多一处少一处都要回来看：「记账」2 处（if 和产物名）、下面七步各 1 个跳过的 if、
  # 「度量」「偶发台账」各 1 处（只用来在被跳过时写一句说明）。别的步骤一旦看 skip / hit_run，就可能少跑东西。
  # 跳过只有一种写法：指纹一步自己成功（outcome）而且 skip 等于 'true' 才不跑。指纹一步出错、超时（哪怕 skip=true 已经写出去）、没输出，七步照常跑
  local skc="steps.fp.outcome == 'success' && steps.fp.outputs.skip == 'true'" n_if=0 n_env=0
  local sk="        if: \${{ !(${skc}) }}"
  # 指纹一步：id 是 fp、全文件只有这一个 id: fp；这一步里只有脚本那一条命令在写 \$GITHUB_OUTPUT（别的命令先写了 skip=true、脚本又中途失败，就会留下一个假的 skip）
  [ "$(grep -cxF '        id: fp' <<<"$fps")" = 1 ] && [ "$(grep -cE '^ +id: *fp *(#.*)?$' "$w")" = 1 ] && ok "「输入指纹和账」一步的 id 是 fp，全文件只有这一个" || no "id: fp 不在「输入指纹和账」一步上，或者不止一个"
  [ "$(grep -c 'GITHUB_OUTPUT' <<<"$(grep -v '^ *#' <<<"$fps")")" = 1 ] && [ "$(awk 'on { n++ } /^        run: \|$/ { on = 1 } END { print n + 0 }' <<<"$fps")" = 2 ] \
    && ok "指纹一步的脚本只有一条命令（两行），只有它在写 \$GITHUB_OUTPUT" || no "指纹一步的脚本多了别的命令，或者不止一处写 \$GITHUB_OUTPUT"
  # 换一种写法（steps['fp']、steps[\"fp\"]）下面的计数数不到，所以整个工作流不许用方括号取步骤
  ! grep -v '^ *#' "$w" | grep -q 'steps\[' && ok "工作流里没有用方括号取步骤输出的写法（steps['…']）" || no "工作流里出现了 steps[…] 的写法（下面的计数数不到它）"
  [ "$(grep -c 'steps\.fp\.outputs\.' "$w")" = 11 ] && [ "$(grep -c 'steps\.fp\.outputs\.' <<<"$rec")" = 2 ] && ! grep -q 'steps\.fp\.' <<<"$(grep -v 'steps\.fp\.outputs\.' "$w")" \
    && ok "指纹一步的输出一共用在 11 处（记账 2、七步的跳过条件、度量和偶发台账各 1）" || no "用到指纹一步输出的地方不是 11 处（多了少了都可能少跑东西）"
  n_if=$(grep -cF -- "if: \${{ !(${skc})" "$w"); n_env=$(grep -cxF -- "          DEDUP_SKIP: \${{ ${skc} }}" "$w")
  [ "$n_if" = 7 ] && [ "$n_env" = 2 ] && [ "$(grep -cF -- "$skc" "$w")" = 9 ] && [ "$(grep -c 'steps\.fp\.outputs\.skip' "$w")" = 10 ] && [ "$(grep -c 'steps\.fp\.outcome' "$w")" = 9 ] \
    && ! grep -q "steps\.fp\.outputs\.hit_run\|steps\.fp\.conclusion" "$w" \
    && ok "看 skip 的地方：七步的 if 和两段说明的环境变量都是「指纹一步成功 && skip == 'true'」这一种写法，另加记账的 if；没有步骤看 hit_run" || no "工作流里看 skip 的写法变了（${n_if} 处 if、${n_env} 处环境变量）"
  for x in "xcodegen" "建本次专用模拟器" "先启动模拟器" "xcodebuild test" "Release 构建检查" "Beta 构建检查"; do
    x=$(step "$x"); f2=$(sed -n '1s/^      - name: //p' <<<"$x")
    [ "$(grep -c '^        if:' <<<"$x")" = 1 ] && [ "$(sed -n 2p <<<"$x")" = "$sk" ] && ok "「${f2}」一步：只有一个 if，就是「没被跳过」" || no "「${f2}」一步的 if 不是正好一个「没被跳过」"
  done
  x=$(step "选测：核对选中的 UI 测试真的跑了")
  [ "$(grep -c '^        if:' <<<"$x")" = 1 ] && [ "$(sed -n 2p <<<"$x")" = "        if: \${{ !(${skc}) && steps.pick.outputs.mode == 'select' }}" ] && ok "「核对选中的测试」一步：没被跳过、而且是选测时才跑" || no "「核对选中的测试」一步的 if 变了"
  # 被跳过时清理一步照样能过：没有 UDID 时 sim-destroy.sh 直接退出 0
  x=$("$BASH" ios/scripts/sim-destroy.sh "" 2>&1) && grep -qF "没有 UDID" <<<"$x" && ok "没建模拟器时（被跳过的那一轮）清理脚本退出 0" || no "没有 UDID 时清理脚本出错"
  # 度量、偶发台账在被跳过时写一句说明就结束，不去读上一轮可能留下的日志。管住「读」的是下面「被跳过的那一支一字不差」那条；
  # 再把这两步的脚本真跑一遍（假的 ios-summary.sh / ios-flaky.sh，只记「被调了」）：被跳过时退出 0、不调脚本、上一轮日志的内容没进输出和摘要；没被跳过时照旧调
  local rs="$d/runstep" rc called
  for x in "度量" "偶发台账"; do
    f2="$x"; x=$(step "$x")
    grep -qxF '        if: always()' <<<"$x" && grep -qxF '        continue-on-error: true' <<<"$x" && ok "「${f2}」一步：总是跑、出错不影响红绿" || no "「${f2}」一步缺 always() 或 continue-on-error"
    rm -rf "$rs"; mkdir -p "$rs/scripts/ci"
    printf '#!/usr/bin/env bash\necho called >> "%s/called"\necho 假脚本的输出\n' "$rs" > "$rs/scripts/ci/ios-summary.sh"
    cp "$rs/scripts/ci/ios-summary.sh" "$rs/scripts/ci/ios-flaky.sh"; chmod +x "$rs/scripts/ci/"*.sh
    # 这一步的写法只许是这样：步骤里的键都在白名单里（不许 shell:、不许别的键），env 里只有列出来的变量（不许 BASH_ENV 之类），
    # run: 只有一个、就写成「run: |」、而且是最后一个键。不然下面取出来的脚本可能不是 GitHub 真正执行的那段（引号多行字符串里藏一行假的 run: | 之类）
    local hdr bad_hdr
    hdr=$(awk '/^        run: \|$/ { exit } NR > 1 { print }' <<<"$x")
    bad_hdr=$(grep -vxE '        (if: always\(\)|continue-on-error: true|working-directory: \.|timeout-minutes: [0-9]+|env:)|          (DEDUP_SKIP|GH_TOKEN|FLAKY_ISSUE|RUN_URL|WHERE): .*' <<<"$hdr" || true)
    [ "$(grep -c '^        run:' <<<"$x")" = 1 ] && grep -qxF '        run: |' <<<"$x" && [ -z "$bad_hdr" ] \
      && [ -z "$(awk 'on && /^        [^ ]/ { print } /^        run: \|$/ { on = 1 }' <<<"$x")" ] \
      && ok "「${f2}」一步：键都在白名单里、env 只有列出的变量、只有一个 run: |、而且是最后一个键" \
      || no "「${f2}」一步的写法超出了白名单（多了键或 env 变量、run: 不止一个或不是「run: |」、run: 后面还有键）：$(printf '%s' "$bad_hdr" | head -3 | tr '\n' '|')"
    # 取 run: | 后面的脚本，去掉 10 格缩进；脚本里不许有 ${{ }}（值都经环境变量传）
    awk 'on && /^      - / { exit } on { sub(/^          /, ""); print } /^        run: \|$/ { on = 1 }' <<<"$x" | sed 's/\${{ steps\.pick\.outputs\.mode }}/full/' > "$rs/run.sh"
    [ -s "$rs/run.sh" ] && ! grep -qF '${{' "$rs/run.sh" || { no "「${f2}」一步的脚本取不出来，或里面还有没处理的 \${{ }}"; continue; }
    # 被跳过的那一支一字不差：脚本头四行就是「if 被跳过 → 写一句说明（度量另删掉时间记录）→ exit 0 → fi」，前面、里面都不许多任何命令。
    # 这一条管住「被跳过时读日志」这一整类（先 test 再读、读别的路径、换个命令读……），下面的真跑只是再从行为上验证一次
    local want4
    case "$f2" in
      度量) want4='if [ "$DEDUP_SKIP" = true ]; then
  echo "这一轮没有跑测试（同一份输入已经全量通过，见上面「输入指纹」一段），没有耗时可列。" | tee -a "$GITHUB_STEP_SUMMARY"
  rm -f "${PHASES:-}"; exit 0
fi' ;;
      *) want4='if [ "$DEDUP_SKIP" = true ]; then
  echo "偶发台账：这一轮没有跑测试（同一份输入已经全量通过），没有可记的；被引用的那一轮自己记过。" | tee -a "$GITHUB_STEP_SUMMARY"
  exit 0
fi' ;;
    esac
    [ "$(head -4 "$rs/run.sh")" = "$want4" ] && ok "「${f2}」一步：被跳过的那一支一字不差，只写一句说明就退出（之前、之中没有别的命令）" || no "「${f2}」一步被跳过的那一支变了（或前面多了命令）：$(head -4 "$rs/run.sh" | tr '\n' '|')"
    # 再从行为上验证一次：上一轮留下的日志是普通文件，内容是一个记号；被跳过时退出 0、不调脚本、记号不出现在输出和摘要里
    # （上面一字不差的那条才是管住「被跳过时读日志」这一类的；这里不用命名管道之类的花样，免得把自检卡住）
    local mark="上一轮的日志-$$-记号"
    runit() { ( cd "$rs" && rm -f called sum.md && DEDUP_SKIP="$1" RUNNER_TEMP="$rs" GITHUB_STEP_SUMMARY="$rs/sum.md" PHASES="$rs/phases.txt" FLAKY_ISSUE=1 RUN_URL=u WHERE=w "$BASH" -e run.sh > out.txt 2>&1 ); }
    echo "$mark" > "$rs/xcodebuild.log"
    rc=0; runit true || rc=$?
    [ $rc -eq 0 ] && [ ! -e "$rs/called" ] && grep -qF "这一轮没有跑测试" "$rs/sum.md" 2>/dev/null && ! grep -qF "$mark" "$rs/sum.md" "$rs/out.txt" \
      && ok "「${f2}」一步真跑一遍：被跳过时退出 0、不调脚本、上一轮日志的内容没进输出和摘要、摘要里写一句说明" \
      || no "「${f2}」一步在被跳过时：退出码 ${rc}，$([ -e "$rs/called" ] && echo 调了脚本 || echo 没调脚本)，$(grep -qF "$mark" "$rs/sum.md" "$rs/out.txt" 2>/dev/null && echo 上一轮日志的内容进了输出或摘要 || echo 日志内容没漏出来)，摘要「$(cat "$rs/sum.md" 2>/dev/null)」"
    for called in false ""; do
      rc=0; runit "$called" || rc=$?
      [ $rc -eq 0 ] && [ "$(wc -l < "$rs/called" 2>/dev/null | tr -d ' ')" = 1 ] && grep -qF "假脚本的输出" "$rs/sum.md" 2>/dev/null \
        && ok "「${f2}」一步真跑一遍：没被跳过（DEDUP_SKIP=「${called}」）时照旧调脚本、输出进摘要" || no "「${f2}」一步在没被跳过（DEDUP_SKIP=「${called}」）时没有照旧调脚本（退出码 ${rc}）"
    done
  done
  rm -rf "$rs"
  [ "$(tail -1 <<<"$fps")" = '            --entry-dir "$RUNNER_TEMP/ios-ledger-${{ github.run_id }}-${{ github.run_attempt }}" --summary "$GITHUB_STEP_SUMMARY" >> "$GITHUB_OUTPUT"' ] \
    && ok "指纹一步的结果写进 \$GITHUB_OUTPUT（不然永远记不上账，空跑攒不出样本）" || no "指纹一步的最后一行变了（结果没有写进 \$GITHUB_OUTPUT？）"
  grep -qE '^        timeout-minutes: [1-5]( |$)' <<<"$fps" && grep -qE '^        timeout-minutes: [1-9]$' <<<"$rec" && ok "指纹、记账两步都有分钟级的超时（卡住不会拖到整轮超时）" || no "指纹或记账一步没有超时"
  [ "$(grep -c '^        if:' <<<"$rec")" = 1 ] && ok "记账一步只有一个 if" || no "记账一步的 if 不是正好一个"
  grep -qxF "        continue-on-error: true" <<<"$rec" && ok "记账一步出错不影响红绿" || no "记账一步没有 continue-on-error: true"
  grep -qxF "        continue-on-error: true" <<<"$fps" && ok "指纹一步出错不影响红绿" || no "指纹一步没有 continue-on-error: true"
  ! grep -q '^        if:' <<<"$fps" && ok "指纹一步没有 if（每轮都算）" || no "指纹一步多了 if"
  grep -qF -- '--switch "$IOS_DEDUP"' <<<"$fps" && [ "$(grep -c 'IOS_DEDUP' "$w")" = 3 ] && ok "开关只有一处定义，原样传给脚本" || no "开关不是原样传给脚本（或工作流里 IOS_DEDUP 出现的次数变了）"
  grep -qF -- '--event "$EVENT" --ref "$REF"' <<<"$fps" && grep -qxF '          EVENT: ${{ github.event_name }}' <<<"$fps" && grep -qxF '          REF: ${{ github.ref }}' <<<"$fps" \
    && ok "触发方式和 ref 经环境变量传给脚本" || no "触发方式或 ref 不是经环境变量传的"
  grep -qxF '          path: ${{ runner.temp }}/ios-ledger-${{ github.run_id }}-${{ github.run_attempt }}' <<<"$rec" \
    && grep -qF -- '--entry-dir "$RUNNER_TEMP/ios-ledger-${{ github.run_id }}-${{ github.run_attempt }}"' <<<"$fps" \
    && ok "记账传的就是指纹一步写的那个目录" || no "记账传的目录和指纹一步写的不是同一个"
  # 记账必须排在三道检查之后、清理之前
  local l_rec l_x l_rel l_beta l_clean l_fp l_gen
  l_rec=$(line_of "记账"); l_x=$(line_of "xcodebuild test"); l_rel=$(line_of "Release 构建检查"); l_beta=$(line_of "Beta 构建检查")
  l_clean=$(line_of "清理自己建的模拟器"); l_fp=$(line_of "输入指纹和账"); l_gen=$(line_of "xcodegen")
  [ -n "$l_rec" ] && [ -n "$l_x" ] && [ -n "$l_rel" ] && [ -n "$l_beta" ] && [ -n "$l_clean" ] && [ -n "$l_fp" ] && [ -n "$l_gen" ] \
    && [ "$l_x" -lt "$l_rel" ] && [ "$l_rel" -lt "$l_beta" ] && [ "$l_beta" -lt "$l_rec" ] && [ "$l_rec" -lt "$l_clean" ] \
    && ok "记账排在 xcodebuild test、Release 检查、Beta 检查之后，清理之前" || no "记账一步的位置不对"
  [ -n "$l_fp" ] && [ -n "$l_gen" ] && [ "$l_fp" -lt "$l_gen" ] && ok "指纹在 xcodegen 之前算（工作区还是干净的检出）" || no "指纹一步不在 xcodegen 之前"
  # 三道检查必须真的跑、真的能红：if 只有「没被跳过」那一个（上面核对过）、没有 continue-on-error、没有 always()，判红绿的那条命令还在。
  # 少了任何一样，一轮「全量」就可能没测全却 success，然后被记上账
  for x in "xcodegen" "建本次专用模拟器" "先启动模拟器" "xcodebuild test" "Release 构建检查" "Beta 构建检查"; do
    x=$(step "$x"); f2=$(sed -n '1s/^      - name: //p' <<<"$x")
    [ -n "$x" ] || { no "工作流里找不到这一步"; continue; }
    grep -q "continue-on-error\|always()" <<<"$x" && no "「${f2}」一步带了 continue-on-error 或 always()" || ok "「${f2}」一步失败会让记账的 success() 为假"
  done
  x=$(step "xcodebuild test")
  grep -qF 'NSUnbufferedIO=YES xcodebuild test \' <<<"$x" && grep -qxF '          grep -q "\*\* TEST SUCCEEDED \*\*" "$RUNNER_TEMP/xcodebuild.log"' <<<"$x" \
    && [ "$(tail -1 <<<"$x")" = '          grep -q "\*\* TEST SUCCEEDED \*\*" "$RUNNER_TEMP/xcodebuild.log"' ] \
    && ok "xcodebuild test 一步：跑 xcodebuild test，最后一条命令是核对 TEST SUCCEEDED" || no "xcodebuild test 一步的命令或判红绿的那一行变了"
  # 全量时不带 -only-testing：参数只在 select 模式下加
  grep -qxF '          if [ "${{ steps.pick.outputs.mode }}" = select ]; then' <<<"$x" && [ "$(grep -c 'only-testing' <<<"$x")" = 1 ] \
    && ok "xcodebuild test 一步：只有选测模式才加 -only-testing" || no "xcodebuild test 一步里 -only-testing 的条件变了"
  step "Release 构建检查" | grep -q '^          scripts/release-check.sh "\${{ steps.sim.outputs.udid }}"' && ok "Release 检查一步调 release-check.sh" || no "Release 检查一步不调 release-check.sh 了"
  step "Beta 构建检查" | grep -q '^          scripts/release-check.sh --config Beta "\${{ steps.sim.outputs.udid }}"' && ok "Beta 检查一步调 release-check.sh --config Beta" || no "Beta 检查一步不调 release-check.sh --config Beta 了"
  # 整个 job 没有 continue-on-error，也没有 job 级的 if
  ! grep -q '^    continue-on-error:\|^    if:' "$w" && ok "ios-ci 这个 job 没有 job 级的 if / continue-on-error" || no "ios-ci 这个 job 带了 job 级的 if 或 continue-on-error"
  # 「全量」这个说法只有一个来源：选测一步输出的 mode；非 PR 触发一律 FULL
  x=$(step "选测")
  grep -qxF '          if [ "$(head -1 "$list")" = FULL ]; then mode=full; else mode=select; fi' <<<"$x" && grep -qxF '            echo FULL > "$list"' <<<"$x" \
    && ok "mode=full 只在选测结果是 FULL 时给出" || no "选测一步里 mode 的算法变了"
  rm -rf "$d"
  [ $fail -eq 0 ] || exit 1
}

usage() { sed -n '2,32p' "$SELF" >&2; exit 2; }
case "${1:-}" in
  --self-test) self_test ;;
  --print) doc=$(fp_doc); printf '%s\n' "$doc"; echo "指纹 $(printf '%s\n' "$doc" | fp_of)" ;;
  --lookup) lookup "${2:?}" ;;
  --main-green) main_green ;;
  --changed-since) changed_since "${2:?}" ;;
  --baseline)
    [ "${2:-}" = --branch ] && [ "${4:-}" = --out ] || usage
    baseline "${3:-}" "${5:?}" ;;
  --check)
    shift; event="" ref="" sw="" dir="" sum=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --event) event="${2:-}"; shift 2 ;;
        --ref) ref="${2:-}"; shift 2 ;;
        --switch) sw="${2:-}"; shift 2 ;;
        --entry-dir) dir="${2:?}"; shift 2 ;;
        --summary) sum="${2:-}"; shift 2 ;;
        *) usage ;;
      esac
    done
    [ -n "$dir" ] || usage
    check "$event" "$ref" "$sw" "$dir" "$sum" ;;
  *) usage ;;
esac
