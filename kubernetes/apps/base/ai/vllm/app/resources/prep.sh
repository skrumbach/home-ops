#!/bin/bash
# Prepares Qwen4-35B-A3B-OBLITERATED (Q4_K_M) for the Strata SYCL engine on the B70, then writes the run config.
# Runs as the `prep` init container on every pod start. The heavy steps (about 63 GB, 25 minutes the first
# time) are guarded by a stamp, so a restart only rewrites run.json. Bump PREP_ID to redo them.
#
# Why this is not just `strata launch`: Strata's setup refuses Qwen4 on Intel Arc ("not offered on Intel Arc
# cards in this release"), and its trunk-view tool reads shard 1 only, which holds the trunk in Unsloth's GGUF
# but not in OBLITERATUS's (trunk in shards 2-3). Everything below was run by hand on 2026-12-10; see strata.md.
set -euo pipefail

PY=/opt/strata/terminal/python/bin/python3
R=${STRATA_ROOT:-/models/strata}
PREP_ID=v1
export STRATA_COMPONENTS_DIR=$R/components
mkdir -p "$R"/obl "$R"/src "$R"/components

OBL=https://huggingface.co/OBLITERATUS/Qwen4-35B-A3B-OBLITERATED-GGUF/resolve/main
fetch() { # url dest sha256
  [ -f "$2" ] && return 0
  "$PY" /config/pdl.py "$1" "$2" "$3" "${DL_THREADS:-6}"
}

if [ "$(cat "$R/.prepared" 2>/dev/null || true)" != "$PREP_ID" ]; then
  # 1. The engine: the signed q4_lite 0.1.74 SYCL package, into a folder that survives restarts. `strata serve`
  #    never downloads an engine, so without this the pod would have only the image's 0.1.73 (no Qwen4 shape).
  fetch https://github.com/Niko1221/Strata/releases/download/v0.2.26/strata-q4-lite-0.1.74-linux-x86_64-sycl.tar.gz \
    "$R/src/q4lite-0.1.74-sycl.tar.gz" 4a1a2d774dc95cc918c828c34cce89a78477ebb1d6757915f6f1de59b26e4c5a
  strata components install-file --components-dir "$R/components" --backend sycl "$R/src/q4lite-0.1.74-sycl.tar.gz"

  # 2. The model (OBLITERATUS, the official GGUF of the abliterated weights; no MTP block in the file) and
  #    Unsloth's MTP head (the drafter; it works with the abliterated trunk, only acceptance could differ).
  fetch "$OBL/Qwen4-35B-A3B-OBLITERATED-Q4_K_M-00001-of-00003.gguf" "$R/obl/Qwen4-35B-A3B-OBLITERATED-Q4_K_M-00001-of-00003.gguf" 837cae35911f4811ed40f7554f501d321f2fe1c02f75288b481a5501ecb767b9
  fetch "$OBL/Qwen4-35B-A3B-OBLITERATED-Q4_K_M-00002-of-00003.gguf" "$R/obl/Qwen4-35B-A3B-OBLITERATED-Q4_K_M-00002-of-00003.gguf" 6ee657cf18198d9bdc7cae1a6dc5123200b4dd0a65d3bc1060e77d56d27c6520
  fetch "$OBL/Qwen4-35B-A3B-OBLITERATED-Q4_K_M-00003-of-00003.gguf" "$R/obl/Qwen4-35B-A3B-OBLITERATED-Q4_K_M-00003-of-00003.gguf" d99e15d41a3b1a53095f8ee66c0e2b799cf7e69efa00827cd971cbff75ca97ec
  fetch https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf \
    "$R/src/mtp-Qwen4-35B-A3B-Q8_0.gguf" 09ee7bbed8eb6e8108c4d5eadbfb34f24e899a74ebae65a6675e7b0d660d7cf6

  cd /opt/strata/terminal
  # 3. The trunk view. tools/qwen4_split_gguf.py opens shard 1 only; this copy reads every shard.
  "$PY" - <<'PYEOF'
s = open("tools/qwen4_split_gguf.py").read()
a = "    r = gguf.GGUFReader(str(src))\n"
b = "    for t in r.tensors:\n        if t.name.startswith(drop_prefix)"
assert s.count(a) == 1 and s.count(b) == 1, "tools/qwen4_split_gguf.py changed upstream: redo the multi-shard patch"
s = s.replace(a, a + (
    "    import re as _re\n"
    "    _m = _re.search(r\"-(\\d{5})-of-(\\d{5})\\.gguf$\", src.name)\n"
    "    readers = [r]\n"
    "    if _m:\n"
    "        for _i in range(2, int(_m.group(2)) + 1):\n"
    "            readers.append(gguf.GGUFReader(str(src.with_name(src.name[:_m.start()] + \"-%05d-of-%05d.gguf\" % (_i, int(_m.group(2)))))))\n"))
s = s.replace(b, "    for t in [_t for _r in readers for _t in _r.tensors]:\n        if t.name.startswith(drop_prefix)")
open("tools/qwen4_split_multi.py", "w").write(s)
PYEOF
  rm -f "$R/trunk40.gguf"
  "$PY" tools/qwen4_split_multi.py --gguf "$R/obl/Qwen4-35B-A3B-OBLITERATED-Q4_K_M-00001-of-00003.gguf" --out "$R/trunk40.gguf.part"
  mv "$R/trunk40.gguf.part" "$R/trunk40.gguf"

  # 4. The pack (dense weights, BF16-narrowed for the engine; experts stay in the GGUF), the MTP runtime, and
  #    the uniform 40 x 256 expert profile.
  rm -rf "$R/pack" "$R/mtp-rt"
  "$PY" tools/iq_pack.py --gguf "$R/trunk40.gguf" --out "$R/pack" --compat-bf16
  "$PY" tools/mtp_qwen4_rt.py --gguf "$R/src/mtp-Qwen4-35B-A3B-Q8_0.gguf" --out "$R/mtp-rt"
  "$PY" - <<PYEOF
