#!/usr/bin/env bash
# 根域名静态页的真实 HTTP 验收（S31「四个静态页可访问」，PR #76 Codex 第 2 轮）：
# 用仓库里的 deploy/Caddyfile.ip 在本机起一个真的 Caddy，只把证书换成 Caddy 自签（tls internal）、
# 端口换成本机高位端口、站点目录换成仓库的 deploy/site，其余路由原样，然后用 curl 逐个地址打：
#   https://yuanhuishop.cn 的 /、/index.html、/privacy、/privacy.html、/support、/support.html、
#   /review-barcodes、/review-barcodes.html、/favicon.svg、/psb-badge.png → 200，内容是对应的页面；
#   /v1/sync、/healthz、/nope、/privacy/ → 404（根域名不反代 api）；
#   https://www.yuanhuishop.cn/privacy → 301 到 https://yuanhuishop.cn/privacy；http → 308 到 https。
#   报销助手站点 baoxiao.yuanhuishop.cn：上游 172.30.0.4:8000 换成本机一个假服务，反代 200、带 HSTS 不带 Server、
#   客户端自带的 X-Forwarded-For 不往上游传（上游只看到 Caddy 写的对端地址）、5 MB 和约 19 MB（15 MB 发票加 multipart 开销的余量）
#   请求体放行、25 MB 被 413 挡住、http → 308。
# 用法（仓库根）：deploy/test/site-routes.test.sh。要本机有 caddy（brew install caddy）；没有就退出 2，不算通过。
# 发布前在部署机上跑；发布后再按 runbook 打线上 4 个地址和三个新页面。
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$(pwd)
command -v caddy >/dev/null || { echo "本机没有 caddy（brew install caddy），没跑" >&2; exit 2; }
tmp=$(mktemp -d -t yh-site-routes)
HP=18443 PP=18080 UP=18800
pid="" upid=""
cleanup() {
  [ -n "$pid" ] && kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null || true
  [ -n "$upid" ] && kill "$upid" 2>/dev/null; wait "$upid" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

# 证书换自签、端口换高位、站点目录换仓库的、不开管理口；路由不动
python3 -I - "$root/deploy/Caddyfile.ip" "$root/deploy/site" "$tmp/Caddyfile" "$HP" "$PP" "$tmp/data" "$UP" <<'PY'
import re, sys
src, site, out, hp, pp, data, up = sys.argv[1:8]
s = open(src, encoding="utf-8").read()
n_tls = len(re.findall(r"\ttls \{\n\t\tissuer acme \{\n(?:\t\t\t[^\n]*\n)+\t\t\}\n\t\}\n", s))
s = re.sub(r"\ttls \{\n\t\tissuer acme \{\n(?:\t\t\t[^\n]*\n)+\t\t\}\n\t\}\n", "\ttls internal\n", s)
if n_tls < 4: sys.exit(f"Caddyfile 里认出的 tls 块只有 {n_tls} 个（应有 IP、api、根域名、www 四个），格式变了，改本脚本")
if "/etc/caddy/site" not in s: sys.exit("Caddyfile 里没有 /etc/caddy/site")
s = s.replace("/etc/caddy/site", site)
if s.count("reverse_proxy 172.30.0.4:8000") != 1: sys.exit("报销助手站点的上游 172.30.0.4:8000 不是恰好一处，格式变了，改本脚本")
s = s.replace("reverse_proxy 172.30.0.4:8000", "reverse_proxy 127.0.0.1:" + up)
s = s.replace("{\n\temail {$ACME_EMAIL}\n", "{\n\temail {$ACME_EMAIL}\n\tadmin off\n\tlocal_certs\n\tskip_install_trust\n\tstorage file_system " + data + "\n\thttps_port " + hp + "\n\thttp_port " + pp + "\n", 1)
if "\tlocal_certs\n" not in s: sys.exit("没找到全局选项块的开头，格式变了，改本脚本")
open(out, "w", encoding="utf-8").write(s)
PY

# 报销助手的假上游：回一行「healthz <X-Forwarded-For> <收到的字节数>」
python3 -I -c '
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def _ok(self, n):
        b = ("%s %s %d" % (self.path, self.headers.get("X-Forwarded-For", ""), n)).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self): self._ok(0)
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); left = n
        while left > 0:
            c = self.rfile.read(min(left, 1 << 16))
            if not c: break
            left -= len(c)
        self._ok(n - left)
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
' "$UP" &
upid=$!

export ACME_EMAIL=test@example.invalid PUBLIC_IP=127.0.0.1
caddy validate --config "$tmp/Caddyfile" --adapter caddyfile >"$tmp/validate.log" 2>&1 \
  || { cat "$tmp/validate.log" >&2; echo "caddy validate 没过" >&2; exit 1; }
caddy run --config "$tmp/Caddyfile" --adapter caddyfile >"$tmp/caddy.log" 2>&1 &
pid=$!
for _ in $(seq 1 50); do
  curl -sk -o /dev/null --resolve "yuanhuishop.cn:$HP:127.0.0.1" "https://yuanhuishop.cn:$HP/" && break
  sleep 0.2
done

