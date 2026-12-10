# Convert InsightFace w600k_mbf.onnx (MobileFaceNet, 112x112 -> 512-d) to CoreML mlpackage.
# Input: "img" float32 [1,3,112,112] already normalised ((x-127.5)/127.5, RGB). Output: "emb" [1,512].
import sys, numpy as np, onnx, torch, coremltools as ct, onnxruntime as ort
from onnx2torch import convert
src, dst = sys.argv[1], sys.argv[2]
m = convert(onnx.load(src)).eval()
x = torch.randn(1, 3, 112, 112)
ref = ort.InferenceSession(src).run(None, {ort.InferenceSession(src).get_inputs()[0].name: x.numpy()})[0]
with torch.no_grad():
    out = m(x).numpy()
print("torch vs onnx max diff", np.abs(out - ref).max())
tr = torch.jit.trace(m, x)
ml = ct.convert(tr, inputs=[ct.TensorType(name="img", shape=(1, 3, 112, 112))],
                outputs=[ct.TensorType(name="emb")], minimum_deployment_target=ct.target.macOS13,
                compute_precision=ct.precision.FLOAT16)
ml.short_description = "MobileFaceNet (InsightFace w600k_mbf) face embedding"
ml.save(dst)
print("saved", dst)
