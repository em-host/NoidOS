# Checks one of PyTorch's fast attention kernels (AOTriton on AMD) against the exact one.
# Exit 0: works. 1: wrong results or crashes. 2: not available for this card. 3: no GPU.
import sys

import torch
import torch.nn.functional as F
from torch.nn.attention import SDPBackend, sdpa_kernel

name = sys.argv[1]
backend, can_use = {
    "flash": (SDPBackend.FLASH_ATTENTION, torch.backends.cuda.can_use_flash_attention),
    "mem_efficient": (SDPBackend.EFFICIENT_ATTENTION, torch.backends.cuda.can_use_efficient_attention),
}[name]
if not torch.cuda.is_available():
    sys.exit(3)

torch.manual_seed(0)
dev = torch.device("cuda")
usable = False
# Head sizes of the common model families; 77 is a text encoder's length (cross-attention).
for dim in (40, 64, 80, 128):
    for kv_len in (1024, 77):
        q = torch.randn(1, 8, 1024, dim, device=dev) * 2
        k = torch.randn(1, 8, kv_len, dim, device=dev)
        v = torch.randn(1, 8, kv_len, dim, device=dev)
        with sdpa_kernel(SDPBackend.MATH):
            ref = F.scaled_dot_product_attention(q, k, v)
        for dtype in (torch.float16, torch.bfloat16):
            qd, kd, vd = q.to(dtype), k.to(dtype), v.to(dtype)
            if not can_use(torch.backends.cuda.SDPAParams(qd, kd, vd, None, 0.0, False, False), False):
                continue
            usable = True
            try:
                with sdpa_kernel(backend):
                    out = F.scaled_dot_product_attention(qd, kd, vd)
                torch.cuda.synchronize()
            except RuntimeError as e:
                print(f"comfyui: {name} attention fails (head size {dim}, {dtype}): {e}", file=sys.stderr)
                sys.exit(1)
            err = ((out.float() - ref).abs().max() / ref.abs().max()).item()
            if not err < 5e-2:
                print(f"comfyui: {name} attention is wrong on this card (head size {dim}, {dtype}, error {err:.1e})",
                      file=sys.stderr)
                sys.exit(1)

print(f"comfyui: {name} attention {'works' if usable else 'is not available'} on this card", file=sys.stderr)
sys.exit(0 if usable else 2)
