"""商店截图用（scripts/store-shots.sh）：把截图里「这台机器没有相机」的黑色取景区换成「摄像头对着一张条码」的画面（模拟器没有相机）。
用法：camfill.py in.png out.png 条码13位"""
import sys
from PIL import Image, ImageDraw, ImageFont, ImageFilter
L=["0001101","0011001","0010011","0111101","0100011","0110001","0101111","0111011","0110111","0001011"]
G=["0100111","0110011","0011011","0100001","0011101","0111001","0000101","0010001","0001001","0010111"]
R=["1110010","1100110","1101100","1000010","1011100","1001110","1010000","1000100","1001000","1110100"]
P=["LLLLLL","LLGLGG","LLGGLG","LLGGGL","LGLLGG","LGGLLG","LGGGLL","LGLGLG","LGLGGL","LGGLGL"]
def ean(code):
    d=[int(c) for c in code]; s="101"
    for i,c in enumerate(d[1:7]): s+=(L if P[d[0]][i]=="L" else G)[c]
    s+="01010"
    for c in d[7:]: s+=R[c]
    return s+"101"
src,dst,code=sys.argv[1:4]
im=Image.open(src).convert("RGB"); W,H=im.size; px=im.load()
# 找取景区：中心列上最长的一段纯黑（<20）
x=int(W*0.15); best=(0,0); start=None
for y in range(H):
    dark=sum(px[x,y])<45
    if dark and start is None: start=y
    if (not dark or y==H-1) and start is not None:
        if y-start>best[1]-best[0]: best=(start,y)
        start=None
y0,y1=best
row=(y0+y1)//2; xs=[i for i in range(W) if sum(px[i,row])<45]
x0,x1=min(xs),max(xs)
# 只换黑色像素，保留取景框四角和白字以外的东西：先做一张「相机画面」
cam=Image.new("RGB",(x1-x0+1,y1-y0+1),(122,112,98))
dc=ImageDraw.Draw(cam); cw,ch=cam.size
# 一张浅色标签纸
lw,lh=int(cw*0.62),int(ch*0.62); lx,ly=(cw-lw)//2,(ch-lh)//2-int(ch*0.04)
dc.rounded_rectangle([lx,ly,lx+lw,ly+lh],radius=int(ch*0.03),fill=(236,232,224))
bits=ean(code); m=max(1,int(lw*0.86/len(bits))); bw=m*len(bits); bx=lx+(lw-bw)//2; by=ly+int(lh*0.10); bh=int(lh*0.62)
for i,b in enumerate(bits):
    if b=="1": dc.rectangle([bx+i*m,by,bx+i*m+m-1,by+bh],fill=(25,25,25))
try: f=ImageFont.truetype("/System/Library/Fonts/Menlo.ttc",int(lh*0.13))
except Exception: f=ImageFont.load_default()
dc.text((lx+lw//2,by+bh+int(lh*0.04)),code,fill=(25,25,25),font=f,anchor="ma")
cam=cam.filter(ImageFilter.GaussianBlur(1.2))
# 合成：取景区里原来是纯黑的像素用相机画面，其余（黄色角、白字）保留；白字「这台机器没有相机」盖掉
mask=Image.new("L",cam.size,0); mp=mask.load(); cp=im.crop((x0,y0,x1+1,y1+1)).load()
for yy in range(ch):
    for xx in range(cw):
        r,g,b=cp[xx,yy]
        yellow = r>150 and g>110 and b<90
        if not yellow: mp[xx,yy]=255
# 保留底部「条形码对准框里」那行白字
crop=im.crop((x0,y0,x1+1,y1+1))
out=Image.composite(cam,crop,mask)
# 把原图白字行（底部 18%）里白色像素放回
op=out.load()
for yy in range(int(ch*0.80),ch):
    for xx in range(cw):
        r,g,b=cp[xx,yy]
        if r>200 and g>200 and b>200: op[xx,yy]=(255,255,255)
im.paste(out,(x0,y0)); im.save(dst)
print("viewfinder",x0,y0,x1,y1)
