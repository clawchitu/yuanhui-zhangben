#!/usr/bin/env python3
"""打包用的 build 号（CFBundleVersion / CURRENT_PROJECT_VERSION）：北京时间 YYDDDHHmm，9 位整数。

  YY 两位年份、DDD 一年里的第几天（001–366）、HH 时、mm 分，例如 2026-12-10 03:05 → 263440305。

为什么是这个格式（12/10 起，取代原来的 MMDDHHmm）：
  - 带年份，跨年仍然变大。旧格式 12/31 打出 12312359、次年 1/1 是 01010000，变小了，
    App Store Connect 要求同一版本下 build 号一次比一次大，会拒收。
  - 9 位，一定大于以前上传过的 8 位旧号（12011228、12081025、12100242……）。
  - 最大 993652359（2099-12-31 23:59），小于服务端 devices.app_build 的 integer 上限 2147483647；
    YYMMDDHHmm 是 10 位，2026 年起就超过这个上限，所以不用它。
用法：
  ios/scripts/build-number.py                       现在的 build 号
  ios/scripts/build-number.py --at "2026-12-10 03:05"   指定北京时间（测试和补算用）
打包：xcodebuild archive … CURRENT_PROJECT_VERSION=$(ios/scripts/build-number.py)
"""
import sys
from datetime import datetime
from zoneinfo import ZoneInfo

BEIJING = ZoneInfo("Asia/Shanghai")


def build_number(t: datetime) -> str:
    t = t.astimezone(BEIJING) if t.tzinfo else t.replace(tzinfo=BEIJING)
    return f"{t.year % 100:02d}{t.timetuple().tm_yday:03d}{t.hour:02d}{t.minute:02d}"


def main(argv: list[str]) -> int:
    if not argv:
        print(build_number(datetime.now(BEIJING)))
        return 0
    if len(argv) == 2 and argv[0] == "--at":
        try:
            t = datetime.strptime(argv[1], "%Y-%m-%d %H:%M")
        except ValueError:
            print(f"--at 要写成 \"YYYY-MM-DD HH:MM\"（北京时间）：{argv[1]}", file=sys.stderr)
            return 2
        if not 2000 <= t.year <= 2099:
            print(f"年份要在 2000–2099：{argv[1]}", file=sys.stderr)
            return 2
        print(build_number(t))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
