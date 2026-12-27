import sys; from PIL import Image, ImageDraw
out, cols, w, *fs = sys.argv[1:]; cols=int(cols); w=int(w)
ims=[Image.open(f).convert("RGB") for f in fs]; ims=[i.resize((w, i.height*w//i.width)) for i in ims]; h=max(i.height for i in ims)
rows=-(-len(ims)//cols); s=Image.new("RGB",(cols*w,rows*h))
for k,(i,f) in enumerate(zip(ims,fs)):
    s.paste(i,((k%cols)*w,(k//cols)*h)); ImageDraw.Draw(s).text(((k%cols)*w+8,(k//cols)*h+6), f.split("/")[-1], fill=(255,60,60))
s.save(out, quality=88)
