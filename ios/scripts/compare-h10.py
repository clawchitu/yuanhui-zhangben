#!/usr/bin/env python3
"""H10 换购截图拼图：把 shots-h10.sh 拍的原图按「机型-字号」各拼成一张 jpg（一行 4 张，共 8 张）。
用法：scripts/compare-h10.py <原图目录> <输出目录>"""
import glob, os, sys
from PIL import Image

raw, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
groups = {}
for p in sorted(glob.glob(os.path.join(raw, "*.png"))):
    prefix, size, _ = os.path.basename(p).split("-", 2)
    groups.setdefault(f"{prefix}-{size}", []).append(p)
for name, files in groups.items():
    imgs = [Image.open(f).convert("RGB") for f in files]
    w = 420
    imgs = [im.resize((w, round(im.height * w / im.width)), Image.LANCZOS) for im in imgs]
    h, gap, cols = imgs[0].height, 16, 4
    rows = (len(imgs) + cols - 1) // cols
    sheet = Image.new("RGB", (cols * w + (cols + 1) * gap, rows * h + (rows + 1) * gap), (120, 120, 120))
    for i, im in enumerate(imgs):
        sheet.paste(im, (gap + (i % cols) * (w + gap), gap + (i // cols) * (h + gap)))
    dest = os.path.join(out, f"{name}.jpg")
    sheet.save(dest, quality=82, optimize=True)
    print(dest)
