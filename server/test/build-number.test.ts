// S30：iOS 打包的 build 号（ios/scripts/build-number.py，北京时间 YYDDDHHmm）。
// 放在服务端测试里跑，是因为约束有一半在服务端：客户端把 build 号当 app_build 上报，存进 devices.app_build（integer），
// 并和 MIN_BUILD 比大小；另一半是 App Store Connect：同一版本下 build 号必须一次比一次大（按数值比）。
import { execFileSync, spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";

const ROOT = join(import.meta.dirname, "..", "..");
const SCRIPT = join(ROOT, "ios", "scripts", "build-number.py");
const at = (s: string) => execFileSync("python3", [SCRIPT, "--at", s], { encoding: "utf8" }).trim();
/** 以前按 MMDDHHmm 上传过的 build 号；新号必须都比它们大 */
const UPLOADED = [11292320, 12011228, 12081025, 12100242];
const OLD_FORMAT_MAX = 12312359;
const INT4_MAX = 2147483647;

describe("build 号（ios/scripts/build-number.py）", () => {
  it("格式：北京时间 YYDDDHHmm，9 位", () => {
    expect(at("2026-12-10 03:05")).toBe("263440305");
    expect(at("2026-01-01 00:00")).toBe("260010000");
    expect(at("2028-12-31 23:59")).toBe("283662359"); // 闰年第 366 天
    expect(at("2027-03-01 08:00")).toBe("270600800");
  });

  it("跨分、跨时、跨日、跨月、跨年、闰年 2 月都严格变大（旧格式在 12/31 → 1/1 变小）", () => {
    const seq = [
      "2026-12-10 03:05", "2026-12-10 03:06", "2026-12-10 03:59", "2026-12-10 04:00", "2026-12-10 23:59",
      "2026-12-11 00:00", "2026-12-31 23:59", "2027-01-01 00:00", "2027-01-31 23:59", "2027-02-01 00:00",
      "2027-02-28 23:59", "2027-03-01 00:00", "2028-02-28 23:59", "2028-02-29 00:00", "2028-02-29 23:59",
      "2028-03-01 00:00", "2028-12-31 23:59", "2029-01-01 00:00", "2099-12-31 23:59",
    ].map((s) => Number(at(s)));
    for (let i = 1; i < seq.length; i++) expect(seq[i], `第 ${i} 个`).toBeGreaterThan(seq[i - 1]);
  });

  it("比以前上传过的旧号都大，又放得进服务端 devices.app_build（integer）", () => {
    const first = Number(at("2026-12-10 00:00"));
    const last = Number(at("2099-12-31 23:59"));
    expect(last).toBe(993652359);
    for (const b of [...UPLOADED, OLD_FORMAT_MAX]) expect(first).toBeGreaterThan(b);
    expect(last).toBeLessThanOrEqual(INT4_MAX);
    // 上限的依据：这一列是 integer（int4）。改成 bigint 之前，build 号不许超过 2147483647
    expect(readFileSync(join(ROOT, "server", "migrations", "0001_init.sql"), "utf8")).toMatch(/app_build\s+integer CHECK \(app_build >= 0\)/);
  });

  // 设了 TEST_SHIFT_NOW 时本进程的「现在」被平移过，python 子进程看到的是真实时间，对不上，跳过
  it.skipIf(Boolean(process.env.TEST_SHIFT_NOW))("不带参数时给的是现在的北京时间", () => {
    const fmt = (d: Date) => {
      const b = new Date(d.getTime() + 8 * 3600_000); // 北京时间没有夏令时，固定 +8
      const y = b.getUTCFullYear();
      const day = Math.floor((Date.UTC(y, b.getUTCMonth(), b.getUTCDate()) - Date.UTC(y, 0, 1)) / 86400_000) + 1;
      const p = (n: number, w: number) => String(n).padStart(w, "0");
      return `${p(y % 100, 2)}${p(day, 3)}${p(b.getUTCHours(), 2)}${p(b.getUTCMinutes(), 2)}`;
    };
    const before = fmt(new Date());
    const out = execFileSync("python3", [SCRIPT], { encoding: "utf8" }).trim();
    const after = fmt(new Date());
    expect(out).toMatch(/^\d{9}$/);
    expect([before, after]).toContain(out);
  });

  it("参数写错就报错退出，不打出号来", () => {
    for (const args of [["--at", "2026/12/10 03:05"], ["--at", "2100-01-01 00:00"], ["--at"], ["extra"]]) {
      const r = spawnSync("python3", [SCRIPT, ...args], { encoding: "utf8" });
      expect(r.status, args.join(" ")).toBe(2);
      expect(r.stdout).toBe("");
    }
  });
});
