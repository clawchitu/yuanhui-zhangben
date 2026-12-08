#!/usr/bin/env bash
# iOS CI 选测：按 PR 改动的路径和 scripts/ci/ios-test-map.txt，决定 PR 上跑全量还是只跑一部分。
#
# 用法（在仓库根下）：
#   scripts/ci/ios-select-tests.sh --base <SHA> --head <SHA>   用 git diff base...head 的文件列表
#       后面可以再加 --incremental-branch <PR 的分支名> --baseline-dir <临时目录> [--note <文件>]（增量基线）：
#       按 PR 起点算出来是全量时，再看这个分支上有没有一轮「全量通过并记了账」的运行（scripts/ci/ios-fingerprint.sh --baseline）；
#       有，就改用「相对那一轮改了哪些文件」来选。那一轮测过的东西不用因为 PR 早先碰过公共层再整轮重来。
#       按起点算本来就不是全量的，一律照旧，不看基线。找不到基线、任何一步出错，也照旧（全量）。
#   scripts/ci/ios-select-tests.sh --files <文件>              文件列表从文件里读（一行一个路径，- 表示标准输入）
#   scripts/ci/ios-select-tests.sh --self-test                 用几组典型改动检查规则（改了映射后跑一下）
# 输出（标准输出）：
#   全量时只有一行 FULL；
#   否则一行一个 xcodebuild -only-testing 的测试标识（单元测试两个 target + 冒烟集 + 选出来的 UI 测试）。
# 为什么这么选，写在标准错误里（CI 日志里看得到）。
# 映射里写的测试类 / 方法在 ios/UITests 里找不到时退出码 2（防止改名后静默少跑）。
# 兼容 macOS 自带的 bash 3.2（没有关联数组、mapfile）。变量后面紧跟中文时一律写成 ${变量}（bash 3.2 在 UTF-8 locale 下的毛病）。
set -euo pipefail
set -f   # 规则里的 * 是给 [[ == ]] 用的模式，不让 shell 当成文件名展开
cd "$(dirname "$0")/../.."
SELF="$PWD/scripts/ci/$(basename "$0")"
FP="${IOS_FP_SCRIPT:-$PWD/scripts/ci/ios-fingerprint.sh}"   # 自检时换成假的
MAP="${IOS_TEST_MAP:-scripts/ci/ios-test-map.txt}"
UITESTS=ios/UITests
UI_TARGET=YuanhuiZhangbenUITests
UNIT_TARGETS="YuanhuiZhangbenTests ShopCoreTests"

say() { echo "选测：$*" >&2; }

# 读映射：去掉注释和空行，每行「类型 字段...」
rules() { sed -e 's/#.*$//' -e 's/[[:space:]]*$//' "$MAP" | grep -v '^[[:space:]]*$' || true; }

# 测试写法统一成 YuanhuiZhangbenUITests/类[/方法]
norm() { case "$1" in "$UI_TARGET"/*) echo "$1" ;; *) echo "$UI_TARGET/$1" ;; esac; }

# 检查一个 UI 测试（类或类/方法）在 ios/UITests 里存在
test_exists() {
  local id="${1#"$UI_TARGET"/}" cls meth
  cls="${id%%/*}"
  meth=""
  [ "$cls" != "$id" ] && meth="${id#*/}"
  grep -qE "class[[:space:]]+$cls[[:space:]]*:" -r --include="*.swift" "$UITESTS" || return 1
  if [ -n "$meth" ]; then
    grep -qE "func[[:space:]]+$meth[[:space:]]*\(" -r --include="*.swift" "$UITESTS" || return 1
  fi
  return 0
}

validate_map() {
  local bad=0 kind rest t
  while read -r kind rest; do
    case "$kind" in
      smoke) set -- $rest ;;
      ui) set -- $rest; shift ;;
      full|none) continue ;;
      *) echo "映射里有不认识的类型「${kind}」：$kind $rest" >&2; bad=1; continue ;;
    esac
    for t in "$@"; do
      test_exists "$(norm "$t")" || { echo "映射里的测试找不到（改名或删了？）：$t" >&2; bad=1; }
    done
  done <<<"$(rules)"
  [ $bad -eq 0 ] || exit 2
}

# 路径是否匹配模式（* 跨目录）
matches() { local f="$1" pat="$2"; [[ "$f" == $pat ]]; }

