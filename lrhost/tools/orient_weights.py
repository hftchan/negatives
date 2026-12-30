"""orient_weights.py <model.safetensors> <orient.bin> : the weights of tinylens/image-orientation-small (Apache 2.0) for native/c/orient.c, rounded to 8 bits a row."""
import json
import struct
import sys

import numpy as np

raw = open(sys.argv[1], 'rb').read()
head = struct.unpack('<Q', raw[:8])[0]
info = json.loads(raw[8:8 + head])


def get(name):
    a, b = info[name]['data_offsets']
    return np.frombuffer(raw[8 + head + a:8 + head + b], '<f4').reshape(info[name]['shape'])


out = [b'NORIENT1' + struct.pack('<2I', 224, 12)]


def floats(name):
    out.append(get(name).astype('<f4').tobytes())


def matrix(name):
    w = get(name + '.weight')
    w = w.reshape(w.shape[0], -1)
    scale = np.maximum(np.abs(w).max(1), 1e-9) / 127
    out.extend([scale.astype('<f4').tobytes(), get(name + '.bias').astype('<f4').tobytes()])
    q = np.clip(np.rint(w / scale[:, None]), -127, 127).astype(np.int8).tobytes()
    out.append(q + b'\0' * (-len(q) % 4))


floats('cls_token'), floats('pos_embed'), matrix('patch_embed.proj')
for i in range(12):
    b = f'blocks.{i}.'
    for n in ('norm1.weight', 'norm1.bias', 'ls1.gamma', 'norm2.weight', 'norm2.bias', 'ls2.gamma'):
        floats(b + n)
    for n in ('attn.qkv', 'attn.proj', 'mlp.fc1', 'mlp.fc2'):
        matrix(b + n)
floats('norm.weight'), floats('norm.bias'), matrix('head')
open(sys.argv[2], 'wb').write(b''.join(out))
print(sum(map(len, out)), 'bytes')
