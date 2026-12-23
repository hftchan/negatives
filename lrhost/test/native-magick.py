# runs inside a container with ImageMagick: the same command natively, then compares the images
import json,subprocess
import numpy as np
from PIL import Image
a=json.load(open("/o/args.json")); a=[("/o/in.tif" if x.endswith(".tif") else "/o/native.ppm" if x.endswith(".ppm") else x) for x in a]
r=subprocess.run(["convert"]+a,capture_output=True,text=True);print("native",r.returncode,"\n"+r.stdout+r.stderr[:300])
x,y=[np.asarray(Image.open("/o/"+n)).astype(int) for n in("native.ppm","wasm.ppm")];print(x.shape,y.shape,"max diff",abs(x-y).max(),"mean",round(abs(x-y).mean(),4))