# 主逻辑：标准输入是改动的文件列表
select_tests() {
  local files f kind rest pat t matched is_none full=0 picked="" cls
  files=$(grep -v '^[[:space:]]*$' || true)
  local all_rules
  all_rules=$(rules)
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    # 路径里有制表符、换行、引号、反斜杠时 git 会给整行加引号并转义（"ios/a\tb.swift"），下面的规则匹配不上；不猜，直接全量
    case "$f" in \"*) say "${f} 是 git 加了引号转义的路径，没法可靠匹配规则 → 全量"; full=1; continue ;; esac
    case "$f" in ios/*|contracts/*|scripts/ci/*|.github/workflows/ios.yml) ;; *) continue ;; esac
    matched=0
    is_none=0
    while read -r kind pat rest; do
      case "$kind" in
        full)
          if matches "$f" "$pat"; then say "$f 命中全量规则 $pat → 全量"; full=1; matched=1; fi ;;
        ui)
          if matches "$f" "$pat"; then
            matched=1
            for t in $rest; do picked="$picked $(norm "$t")"; done
            say "$f → $rest"
          fi ;;
        none)
          if matches "$f" "$pat"; then matched=1; is_none=1; fi ;;
      esac
    done <<<"$all_rules"
    # 改了 UI 测试文件本身：文件名就是类名的，跑这个类；共用的辅助文件 → 全量
    # 命中 none 的测试文件（联调、Release 检查：CI 里本来就跳过）不自动选
    [ $is_none -eq 1 ] || case "$f" in
      "$UITESTS"/*.swift)
        cls=$(basename "$f" .swift)
        if [ ! -f "$f" ]; then
          say "$f 删掉了，不用跑"; matched=1
        elif grep -qE "class[[:space:]]+$cls[[:space:]]*:" "$f"; then
          say "$f → ${cls}（改了测试本身）"; picked="$picked $UI_TARGET/$cls"; matched=1
        else
          say "$f 不是以类名命名的测试文件（共用辅助代码？）→ 全量"; full=1; matched=1
        fi ;;
    esac
    if [ $matched -eq 0 ]; then
      say "$f 没在 $MAP 里登记 → 全量（新目录请在映射里补一条规则）"; full=1
    fi
  done <<<"$files"

  if [ $full -eq 1 ]; then
    echo FULL
    return
  fi
  local smoke
  smoke=$(awk '$1=="smoke"{print $2}' <<<"$all_rules")
  for t in $smoke; do picked="$picked $(norm "$t")"; done
  # 去重；整类已选时去掉同类的单条方法
  local uniq classes out=""
  uniq=$(tr ' ' '\n' <<<"$picked" | grep -v '^$' | sort -u)
  classes=$(grep -vE "^$UI_TARGET/[^/]+/" <<<"$uniq" || true)
  for t in $uniq; do
    case "$t" in
      "$UI_TARGET"/*/*)
        cls="${t%/*}"
        if grep -qxF "$cls" <<<"$classes"; then continue; fi ;;
    esac
    out="$out$t"$'\n'
  done
  for t in $UNIT_TARGETS; do echo "$t"; done
  printf '%s' "$out"
}

