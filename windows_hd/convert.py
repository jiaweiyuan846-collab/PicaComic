"""Convert only the pinned official AnimeVideo-v3 weights, never execute the archived binaries."""
import hashlib
import sys
import zipfile
from pathlib import Path

import numpy as np
import onnx
from onnx import helper as h, numpy_helper as nh, TensorProto as T

archive = Path(sys.argv[1])
def verify(data, digest):
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError("Unexpected release content")

verify(archive.read_bytes(), 'abc02804e17982a3be33675e4d471e91ea374e65b70167abc09e31acb412802d')
with zipfile.ZipFile(archive) as z:
    base = "models/realesr-animevideov3-x2."
    verify(z.read(base+'param'), 'b88ff4f00ebf019a7fdac17fdd45a7fd3665d37509efc5baf2e4da2e24420a04')
    data = z.read(base+'bin')
    verify(data, '548a36f9c3f4ab8da56cd3b13badf23968bee207b396dad14d04b830e5f2ab2d')

nodes, weights = [], []
offset = 0
def tensor(name, shape, dtype='<f4'):
    global offset
    a = np.frombuffer(data, dtype, int(np.prod(shape)), offset).reshape(shape)
    offset += a.nbytes
    weights.append(nh.from_array(a.astype('float32'), name))
    return name

# SRVGGNetCompact. The caller adds the nearest-neighbor RGB skip after
# reducing the 4x detail channels to 2x by area averaging, not cubic.
last = 'rgb'
for i in range(18):
    if data[offset:offset+4] != bytes.fromhex('476b3001'):
        raise ValueError('Expected NCNN FP16 weights')
    offset += 4
    out = 48 if i == 17 else 64
    w = tensor(f'w{i}', (out, 3 if i == 0 else 64, 3, 3), '<f2')
    b = tensor(f'b{i}', (out,))
    nodes.append(h.make_node('Conv', [last,w,b], [f'c{i}'], pads=[1]*4, kernel_shape=[3,3]))
    last = f'c{i}'
    if i < 17:
        p = tensor(f'p{i}', (64,1,1))
        nodes.append(h.make_node('PRelu', [last,p], [f'a{i}']))
        last = f'a{i}'
if offset != len(data):
    raise ValueError('Trailing weights')
nodes.append(h.make_node('DepthToSpace',[last],['detail'],blocksize=4,mode='CRD'))
nodes.append(h.make_node('AveragePool',['detail'],['residual'],kernel_shape=[2,2],strides=[2,2]))
graph = h.make_graph(nodes, 'PicaHD', [h.make_tensor_value_info('rgb', T.FLOAT, [1,3,128,128])],
                     [h.make_tensor_value_info('residual',T.FLOAT,[1,3,256,256])], weights)
model = h.make_model(graph,opset_imports=[h.make_opsetid('',13)],ir_version=8)
onnx.checker.check_model(model)
dest = Path(__file__).with_name('anime2.onnx')
onnx.save(model,dest)
print(hashlib.sha256(dest.read_bytes()).hexdigest())