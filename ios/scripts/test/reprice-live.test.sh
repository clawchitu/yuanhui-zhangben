#!/usr/bin/env bash
# reprice-live.sh 的保护测试（同 redeem-live.test.sh）：外面的 PGDATA 指着一个已有目录时，脚本就算初始化失败、走了清理，
# 也不停、不删那个目录。用替身 initdb（直接失败）和替身 pg_ctl（把参数记下来）跑，不起真库、不碰模拟器。
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp=$(mktemp -d /tmp/yh-reprice-live-test.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
ext="$tmp/external-pgdata"; fake="$tmp/pgbin"
mkdir -p "$ext" "$fake"
echo 别人的库 > "$ext/keep"
printf '#!/bin/sh\necho "$@" >> "%s/initdb.args"\nexit 1\n' "$tmp" > "$fake/initdb"
printf '#!/bin/sh\necho "$@" >> "%s/pg_ctl.args"\nexit 0\n' "$tmp" > "$fake/pg_ctl"
chmod +x "$fake/initdb" "$fake/pg_ctl"
fail() { echo "失败：$*" >&2; exit 1; }

rc=0
PGDATA="$ext" PGBIN="$fake" OUT="$tmp/out" bash "$here/../reprice-live.sh" dummy-udid > "$tmp/run.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || fail "替身 initdb 失败了，脚本应该非零退出"
[ -s "$tmp/initdb.args" ] || fail "没走到 initdb（测试没测到要测的路径）"
[ -s "$tmp/pg_ctl.args" ] || fail "清理没有执行（没调 pg_ctl stop）"
[ "$(cat "$ext/keep")" = 别人的库 ] || fail "外部 PGDATA 目录被删了或被改了"
if grep -qF "$ext" "$tmp/initdb.args" "$tmp/pg_ctl.args"; then fail "脚本对外部 PGDATA 目录调了 initdb / pg_ctl"; fi
# 自己的临时目录清干净了
used=$(sed -n 's/.*-D \([^ ]*\).*/\1/p' "$tmp/pg_ctl.args" | head -1)
case "$used" in /tmp/yh-reprice-live.*/pg) ;; *) fail "临时库不在本次 mktemp 的目录里：$used" ;; esac
[ ! -e "$(dirname "$used")" ] || fail "本次的临时目录没清掉：$(dirname "$used")"
echo "reprice-live.test.sh 通过"
