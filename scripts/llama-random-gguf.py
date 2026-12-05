#!/usr/bin/env python3
# Writes a GGUF with Qwen2.5-0.5B-Instruct's shapes and tokenizer but
# random Q8_0 weights, for llama-gpu-demo.sh when no real model can be
# downloaded. Its text is gibberish, but its tokens/sec are a real
# 0.5B model's, and greedy decoding gives the same tokens on every
# backend that computes correctly.
#
#   llama-random-gguf.py LLAMA_CPP_DIR OUT.gguf [SEED]
import sys

import numpy as np

src, out = sys.argv[1], sys.argv[2]
seed = int(sys.argv[3]) if len(sys.argv) > 3 else 9
sys.path.insert(0, src + "/gguf-py")
import gguf  # noqa: E402

vocab = gguf.GGUFReader(src + "/models/ggml-vocab-qwen2.gguf")
arch = "qwen2"
n_embd, n_layer, n_head, n_head_kv, n_ff = 896, 24, 14, 2, 4864
head = n_embd // n_head
n_vocab = len(vocab.fields["tokenizer.ggml.tokens"].data)

w = gguf.GGUFWriter(out, arch)
w.add_name("random-qwen2.5-0.5b")
w.add_block_count(n_layer)
w.add_context_length(32768)
w.add_embedding_length(n_embd)
w.add_feed_forward_length(n_ff)
w.add_head_count(n_head)
w.add_head_count_kv(n_head_kv)
w.add_rope_freq_base(1000000.0)
w.add_layer_norm_rms_eps(1e-6)
w.add_file_type(gguf.LlamaFileType.MOSTLY_Q8_0)

# The tokenizer, copied from llama.cpp's vocab-only Qwen2 file.
for name, field in vocab.fields.items():
    if not name.startswith("tokenizer."):
        continue
    t = field.types
    if t[0] == gguf.GGUFValueType.ARRAY:
        vals = [field.contents(i) for i in range(len(field.data))]
        w.add_array(name, vals)
    else:
        w.add_key_value(name, field.contents(), t[0])

rng = np.random.default_rng(seed)


def q8(name, *shape, std=0.02):
    a = (rng.standard_normal(shape, dtype=np.float32) * std).astype(np.float32)
    w.add_tensor(name, gguf.quants.quantize(a, gguf.GGMLQuantizationType.Q8_0),
                 raw_shape=gguf.quants.quant_shape_to_byte_shape(a.shape, gguf.GGMLQuantizationType.Q8_0),
                 raw_dtype=gguf.GGMLQuantizationType.Q8_0)


def f32(name, a):
    w.add_tensor(name, a.astype(np.float32))


q8("token_embd.weight", n_vocab, n_embd)  # tied: no output.weight, as in Qwen2.5-0.5B
f32("output_norm.weight", np.ones(n_embd))
for i in range(n_layer):
    p = f"blk.{i}."
    f32(p + "attn_norm.weight", np.ones(n_embd))
    f32(p + "ffn_norm.weight", np.ones(n_embd))
    q8(p + "attn_q.weight", n_embd, n_embd)
    q8(p + "attn_k.weight", n_head_kv * head, n_embd)
    q8(p + "attn_v.weight", n_head_kv * head, n_embd)
    q8(p + "attn_output.weight", n_embd, n_embd)
    f32(p + "attn_q.bias", rng.standard_normal(n_embd) * 0.02)
    f32(p + "attn_k.bias", rng.standard_normal(n_head_kv * head) * 0.02)
    f32(p + "attn_v.bias", rng.standard_normal(n_head_kv * head) * 0.02)
    q8(p + "ffn_gate.weight", n_ff, n_embd)
    q8(p + "ffn_up.weight", n_ff, n_embd)
    q8(p + "ffn_down.weight", n_embd, n_ff)

w.write_header_to_file()
w.write_kv_data_to_file()
w.write_tensors_to_file()
w.close()