import sys
sys.path.insert(0, "/opt/strata/terminal")
from strata_control import qwen4_family
qwen4_family.write_uniform_profile("$R/expert-profile-40x256.bin")
PYEOF

  # 5. The tokenizer: Strata reads vocab.json / merges.txt from the pack (cut from this GGUF) plus Qwen's
  #    tokenizer_config / chat template / generation config, pinned by hash.
  rm -rf "$R/tokenizer"; mkdir -p "$R/tokenizer"
  TOK=https://huggingface.co/strata-engine/Qwen4-35B-A3B-Strata/resolve/main/tokenizer
  fetch "$TOK/tokenizer.json" "$R/tokenizer/tokenizer.json" acfb8b5f1aefe5b6705cb33f4bd82e0525efcd6c26658f26a15397696983262e
  fetch "$TOK/tokenizer_config.json" "$R/tokenizer/tokenizer_config.json" 316eca8075beddb07a7b31357de252d0a208b9e550d44ec723459e46c8dafda9
  fetch "$TOK/chat_template.jinja" "$R/tokenizer/chat_template.jinja" 33d8fe1cbc49b3320af4afe54b00b9cb14dbf26745e2284fa601bbf46eb958e0
  fetch "$TOK/generation_config.json" "$R/tokenizer/generation_config.json" fd7aeda4b1c5c23c80381ab32a06bde66a1da9a0266a3ae75eff7395c83a09fc
  cp "$R/pack/tokenizer/vocab.json" "$R/pack/tokenizer/merges.txt" "$R/pack/tokenizer/token_type.json" "$R/tokenizer/"

  echo "$PREP_ID" > "$R/.prepared"
fi

# 5b. The picture projector (mmproj): the same file llama.cpp used (mradermacher's f16, 0.9 GB). The reader program
#     itself is built by the `vision` init container (vision-build.sh) into $R/vision. Outside the stamp: fetch is
#     idempotent, and a pod restarted after a PREP_ID bump still finds it.
mkdir -p "$R/vision"
fetch https://huggingface.co/mradermacher/Qwen4-35B-A3B-OBLITERATED-GGUF/resolve/main/Qwen4-35B-A3B-OBLITERATED.mmproj-f16.gguf \
  "$R/vision/Qwen4-35B-A3B-OBLITERATED.mmproj-f16.gguf" df84e098ede759c16de999fb08fa14f3f67931bf3419e20e3b37bcc204799d41

# 6. The run config, rewritten every start so CHAT_MODEL_ID and the context follow the manifest.
#    These are the flags the 2026-12-10 trial ran with, not the launcher's defaults: the launcher's B-series
#    defaults (--kv-resident 32768, MTP spec 3) die on the first request on a B70 (Niko1221/Strata#8104).
#    Not set, on purpose: STRATA_VERIFY_NO_HOST=1 (silent wrong text when the experts do not fit VRAM, #8581).
"$PY" - <<PYEOF
import json, os
R = "$R"
O = R + "/obl/Qwen4-35B-A3B-OBLITERATED-Q4_K_M-%s-of-00003.gguf"
cfg = {
    "exe": "component:strata-q4-lite",
    "args": [
        "--pack", R + "/pack",
        "--native", R + "/trunk40.gguf", "--native-dense-gguf", R + "/trunk40.gguf",
        # The per-layer embedding table sits in shard 2 of this GGUF (shard 1 holds no tensors).
        "--ple-gguf", O % "00002",
        "--expert-profile", R + "/expert-profile-40x256.bin",
        "--expert-cache", "auto", "--prefill", "4096",
        # 2 GiB of VRAM kept free for the embedder and the driver; the cache takes the rest (10240 experts).
        "--vram-reserve-mib", "2048",
        "--kv", "int8", "--max-context", os.environ.get("STRATA_CONTEXT", "262144"),
        "--stream-experts",
        "--spec", "4", "--spec-min-p", "0.5", "--mtp", R + "/mtp-rt",
    ],
    "cwd": "/opt/strata/terminal",
    "tokenizer": R + "/tokenizer",
    "model_name": os.environ["CHAT_MODEL_ID"],
    "arch": "qwen4exp_q4_lite",
    "log": "/tmp/strata-engine.log",
    "lib_dirs": [],
    "port": 8000,
    "drafting": "mtp",
    "effort": "high",
    "thinking": "on",
    "qwen4_mtp": R + "/mtp-rt",
    "qwen4_mtp_mode": "auto",
    "backend": "sycl",
    "env": {"STRATA_VERIFY_DEVICE_PLAN": "1"},
    # Pictures: the CPU reader built by the vision init container. gpu=false keeps it off the card (the SYCL reader
    # takes about 1.4 GiB of the roughly 3.2 GiB that is free). "model" is required by the server's reader launcher
    # and ignored by the reader. The server adds --vision to the engine arguments by itself when this section is
    # there (it logs a note saying so); that is exactly the configuration that was tested on the B70.
    "vision": {
        "exe": R + "/vision/strata-vision",
        "mmproj": R + "/vision/Qwen4-35B-A3B-OBLITERATED.mmproj-f16.gguf",
        "model": R + "/trunk40.gguf",
        "gpu": False, "threads": 8, "max_tokens": 300,
    },
}
json.dump(cfg, open(R + "/run.json", "w"), indent=1)
print("wrote", R + "/run.json")
PYEOF