fail=0 n=0
get() { # 主机 路径 → 「状态码 Location」，正文写到 $tmp/body
  curl -sk -o "$tmp/body" -w '%{http_code} %{redirect_url}' --resolve "$1:$HP:127.0.0.1" "https://$1:$HP$2"
}
want() { # 说明 实际 期望
  n=$((n + 1))
  if [ "$2" = "$3" ]; then echo "  [对] $1"; else echo "  [错] $1：期望「$3」，实际「$2」"; fail=1; fi
}
page() { # 路径 页面文件
  local r; r=$(get yuanhuishop.cn "$1")
  want "https://yuanhuishop.cn$1 → 200" "${r%% *}" 200
  n=$((n + 1))
  if cmp -s "$tmp/body" "$root/deploy/site/$2"; then echo "  [对] $1 的内容就是 deploy/site/$2"
  else echo "  [错] $1 的内容不是 deploy/site/$2"; fail=1; fi
}

echo "根域名静态页（本机 Caddy $(caddy version | cut -d' ' -f1)，仓库的 Caddyfile.ip）："
page / index.html
page /index.html index.html
page /favicon.svg favicon.svg
page /psb-badge.png psb-badge.png
for p in privacy support review-barcodes; do
  page "/$p" "$p.html"
  page "/$p.html" "$p.html"
done
for p in /v1/sync /healthz /nope /privacy/ /site/privacy.html; do
  r=$(get yuanhuishop.cn "$p"); want "https://yuanhuishop.cn$p → 404" "${r%% *}" 404
done
r=$(get www.yuanhuishop.cn /privacy)
want "https://www.yuanhuishop.cn/privacy → 301" "${r%% *}" 301
want "www 跳到根域名同一路径" "${r#* }" "https://yuanhuishop.cn/privacy"
r=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --resolve "yuanhuishop.cn:$PP:127.0.0.1" "http://yuanhuishop.cn:$PP/privacy")
want "http://yuanhuishop.cn/privacy → 308" "${r%% *}" 308
r=$(curl -sk -D - -o /dev/null --resolve "yuanhuishop.cn:$HP:127.0.0.1" "https://yuanhuishop.cn:$HP/privacy" | tr -d '\r' | grep -i '^content-type:' || true)
want "/privacy 的类型是 HTML" "$(echo "$r" | grep -ci 'text/html')" 1
echo "报销助手站点 baoxiao.yuanhuishop.cn（上游换成本机假服务）："
bx() { curl -sk --resolve "baoxiao.yuanhuishop.cn:$HP:127.0.0.1" "$@"; }
r=$(bx -o "$tmp/body" -w '%{http_code}' -H 'X-Forwarded-For: 6.6.6.6' "https://baoxiao.yuanhuishop.cn:$HP/healthz")
want "https://baoxiao.yuanhuishop.cn/healthz → 200（反代到上游）" "$r" 200
want "客户端自带的 X-Forwarded-For 不往上游传，上游只看到对端地址" "$(cat "$tmp/body")" "/healthz 127.0.0.1 0"
h=$(bx -D - -o /dev/null "https://baoxiao.yuanhuishop.cn:$HP/" | tr -d '\r')
want "带 HSTS" "$(echo "$h" | grep -ci '^strict-transport-security: max-age=31536000')" 1
want "不带 Server 头" "$(echo "$h" | grep -ci '^server:' || true)" 0
want "不套用元辉 api 的 CSP（由报销助手自己给）" "$(echo "$h" | grep -ci '^content-security-policy:' || true)" 0
head -c $((5 * 1024 * 1024)) /dev/zero > "$tmp/5m"
r=$(bx -o "$tmp/body" -w '%{http_code}' --data-binary "@$tmp/5m" "https://baoxiao.yuanhuishop.cn:$HP/api/upload")
want "5 MB 请求体放行" "$r $(cut -d' ' -f3 "$tmp/body")" "200 5242880"
head -c $((19 * 1024 * 1024)) /dev/zero > "$tmp/19m"
r=$(bx -o "$tmp/body" -w '%{http_code}' --data-binary "@$tmp/19m" "https://baoxiao.yuanhuishop.cn:$HP/api/upload")
want "约 19 MB 请求体放行（上限被调小到 15 MB 附近会被这条抓住）" "$r $(cut -d' ' -f3 "$tmp/body")" "200 19922944"
head -c $((25 * 1024 * 1024)) /dev/zero > "$tmp/25m"
r=$(bx -o /dev/null -w '%{http_code}' --data-binary "@$tmp/25m" "https://baoxiao.yuanhuishop.cn:$HP/api/upload" || true)
want "25 MB 请求体被挡（413）" "$r" 413
r=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --resolve "baoxiao.yuanhuishop.cn:$PP:127.0.0.1" "http://baoxiao.yuanhuishop.cn:$PP/healthz")
want "http://baoxiao.yuanhuishop.cn → 308" "${r%% *}" 308
r=$(get yuanhuishop.cn /healthz)
want "根域名仍然不反代（/healthz 404）" "${r%% *}" 404
[ $fail -eq 0 ] && echo "通过 $n 条" || { echo "有不对的（共 $n 条）；Caddy 日志 $tmp/caddy.log 已随临时目录删除，需要时去掉 trap 重跑" >&2; exit 1; }
