# Installed by the comfyui launcher as custom_nodes/noid-amd-attention on AMD, where nixpkgs'
# AOTriton (PyTorch's fast attention) gave wrong results. ComfyUI wraps attention in
# sdpa_kernel() with its own backend list, which switches disabled backends back on, so they
# are taken out of that list too; the global switch covers custom nodes that call PyTorch
# directly.
import logging
import os

import torch
from torch.nn.attention import SDPBackend

import comfy.ops

BACKENDS = {"flash": SDPBackend.FLASH_ATTENTION, "mem_efficient": SDPBackend.EFFICIENT_ATTENTION}

broken = [name for name in os.environ.get("COMFY_SDPA_DISABLE", "").split() if name in BACKENDS]
priority = getattr(comfy.ops, "SDPA_BACKEND_PRIORITY", None)
for name in broken:
    getattr(torch.backends.cuda, f"enable_{name}_sdp")(False)
    if priority is not None and BACKENDS[name] in priority:
        priority.remove(BACKENDS[name])
if broken:
    logging.info("[noid] PyTorch fast attention off (nixpkgs build gives wrong results on AMD): %s", ", ".join(broken))

NODE_CLASS_MAPPINGS = {}
