#!/usr/bin/env python3
"""Reference forward pass for qwen3moe GGUF models in NumPy (float32 maths on
dequantised weights), to check the assembly engine against.

  ref_forward.py MODEL.gguf 1,2,3 [OUT]

Prints the top 5 tokens after the last position; with OUT, also writes
OUT.logits (float32 [n_vocab]) and OUT.hidden (float32 [layers, n_embd], the
output of every layer at the last position), the same files llmtest writes.
Needs: pip install gguf numpy
"""
import sys
import numpy as np
from gguf import GGUFReader
from gguf.quants import dequantize

r = GGUFReader(sys.argv[1])
toks = [int(t) for t in sys.argv[2].split(',')]
T = {t.name: t for t in r.tensors}


def kv(name):
    f = r.fields[name]
    v = f.parts[f.data[0]]
    return v.tolist()[0] if hasattr(v, 'tolist') else v


arch = 'qwen3moe'
L = kv(f'{arch}.block_count')
E = kv(f'{arch}.embedding_length')
H = kv(f'{arch}.attention.head_count')
HKV = kv(f'{arch}.attention.head_count_kv')
D = kv(f'{arch}.attention.key_length')
NEXP = kv(f'{arch}.expert_count')
NUSE = kv(f'{arch}.expert_used_count')
eps = kv(f'{arch}.attention.layer_norm_rms_epsilon')
base = kv(f'{arch}.rope.freq_base')


def W(name):
    t = T[name]
    return dequantize(t.data, t.tensor_type).astype(np.float32)


def W_expert(name, e):
    t = T[name]
    return dequantize(t.data[e], t.tensor_type).astype(np.float32)


def rms(x, w):
    return x / np.sqrt(np.mean(x * x, axis=-1, keepdims=True) + eps) * w


n = len(toks)
emb = T['token_embd.weight']
x = np.stack([dequantize(emb.data[t], emb.tensor_type).astype(np.float32).reshape(-1)
              for t in toks])
pos = np.arange(n)
freq = base ** (-np.arange(0, D, 2) / D)
ang = pos[:, None] * freq[None, :]
cos, sin = np.cos(ang), np.sin(ang)


def rope(v):                     # v [n, heads, D], NEOX pairs (i, i + D/2)
    a, b = v[..., :D // 2], v[..., D // 2:]
    c, s = cos[:, None, :], sin[:, None, :]
    return np.concatenate([a * c - b * s, a * s + b * c], axis=-1)


hidden = np.zeros((L, E), np.float32)
for l in range(L):
    p = f'blk.{l}.'
    xn = rms(x, W(p + 'attn_norm.weight'))
    q = (xn @ W(p + 'attn_q.weight').T).reshape(n, H, D)
    k = (xn @ W(p + 'attn_k.weight').T).reshape(n, HKV, D)
    v = (xn @ W(p + 'attn_v.weight').T).reshape(n, HKV, D)
    q = rope(rms(q, W(p + 'attn_q_norm.weight')))
    k = rope(rms(k, W(p + 'attn_k_norm.weight')))
    g = H // HKV
    out = np.zeros((n, H, D), np.float32)
    mask = np.triu(np.full((n, n), -np.inf, np.float32), 1)
    for h in range(H):
        s = q[:, h] @ k[:, h // g].T / np.sqrt(D) + mask
        s = np.exp(s - s.max(-1, keepdims=True))
        s /= s.sum(-1, keepdims=True)
        out[:, h] = s @ v[:, h // g]
    x = x + out.reshape(n, H * D) @ W(p + 'attn_output.weight').T
    xn = rms(x, W(p + 'ffn_norm.weight'))
    logits = xn @ W(p + 'ffn_gate_inp.weight').T          # [n, NEXP]
    y = np.zeros_like(x)
    for i in range(n):
        top = np.argsort(-logits[i])[:NUSE]
        w = np.exp(logits[i][top] - logits[i][top].max())
        w /= w.sum()
        for e, we in zip(top, w):
            gt = xn[i] @ W_expert(p + 'ffn_gate_exps.weight', e).T
            up = xn[i] @ W_expert(p + 'ffn_up_exps.weight', e).T
            hdn = gt / (1 + np.exp(-gt)) * up
            y[i] += we * (hdn @ W_expert(p + 'ffn_down_exps.weight', e).T)
    x = x + y
    hidden[l] = x[-1]
    print(f'layer {l} done', file=sys.stderr, end='\r')
xn = rms(x[-1], W('output_norm.weight'))
lg = W('output.weight') @ xn
top = np.argsort(-lg)[:5]
print('ref top5:', [(int(t), round(float(lg[t]), 3)) for t in top])
if len(sys.argv) > 3:
    lg.astype(np.float32).tofile(sys.argv[3] + '.logits')
    hidden.tofile(sys.argv[3] + '.hidden')