# 跨目录引用核对：文件 A 里定义的（非 private）顶层类型被 B 目录用到，改 A 时选出的测试必须包含改 B 时选出的测试
# （A、B 取 ios/App/Features/*、App/Scanner、App/Net、ShopCore/Sources/ShopCore/*；按类型名 grep，注释里同名也算，宁可多报）
# （A 是全量的不用核；B 是全量的也不核，见下）。漏了就是「改了 A，用它的 B 页面坏了，PR 上测不出来」。
# dir_of 文件 目录...：输出文件所在的那个目录（列表里第一个是它前缀的）
dir_of() {
  local f="$1" x; shift
  for x in "$@"; do
    case "$f" in
      "$x"/*) echo "$x"; return 0 ;;
    esac
  done
}

cross_dir_check() {
  local root base dirs files f d t u bad=0 ta tb x
  root=$(git rev-parse --show-toplevel 2>/dev/null || pwd); base="$root/ios"
  [ -d "$base/App/Features" ] || { echo "  [跳过] 跨目录引用核对：找不到 ios/App/Features"; return 0; }
  echo "跨目录引用核对："
  # 本脚本关了通配（set -f），目录用 find 列：App 下的页面、扫码层、网络层，ShopCore 的各个模块
  dirs=$(cd "$base" && { find App/Features ShopCore/Sources/ShopCore -mindepth 1 -maxdepth 1 -type d; find App/Scanner App/Net -maxdepth 0 -type d; } 2>/dev/null | sort)
  [ "$(grep -c '^App/Features/' <<<"$dirs")" -ge 5 ] && [ "$(grep -c '^ShopCore/' <<<"$dirs")" -ge 5 ] \
    || { echo "  [错] 跨目录引用核对：没列出 App/Features 或 ShopCore 下的目录"; return 1; }
  # 按文件核（Net 这类目录只有按文件写的规则）：改这个文件选出的测试，必须包含其他目录里用到它的顶层类型的文件选出的测试
  files=$(cd "$base" && find $dirs -name '*.swift' -type f | sort)
  for f in $files; do
    d=$(dir_of "$f" $dirs)
    ta=$(printf 'ios/%s\n' "$f" | select_tests 2>/dev/null)
    [ "$ta" = FULL ] && continue
    for t in $(grep -hoE '^(@MainActor )?((public|final|internal) )*(struct|class|enum|protocol|actor) [A-Z][A-Za-z0-9]+' "$base/$f" | awk '{print $NF}' | sort -u); do
      # 引用方也按文件取（Net 这类只有按文件规则的目录，按目录探针会是 FULL 而被跳过，PR #73 第 3 轮评审）
      for u in $(cd "$base" && grep -rlw --include='*.swift' "$t" $dirs | grep -v "^$d/" | sort -u); do
        tb=$(printf 'ios/%s\n' "$u" | select_tests 2>/dev/null)
        # 用它的文件本身改了就跑全量（Navigation 引用每个页面、AppServices 这类公共层）：
        # 页面接到导航上由冒烟集的「每页打开一次」兜着（每条路由开得出真页面），不要求页面全量
        [ "$tb" = FULL ] && continue
        # 缺的：B 的测试里不在 A 里的（A 选了整个类，就算包含这个类的单条方法）
        x=$(while IFS= read -r y; do
              grep -qxF "$y" <<<"$ta" || grep -qxF "${y%/*}" <<<"$ta" || echo "$y"
            done <<<"$tb")
        [ -z "$x" ] || { echo "  [错] $u 用了 $f 的 ${t}，改它时缺 $(tr '\n' ' ' <<<"$x")"; bad=1; }
      done
    done
  done
  [ $bad -eq 0 ] && echo "  [对] 各文件的规则包含了引用它的文件的测试（App 页面、扫码层、网络层、ShopCore 模块）"
  return $bad
}

# 「每页打开一次」的路由清单和 App 的 Route 枚举逐条对照（界面测试进程读不到 App 的类型，清单是抄的）。
# 参数：仓库根（自检里拿临时目录造反例用）。两边任何一边读不出来都算错，不当成「没有差别」。
route_list_check() {
  local root="${1:-}" rf tf a b d
  [ -n "${root}" ] || root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
  rf="${root}/ios/App/Features/Navigation/Route.swift"; tf="${root}/ios/UITests/EveryPageOpensUITests.swift"
  [ -f "${rf}" ] && [ -f "${tf}" ] || { echo "  [错] 路由清单核对：找不到 Route.swift 或 EveryPageOpensUITests.swift"; return 1; }
  # enum Route 里的全部 case。不数花括号（字符串里的花括号会把深度数错）：枚举从「enum Route」那一行到第一个顶格的「}」为止，
  # 这一段里凡是「case 名字」开头的行都是枚举成员（switch 里对 Route 取值的 case 都是「case .名字」，以点开头，不算）。
  # 只会多读、不会少读：多读了（枚举里套了别的枚举）→ 两边对不上 → 报错。下面这些写法读不懂，输出 UNPARSED 当错处理：
  # case 行不是「名字[, 名字…]」（关联值、原始值、case let … 之类）；case 不在行首（前面带修饰、和别的语句写在一行）；
  # 块注释；多行字符串（里面可以有一行顶格的「}」）；没找到顶格的「}」。
  a=$(awk '
    !on && /^enum Route[: ]/ { on = 1; next }
    on && /^}/ { closed = 1; exit }
    on {
      line = $0; sub(/\/\/.*/, "", line)
      if (line ~ /\/\*|\*\/|"""/) { print "UNPARSED"; exit }
      if (line ~ /^[[:space:]]*case[[:space:]]+\./) next
      if (line ~ /^[[:space:]]*case[[:space:]]/) {
        t = line; sub(/^[[:space:]]*case[[:space:]]+/, "", t); gsub(/[[:space:]]/, "", t)
        if (t !~ /^[A-Za-z_][A-Za-z0-9_]*(,[A-Za-z_][A-Za-z0-9_]*)*$/) { print "UNPARSED"; exit }
        n = split(t, x, ","); for (i = 1; i <= n; i++) print x[i]
      } else if (line ~ /[^A-Za-z0-9_]case[[:space:]]+[A-Za-z_]/) { print "UNPARSED"; exit }
    }
    END { if (!on || !closed) print "UNPARSED" }' "${rf}" | sort)
  if grep -qx UNPARSED <<<"${a}"; then echo "  [错] 路由清单核对：Route 枚举里有读不懂的写法（case 带关联值 / 原始值 / 修饰、和别的语句写在一行、块注释、多行字符串，或没找到枚举结尾），没法对照"; return 1; fi
  # static let routes: [String] = [ … ] 里的字符串
  b=$(awk '/static let routes: \[String\] = \[/{on=1; next} on && /^[[:space:]]*\]/{exit} on{sub(/\/\/.*/, ""); print}' "${tf}" | grep -oE '"[A-Za-z0-9]+"' | tr -d '"' | sort)
  [ -n "${a}" ] || { echo "  [错] 路由清单核对：Route.swift 里没读出路由"; return 1; }
  [ -n "${b}" ] || { echo "  [错] 路由清单核对：EveryPageOpensUITests.swift 里没读出清单"; return 1; }
  if [ "${a}" != "${b}" ]; then
    d=$(diff <(printf '%s\n' "${a}") <(printf '%s\n' "${b}") | grep -E '^[<>]' | tr '\n' ' ')
    echo "  [错] 路由清单核对：Route 枚举和「每页打开一次」的清单不一样（< 只在 Route 里，> 只在清单里）：${d}"
    return 1
  fi
  # 测试确实是照这份清单逐个打开、看的是 page.<路由>
  grep -q 'for route in Self.routes' "${tf}" && grep -qF '"-uiRoute", route]' "${tf}" && grep -qF 'identifier: "page.\(route)"' "${tf}" \
    || { echo "  [错] 路由清单核对：测试没有照清单逐个用 -uiRoute 打开并看 page.<路由>"; return 1; }
  # 这一道只是按字面找那三段代码：拦不住「代码还在但不断言了」，那种改动靠评审看测试文件的 diff
  echo "  [对] 「每页打开一次」的清单和 Route 枚举一致（$(grep -c . <<<"${a}") 条路由）"
}

# PR 上的选测：标准输入是 PR 起点到 head 的改动文件；参数是增量基线用的分支名、临时目录、说明写到哪
pick_pr() {
  local branch="$1" bdir="$2" notef="$3" res r run url changed res2 n
  res=$(select_tests)
  if [ "$res" != FULL ] || [ -z "$branch" ] || [ -z "$bdir" ]; then printf '%s\n' "$res"; return 0; fi
  # 按起点算是全量，看有没有增量基线
  r=$("$FP" --baseline --branch "$branch" --out "$bdir" 2>/dev/null) || r="MISS 找基线的脚本出错"
  case "$r" in
    HIT\ *) read -r _ run url <<<"$r" ;;
    *) say "增量基线：没有（${r#MISS }）→ 照旧全量"; echo FULL; return 0 ;;
  esac
  [[ "$run" =~ ^[0-9]+$ ]] && [ -s "$bdir/manifest.txt" ] || { say "增量基线：返回的内容不对 → 照旧全量"; echo FULL; return 0; }
  changed=$("$FP" --changed-since "$bdir/manifest.txt" 2>/dev/null) || { say "增量基线：算不出相对 run $run 改了哪些文件 → 照旧全量"; echo FULL; return 0; }
  n=$(grep -c . <<<"$changed" || true)
  say "增量基线：run $run 已全量通过，相对它改了 $n 个文件，按这些文件重新选"
  res2=$(printf '%s\n' "$changed" | select_tests) || { say "增量基线：重新选测出错 → 照旧全量"; echo FULL; return 0; }
  if [ "$res2" = FULL ]; then
    say "增量基线：相对 run $run 的改动仍然命中全量 → 全量"
    [ -z "$notef" ] || echo "按 PR 起点算要跑全量；相对最近一次全量通过的 [run $run]($url) 改了 $n 个文件，仍然命中全量规则，所以还是全量。" > "$notef"
    echo FULL; return 0
  fi
  [ -z "$notef" ] || {
    echo "**增量基线**：按 PR 起点算要跑全量；但 [run $run]($url) 已经把当时那份代码全量测过，相对它只改了 $n 个文件，所以这一轮只补跑和这些文件相关的测试："
    echo
    printf '%s\n' "$changed" | sed 's/^/- `/; s/$/`/'
  } > "$notef"
  printf '%s\n' "$res2"
}

self_test() {
  local fail=0
  # 两种 locale 都跑一遍（bash 3.2 对多字节的处理两边不一样）
  if [ -z "${IOS_SELECT_SELF_TEST_INNER:-}" ]; then
    local loc
    for loc in C en_US.UTF-8; do
      echo "选测脚本自检（LC_ALL=${loc}）："
      IOS_SELECT_SELF_TEST_INNER=1 LC_ALL=$loc "$BASH" "$SELF" --self-test || fail=1
    done
    [ $fail -eq 0 ] && echo "自检通过" || { echo "自检有错"; exit 1; }
    return 0
  fi
  check() { # 描述 期望(FULL|包含的测试|-不包含的测试) 文件...
    local desc="$1" want="$2" got; shift 2
    got=$(printf '%s\n' "$@" | select_tests 2>/dev/null)
    case "$want" in
      FULL) [ "$got" = FULL ] ;;
      NOTFULL) [ "$got" != FULL ] ;;
      -*) [ "$got" != FULL ] && ! grep -qxF "${want#-}" <<<"$got" ;;
      *) grep -qxF "$want" <<<"$got" ;;
    esac && echo "  [对] $desc" || { echo "  [错] ${desc}：期望 ${want}，得到 $(tr '\n' ' ' <<<"$got")"; fail=1; }
  }
  validate_map
  echo "选测规则自检："
  check "只改快过期页 → 不全量" NOTFULL ios/App/Features/Expiry/ExpiryView.swift
  check "只改快过期页 → 跑 S27UITests" "$UI_TARGET/S27UITests" ios/App/Features/Expiry/ExpiryView.swift
  # [决定 2] 开头的两条是「家用全页面遍历不在冒烟集里」的钉子；回滚决定 2 时和映射里的冒烟行一起改（见映射文件里的说明）
  check "[决定 2] 只改快过期页 → 带冒烟的「每页打开一次」" "$UI_TARGET/EveryPageOpensUITests/testFamilyOpensEveryPage" ios/App/Features/Expiry/ExpiryView.swift
  check "[决定 2] 只改快过期页 → 不跑 9 分钟的家用全页面遍历" "-$UI_TARGET/S15UITests/testFamilyTraversalReachesEveryPage" ios/App/Features/Expiry/ExpiryView.swift
  check "改首页 → 跑家用全页面遍历" "$UI_TARGET/S15UITests/testFamilyTraversalReachesEveryPage" ios/App/Features/Home/HomeView.swift
  check "改设置页 → 跑家用全页面遍历" "$UI_TARGET/S15UITests/testFamilyTraversalReachesEveryPage" ios/App/Features/Settings/SettingsView.swift
  check "改设置页里的扫码枪页 → 跑家用全页面遍历" "$UI_TARGET/S15UITests/testFamilyTraversalReachesEveryPage" ios/App/Features/Settings/ScannerStatusView.swift
  # 决定 2 批准的范围是「家用全页面遍历只在全量和改到导航 / 首页 / 设置时跑」：不跑全量的其余改动（页面、ShopCore 的非公共模块、网络层按文件登记的、CI 自己）都不跑遍历，都带「每页打开一次」
  check "改 ShopCore 购物篮（不是页面，也不全量）→ 不跑家用全页面遍历" "-$UI_TARGET/S15UITests/testFamilyTraversalReachesEveryPage" ios/ShopCore/Sources/ShopCore/Basket/PackConversion.swift
  check "改 ShopCore 购物篮 → 带「每页打开一次」" "$UI_TARGET/EveryPageOpensUITests/testFamilyOpensEveryPage" ios/ShopCore/Sources/ShopCore/Basket/PackConversion.swift
  check "改 CI 映射自己 → 不跑家用全页面遍历，带「每页打开一次」" "-$UI_TARGET/S15UITests/testFamilyTraversalReachesEveryPage" scripts/ci/ios-test-map.txt
  check "改 CI 映射自己 → 带「每页打开一次」" "$UI_TARGET/EveryPageOpensUITests/testFamilyOpensEveryPage" scripts/ci/ios-test-map.txt
  check "改首次进入（设置页用它的 DeviceNamePicker）→ 跑家用全页面遍历" "$UI_TARGET/S15UITests/testFamilyTraversalReachesEveryPage" ios/App/Features/Onboarding/OnboardingView.swift
  check "改换购面板（首页直接弹它）→ 跑家用全页面遍历" "$UI_TARGET/S15UITests/testFamilyTraversalReachesEveryPage" ios/App/Features/Redeem/RedeemPanel.swift
  check "只改「每页打开一次」自己 → 跑它" "$UI_TARGET/EveryPageOpensUITests" ios/UITests/EveryPageOpensUITests.swift
  check "只改快过期页 → 单元测试照跑" YuanhuiZhangbenTests ios/App/Features/Expiry/ExpiryView.swift
  check "只改快过期页 → ShopCore 测试照跑" ShopCoreTests ios/App/Features/Expiry/ExpiryView.swift
  check "只改快过期页 → 不跑无关的 S22dUITests" "-$UI_TARGET/S22dUITests" ios/App/Features/Expiry/ExpiryView.swift
  check "改 Route → 全量" FULL ios/App/Features/Navigation/Route.swift
  check "改 AppModel → 全量" FULL ios/App/AppModel.swift
  check "改 Design → 全量" FULL ios/App/Design/Components/Buttons.swift
  check "改 ShopCore Models → 全量" FULL ios/ShopCore/Sources/ShopCore/Models/Models.swift
  check "改 ShopCore 同步 → 全量" FULL ios/ShopCore/Sources/ShopCore/SyncClient/SyncEngine.swift
  check "改契约 → 全量" FULL contracts/openapi.yaml
  check "页面 + Route 一起改 → 全量" FULL ios/App/Features/Expiry/ExpiryView.swift ios/App/Features/Navigation/Route.swift
  check "新功能目录没登记 → 全量" FULL ios/App/Features/Brandnew/BrandnewView.swift
  check "改 UI 测试本身 → 跑这个类" "$UI_TARGET/S24UITests" ios/UITests/S24UITests.swift
  check "改 S23a 的共用桩 → 也跑 S23aHeldUITests" "$UI_TARGET/S23aHeldUITests" ios/UITests/S23aUITests.swift
  check "只改单元测试 → 不全量" NOTFULL ios/AppTests/S27Tests.swift
  check "只改服务端 → 不全量" NOTFULL server/src/app.ts
  check "改 CI 自己 → 不全量" NOTFULL .github/workflows/ios.yml scripts/ci/ios-test-map.txt
  check "改联调测试 → 不选它（CI 里本来就跳过）" "-$UI_TARGET/S27LiveUITests" ios/UITests/S27LiveUITests.swift
  check "改 ReleaseBuildUITests → 不在 Debug 里选它" "-$UI_TARGET/ReleaseBuildUITests" ios/UITests/ReleaseBuildUITests.swift
  check "中文路径在 Navigation 下 → 全量" FULL "ios/App/Features/Navigation/路由.swift"
  check "改首页 → 整类 S15 没选上，只选两条" "-$UI_TARGET/S15UITests" ios/App/Features/Home/HomeView.swift
  check "改扫码层 ScanHub → 全量" FULL ios/App/Scanner/ScanHub.swift
  check "改卖出夹具 SellFixture（进货测试也靠它）→ 跑 S19UITests" "$UI_TARGET/S19UITests" ios/App/Features/Sell/SellFixture.swift
  check "改打折面板（进货、新商品也用）→ 跑 S19UITests" "$UI_TARGET/S19UITests" ios/App/Features/Discount/DiscountPanel.swift
  check "改 PendingModel（配对页也用）→ 跑 S23aHeldUITests" "$UI_TARGET/S23aHeldUITests" ios/App/Features/Pending/PendingModel.swift
  check "任何页面 → 带收银员遍历" "$UI_TARGET/S15UITests/testCashierTraversalNeverReachesFamilyPages" ios/App/Features/Expiry/ExpiryView.swift
  check "改整件换算 PackConversion（进货也用）→ 跑 S19UITests" "$UI_TARGET/S19UITests" ios/ShopCore/Sources/ShopCore/Basket/PackConversion.swift
  check "改商品图缓存（网络层 ProductImages 按文件登记、在用）→ 跑 S19UITests" "$UI_TARGET/S19UITests" ios/ShopCore/Sources/ShopCore/Images/ProductImageDisk.swift
  cross_dir_check || fail=1
  route_list_check || fail=1
  # 反例：真文件抄到临时目录里改坏，核对必须报错（加了路由没进清单、清单多一条、清单读不出、测试不再照清单打开）
  local rr top; rr=$(mktemp -d -t ios-select-routes); top=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
  rl_bad() {
    local desc="$1" file="$2" from="$3" to="$4" want="$5" msg
    mkdir -p "${rr}/ios/App/Features/Navigation" "${rr}/ios/UITests"
    cp "${top}/ios/App/Features/Navigation/Route.swift" "${rr}/ios/App/Features/Navigation/Route.swift"
    cp "${top}/ios/UITests/EveryPageOpensUITests.swift" "${rr}/ios/UITests/EveryPageOpensUITests.swift"
    FROM="${from}" TO="${to}" perl -0pi -e 's/\Q$ENV{FROM}\E/$ENV{TO}/ or die "反例没改到\n"' "${rr}/${file}" 2>/dev/null \
      || { echo "  [错] ${desc}：反例没造出来（文件里找不到要改的那一段）"; fail=1; return; }
    # 不但要报错，还要是为这个原因报的错（want 是报错里该有的字样）：反例造歪了、碰巧因为别的原因红，不算数
    if msg=$(route_list_check "${rr}" 2>&1); then echo "  [错] ${desc}：核对没报错"; fail=1
    elif grep -qF -- "${want}" <<<"${msg}"; then echo "  [对] ${desc} → 核对报错"
    else echo "  [错] ${desc}：报了错，但不是为这个原因（要有「${want}」）：${msg}"; fail=1; fi
  }
  if [ -f "${top}/ios/UITests/EveryPageOpensUITests.swift" ]; then
    rl_bad "Route 加了一条路由、清单没加" ios/App/Features/Navigation/Route.swift "    case pending " $'    case brandNew\n    case pending ' "brandNew"
    rl_bad "Route 在计算属性后面加了一条路由、清单没加" ios/App/Features/Navigation/Route.swift "    func isAllowed(" $'    case brandNew\n\n    func isAllowed(' "brandNew"
    rl_bad "Route 里字符串带右花括号、后面加了一条路由、清单没加" ios/App/Features/Navigation/Route.swift "    var pageId: String {" $'    var example: String { "}" }\n    case brandNew\n\n    var pageId: String {' "brandNew"
    rl_bad "Route 里字符串带左花括号、后面加了一条路由、清单没加" ios/App/Features/Navigation/Route.swift "    var pageId: String {" $'    var example: String { "{{" }\n    case brandNew\n\n    var pageId: String {' "brandNew"
    rl_bad "Route 的最后（所有 switch 之后）加了一条路由、清单没加" ios/App/Features/Navigation/Route.swift $'\n}\n\n/// 根据路由出页面' $'\n    case brandNew\n}\n\n/// 根据路由出页面' "brandNew"
    rl_bad "新路由和别的语句写在一行（读不懂）→ 当错" ios/App/Features/Navigation/Route.swift "    case pending " $'    static let n = 1; case brandNew\n    case pending ' "读不懂的写法"
    rl_bad "Route 里有多行字符串（读不懂）→ 当错" ios/App/Features/Navigation/Route.swift "    var pageId: String {" $'    static let doc = """\n}\n"""\n    var pageId: String {' "读不懂的写法"
    rl_bad "Route 里套了别的枚举（多读了）→ 对不上，当错" ios/App/Features/Navigation/Route.swift "    var pageId: String {" $'    enum Kind { \n        case big\n    }\n    var pageId: String {' "big"
    rl_bad "Route 的 case 带原始值（读不懂）→ 当错，不当一致" ios/App/Features/Navigation/Route.swift "    case pending " '    case pending = "p" ' "读不懂的写法"
    rl_bad "Route 的 case 前面带修饰（读不懂）→ 当错" ios/App/Features/Navigation/Route.swift "    case pending " $'    @available(iOS 18, *) case brandNew\n    case pending ' "读不懂的写法"
    rl_bad "Route 里有块注释（读不懂）→ 当错" ios/App/Features/Navigation/Route.swift "    case pending " $'    /* case old */\n    case pending ' "读不懂的写法"
    rl_bad "清单里少一条路由" ios/UITests/EveryPageOpensUITests.swift '"logout", ' '' "logout"
    rl_bad "清单里多一条 Route 没有的" ios/UITests/EveryPageOpensUITests.swift '"logout", ' '"logout", "nowhere", ' "nowhere"
    rl_bad "清单挪了地方读不出来" ios/UITests/EveryPageOpensUITests.swift 'static let routes: [String] = [' 'static let routes = [' "没读出清单"
    rl_bad "测试不再照清单逐个打开" ios/UITests/EveryPageOpensUITests.swift 'for route in Self.routes {' 'for route in ["sell"] {' "没有照清单逐个"
    rl_bad "测试看的不是 page.<路由>" ios/UITests/EveryPageOpensUITests.swift 'identifier: "page.\(route)"' 'identifier: "page.home"' "没有照清单逐个"
  else
    echo "  [错] 找不到 ios/UITests/EveryPageOpensUITests.swift，反例没法做"; fail=1
  fi
  rm -rf "${rr}"
  # 改名：Route.swift 挪到 Expiry 下，旧路径也要算（真的 git 仓库里做一次）
  local g; g=$(mktemp -d -t ios-select-rename)
  ( cd "$g" && git init -q && mkdir -p ios/App/Features/Navigation ios/App/Features/Expiry \
    && echo a > ios/App/Features/Navigation/Route.swift && git add -A && git -c user.name=t -c user.email=t@t commit -qm a \
    && git mv ios/App/Features/Navigation/Route.swift ios/App/Features/Expiry/Route.swift \
    && git -c user.name=t -c user.email=t@t commit -qm b ) >/dev/null
  got=$(git -C "$g" -c core.quotepath=off diff --name-only --no-renames HEAD~1...HEAD | select_tests 2>/dev/null)
  rm -rf "$g"
  [ "$got" = FULL ] && echo "  [对] 把 Route.swift 挪出 Navigation → 全量" || { echo "  [错] 把 Route.swift 挪出 Navigation：得到 $(tr '\n' ' ' <<<"$got")"; fail=1; }
  check "git 加了引号转义的路径（文件名里有制表符）→ 全量" FULL '"ios/App/Features/Expiry/a\tb.swift"'
  check "引号转义的路径在选测范围外也全量（不猜它是什么）" FULL '"docs/a\tb.md"' ios/App/Features/Expiry/ExpiryView.swift
  # ---- 增量基线（假的 ios-fingerprint.sh：FAKE_BASE 是 --baseline 的回答，FAKE_CHANGED 是 --changed-since 的回答）----
  local d; d=$(mktemp -d -t ios-select-inc)
  cat > "$d/fp.sh" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_FP_LOG"
case "$1" in
  --baseline)
    [ "${FAKE_BASE:-}" = ERR ] && exit 1
    case "${FAKE_BASE:-}" in HIT*) [ -n "${FAKE_NO_MANIFEST:-}" ] || echo m > "$5/manifest.txt" ;; esac
    echo "${FAKE_BASE:-MISS 没有}" ;;
  --changed-since)
    [ "${FAKE_CHANGED:-}" = ERR ] && exit 1
    printf '%s' "${FAKE_CHANGED:-}" ;;
  *) exit 2 ;;
esac
FAKE
  chmod +x "$d/fp.sh"
  export FAKE_FP_LOG="$d/fp.log"
  inc() { # 描述 期望(FULL|NOTFULL|包含的测试|-不包含的测试) 分支 起点到 head 的改动文件...
    local desc="$1" want="$2" br="$3" got; shift 3
    rm -rf "$d/b" "$d/note.md"; mkdir -p "$d/b"; : > "$FAKE_FP_LOG"
    got=$(printf '%s\n' "$@" | FP="$d/fp.sh" pick_pr "$br" "$d/b" "$d/note.md" 2>/dev/null)
    case "$want" in
      FULL) [ "$got" = FULL ] ;;
      NOTFULL) [ "$got" != FULL ] && [ -n "$got" ] ;;
      -*) [ "$got" != FULL ] && ! grep -qxF "${want#-}" <<<"$got" ;;
      *) grep -qxF "$want" <<<"$got" ;;
    esac && echo "  [对] $desc" || { echo "  [错] ${desc}：期望 ${want}，得到 $(tr '\n' ' ' <<<"$got")"; fail=1; }
  }
  local page=ios/App/Features/Expiry/ExpiryView.swift pub=ios/ShopCore/Sources/ShopCore/SyncClient/SyncEngine.swift
  export FAKE_BASE="HIT 77 https://x/runs/77" FAKE_CHANGED="$page"$'\n'
  inc "全量通过后只改了一个页面 → 选测" NOTFULL br "$pub" "$page"
  inc "全量通过后只改了一个页面 → 跑这个页面的测试" "$UI_TARGET/S27UITests" br "$pub" "$page"
  inc "全量通过后只改了一个页面 → 冒烟集照带" "$UI_TARGET/S16UITests/testSellOneThingFromHomeInTwoTaps" br "$pub" "$page"
  inc "全量通过后只改了一个页面 → 单元测试照跑" ShopCoreTests br "$pub" "$page"
  inc "全量通过后只改了一个页面 → 不跑无关的 S22dUITests" "-$UI_TARGET/S22dUITests" br "$pub" "$page"
  grep -q "run 77\](https://x/runs/77)" "$d/note.md" && grep -qxF -- "- \`$page\`" "$d/note.md" && echo "  [对] 说明里有基线那一轮的链接和改动的文件" || { echo "  [错] 说明里没有基线链接或改动文件"; fail=1; }
  grep -qxF -- "--baseline --branch br --out $d/b" "$FAKE_FP_LOG" && grep -qxF -- "--changed-since $d/b/manifest.txt" "$FAKE_FP_LOG" \
    && echo "  [对] 用 PR 的分支名找基线，用基线的文件清单算改动" || { echo "  [错] 调 ios-fingerprint.sh 的参数不对：$(tr '\n' ';' < "$FAKE_FP_LOG")"; fail=1; }
  FAKE_CHANGED="$page"$'\n'"$pub"$'\n'
  inc "全量通过后又改了公共层 → 全量" FULL br "$pub" "$page"
  grep -q "仍然命中全量规则" "$d/note.md" && echo "  [对] 仍是全量时说明里写明原因" || { echo "  [错] 仍是全量时说明没写"; fail=1; }
  FAKE_CHANGED="ios/App/Features/Brandnew/X.swift"$'\n'
  inc "全量通过后加了没登记的目录 → 全量" FULL br "$pub"
  FAKE_CHANGED=""
  inc "相对基线什么都没改 → 单元测试 + 冒烟" "$UI_TARGET/S20UITests/testUndoOneLine" br "$pub"
  FAKE_CHANGED='"ios/App/Features/Expiry/a\tb.swift"'$'\n'
  inc "相对基线改的文件路径带引号转义 → 全量" FULL br "$pub"
  FAKE_CHANGED="docs/x.md"$'\n'".github/workflows/ios.yml"$'\n'
  inc "相对基线只改了 CI 自己 → 不全量（和现有规则一样）" NOTFULL br "$pub"
  FAKE_CHANGED="$page"$'\n'
  FAKE_BASE="MISS 这个分支上没有成功的运行"
  inc "基线取不到 → 退回 PR 起点的结果（全量）" FULL br "$pub" "$page"
  [ ! -e "$d/note.md" ] && ! grep -q -- "--changed-since" "$FAKE_FP_LOG" && echo "  [对] 基线取不到时不写说明、不算改动" || { echo "  [错] 基线取不到时还写了说明或算了改动"; fail=1; }
  FAKE_BASE=ERR
  inc "找基线的脚本出错 → 全量" FULL br "$pub" "$page"
  FAKE_BASE="HIT abc https://x"
  inc "基线的 run id 不是数字 → 全量" FULL br "$pub" "$page"
  FAKE_BASE="HIT 77 https://x/runs/77"
  FAKE_NO_MANIFEST=1 inc "说找到了基线但没有文件清单 → 全量" FULL br "$pub" "$page"
  FAKE_CHANGED=ERR
  inc "算改动的脚本出错 → 全量" FULL br "$pub" "$page"
  FAKE_CHANGED="$page"$'\n'
  inc "没给分支名（没开增量基线）→ 全量，照旧" FULL "" "$pub" "$page"
  [ ! -s "$FAKE_FP_LOG" ] && echo "  [对] 没开增量基线时不去找基线" || { echo "  [错] 没开增量基线时还是去找了基线"; fail=1; }
  # 按起点算本来就不是全量：一律照旧，不看基线（哪怕基线会让它跑得更少或更多）
  FAKE_CHANGED=""
  inc "按起点算不是全量 → 照旧选（不因为基线少跑）" "$UI_TARGET/S27UITests" br "$page"
  [ ! -s "$FAKE_FP_LOG" ] && echo "  [对] 按起点算不是全量时不去找基线" || { echo "  [错] 按起点算不是全量时去找了基线"; fail=1; }
  unset FAKE_BASE FAKE_CHANGED
  rm -rf "$d"
  # 工作流里的接法：开关只有 on / off，只在 on 时把分支名传给脚本
  local w=.github/workflows/ios.yml sw
  sw=$(sed -n 's/^[[:space:]]*IOS_INCREMENTAL:[[:space:]]*\([a-z]*\).*$/\1/p' "$w" | head -1)
  case "$sw" in on|off) echo "  [对] 工作流里的开关 IOS_INCREMENTAL 是「${sw}」" ;; *) echo "  [错] 工作流里读不到 IOS_INCREMENTAL（读到「${sw}」）"; fail=1 ;; esac
  grep -qxF '            if [ "$IOS_INCREMENTAL" = on ]; then inc=(--incremental-branch "$HEAD_REF" --baseline-dir "$RUNNER_TEMP/ios-baseline-${{ github.run_id }}-${{ github.run_attempt }}" --note "$note"); fi' "$w" \
    && grep -qxF '            scripts/ci/ios-select-tests.sh --base "$BASE" --head "$HEAD" ${inc[@]+"${inc[@]}"} > "$list"' "$w" \
    && [ "$(grep -c 'ios-select-tests.sh --base' "$w")" = 1 ] \
    && echo "  [对] 工作流只在开关是 on 时把增量基线的参数传给选测脚本" || { echo "  [错] 工作流里调选测脚本的写法变了"; fail=1; }
  # 这一步现在会连 GitHub（找基线）：要有分钟级的超时，卡住时红在这里，而不是占着机器到整轮上限
  awk '/^      - name: 选测（/ { on = 1; next } on && /^      - name: / { exit } on' "$w" | grep -qxF '        timeout-minutes: 10' \
    && echo "  [对] 工作流里「选测」一步有 10 分钟超时" || { echo "  [错] 工作流里「选测」一步没有超时"; fail=1; }
  [ $fail -eq 0 ] || exit 1
}

case "${1:-}" in
  --base)
    base="${2:?}"; [ "${3:-}" = --head ] || { echo "用法见文件开头" >&2; exit 2; }; head="${4:?}"
    shift 4; inc_branch="" bdir="" notef=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --incremental-branch) inc_branch="${2:-}"; shift 2 ;;
        --baseline-dir) bdir="${2:-}"; shift 2 ;;
        --note) notef="${2:-}"; shift 2 ;;
        *) echo "用法见文件开头" >&2; exit 2 ;;
      esac
    done
    validate_map
    # --no-renames：改名 / 移动时旧路径作为删除出现（从 Navigation 挪走也算改了 Navigation）；quotepath=off：中文路径原样输出
    files=$(git -c core.quotepath=off diff --name-only --no-renames "$base...$head")
    printf '%s\n' "$files" | pick_pr "$inc_branch" "$bdir" "$notef" ;;
  --files)
    validate_map
    if [ "${2:?}" = - ]; then select_tests; else select_tests <"$2"; fi ;;
  --self-test) self_test ;;
  *) sed -n '2,18p' "$SELF" >&2; exit 2 ;;
esac
