# Chat on Strata instead of llama.cpp

Status: **proposal.** This swaps the engine behind `vllm-app:8000` from llama.cpp `llama-server` to
[Strata](https://github.com/Niko1221/Strata) (SYCL engine, `q4_lite` 0.1.74). Everything the engine does was
measured by hand on 2026-12-10 on the B70 in a throwaway pod. The manifests in this change were validated
statically, and the prep script was run end to end twice in a GPU-less pod under the same hardened security
context (first run 14 minutes with every download hash-verified, second run under a second and only `run.json`
rewritten), but **the manifest was never run against the GPU**. See "Not tested".

## Why

Same model (Qwen4-35B-A3B-OBLITERATED), same card, same 262,144 context, embedder resident:

| | llama.cpp b13119, Q3_K_M (previous PR) | Strata 0.1.74, Q4_K_M + MTP |
|---|---|---|
| Decode, novel text | 85.6 t/s (83.9-86.7) | about 100-140 t/s (engine-reported 98-142) |
| Prefill, ~200K-token prompt | 776 t/s | ~2,700 t/s (73 s for ~196K tokens) |
| Quant | Q3_K_M (imatrix) | Q4_K_M, a quant the llama.cpp path could not fit |
| Graded suite (50 checks) | 50/50 | 50/50 |
| Completion tokens vs the Qwen3.8 baseline | 1.36x | 1.62x (abort line 2x) |
| Needle at ~200K tokens | passed | passed |
| VRAM free after load, embedder resident | 3.4 GiB | 2.8 GiB at 262K (4.8 GiB at 128K) |

Strata keeps the expert weights in a VRAM cache (10,240 experts, 16.9 GiB) backed by the GGUF in host memory,
and decodes with its MTP head (4 draft tokens). That is where the decode gain comes from; the prefill gain is its
own kernels. The suite is `b70-quality-eval.py` (code, instruction, math, needle, refusal, tool calls), run with
`reasoning_effort: high` through Strata's API.

## Why vision does not work

llama.cpp answered image requests (mradermacher's `mmproj-f16` via `--mmproj-url`). Strata on this card does not,
and this change ships **text only**. `supportsVision` is `false` on the four LiteLLM aliases for that reason.
What is established and what is not:

- Strata's Qwen4 path reads pictures through a separate reader program, `strata-vision`, that loads the model's
  multimodal projector. The engine itself is text-only.
- The SYCL engine package for Intel (`strata-q4-lite-0.1.74-linux-x86_64-sycl`, the one this change installs)
  contains the `strata` binary and its libraries and **no picture reader**. `find / -name 'strata-vision*'` in the
  image finds nothing, and the engine folder lists no reader.
- Strata's own code says where the Intel reader comes from: `strata-vision-sycl` is "built by `setup --backend sycl
  --vision gpu` on a PC that has the oneAPI compiler" (`strata_control/vision_reader.py`). It is not a download.
- Strata's `setup.py` also refuses Qwen4 on Intel Arc outright ("Qwen4-35B-A3B is not offered on Intel Arc cards in
  this release"), so the whole Intel route here is the manual one this change automates. The launcher's own warning
  on the B70 says the card is untested by the project and "pictures or long answers may fail".
- **Not verified:** I never sent an image to Strata. I started it with `--vision off` after seeing the above, so
  "does not work" rests on the package contents and Strata's source, not on a failed request. Consumers that send
  an `image_url` to `chat-local` will get an error from Strata, not a description.

Ways to get pictures back, none done here: build `strata-vision-sycl` from source with the oneAPI compiler and
ship it in an image of ours (a build we would own and rebuild on every Strata release); keep a small llama.cpp
instance for images only (no VRAM left on this card while Strata holds the cache); or wait for upstream to ship
the reader in the Intel package.

## What changes

- `vllm/app/helmrelease.yaml`: image `ghcr.io/niko1221/strata:0.2.29-sycl@sha256:b1a2da45...`; an init container
  `prep` and the server `strata serve --profile /models/strata/run.json --host 0.0.0.0 --port 8000`. The
  controller, Service (`vllm-app:8000`), PVC (`vllm-models-nvme`, now 150Gi), priority class and GPU request are
  unchanged.
- `vllm/app/strata/prep.sh`, `pdl.py` (ConfigMap `vllm-strata`): the prep chain, hash-pinned and idempotent:
  1. install the signed `q4_lite` 0.1.74 package into `/models/strata/components` (the image ships 0.1.73, which
     has no Qwen4 shape; `strata serve` never downloads an engine);
  2. download the OBLITERATUS Q4_K_M GGUF (33 GB, 3 shards) and Unsloth's MTP head, each SHA-256 checked;
  3. write the trunk view, with a patched copy of Strata's `qwen4_split_gguf.py` (below), then `iq_pack.py
     --compat-bf16`, `mtp_qwen4_rt.py` and the uniform 40x256 expert profile;
  4. fetch the pinned tokenizer files and write `run.json`.
- `ExternalSecret vllm` and `ExternalSecret litellm`: `STRATA_API_KEY`. The four `LiteLLMModel` aliases send it as
  `os.environ/STRATA_API_KEY`. Strata will not listen beyond loopback without a key.
- `chat-local-classifier` also sends `reasoning_effort: "off"`. The switch Strata honours is `reasoning_effort`
  (tested: 3 tokens, no reasoning); it was not tested with `chat_template_kwargs.enable_thinking`.
- `ServiceMonitor` sends the key and labels `kv=int8`. `VLLMMemoryRetainedAboveBound` is removed: it detected the
  llama.cpp SYCL host-memory leak, which has no Strata equivalent.

### Why the prep script patches a Strata tool

`tools/qwen4_split_gguf.py` opens shard 1 only. Unsloth's GGUF keeps the whole trunk in shard 1; OBLITERATUS's has
a metadata-only shard 1 and the trunk in shards 2 and 3, so the tool writes **0 tensors** and `iq_pack.py` then
reports "no expert tensors". `prep.sh` inserts a loop over the sibling shards at run time and asserts the two
anchor lines still exist, so an upstream change fails the init container loudly instead of silently. The PLE table
(`per_layer_token_embd`, IQ4_NL, 11.5 GB) is in shard 2 of this GGUF, and `--ple-gguf` must name that shard.

### Settings that differ from the launcher's defaults, and why

`--vram-reserve-mib 2048`, no `--kv-resident`, `--stream-experts`, `--spec 4 --spec-min-p 0.5`: the launcher's
Intel defaults (`--kv-resident 32768`, MTP spec 3) die on the first request on a B70 (Niko1221/Strata#8104).
`STRATA_VERIFY_NO_HOST=1` is not set: it gives silent wrong text when the experts do not fit VRAM (#8581).

## Before merging

1. Add the field `STRATA_API_KEY` (a 24-byte hex string, `openssl rand -hex 24`) to the 1Password item `vllm`
   **first**. LiteLLM resolves `os.environ/STRATA_API_KEY` at startup; without the field the `litellm` ExternalSecret
   fails to render and the proxy keeps its old secret, but the aliases would then send no valid key.
2. Merge PR #2987 first (or take its `postRenderers` block, which this change repeats with 3600). The Deployment's
   default 600 s progress deadline already failed one rollout (#2986). Expect about 17 minutes of chat downtime on
   the first rollout: 14 minutes of download and prep (measured) plus the 2 minute load. Chat is the only consumer
   of the B70 besides the embedder, which stays up.
3. The old `/models/llama` (30 GB of llama.cpp GGUF) stays on the claim until deleted by hand.

## Not tested

- **The manifest on the GPU.** The trial ran `strata serve` from a hand-built pod with default capabilities. This
  change drops all capabilities and sets `allowPrivilegeEscalation: false`, as the llama.cpp pod does. Strata locks
  part of the experts in memory (`mlock`), and whether that works without `IPC_LOCK` under `drop: ALL` is not known.
  First thing to check after a rollout: read the engine log for any memory-lock warning, and
  `/health` must report `"loaded": true`.
- **Steady-state memory.** The 28Gi request and 56Gi limit are not measured. The trial pod's cgroup held 2.3 GiB
  anonymous plus 51 GiB of page cache, which includes the downloads. Re-baseline `VLLMMemory*` after a day.
- **`/metrics` scrape and the dashboards.** Strata exports `vllm:*` series; the kromgo queries in
  `monitoring/kromgo/app/resources/config.yaml` read `llamacpp:*` (tokens per second, requests in flight) and will
  go empty until rewritten. Strata exports no "seconds spent decoding" counter, so tokens per second needs another
  derivation.
- **Tool calls through LiteLLM.** The graded suite exercises 6 tool-call cases directly against Strata (6/6); the
  LiteLLM proxy path was not run.
- **Long uptime and concurrency.** The trial ran about an hour, with 4 concurrent suite requests on one slot.
- **Drafter acceptance on the abliterated trunk.** The MTP head is Unsloth's, trained on the stock model. Output is
  verified by the main model so quality is unaffected, but decode of 98-142 t/s against 97-135 t/s on the stock Unsloth quant in the same
  test shows no clear loss, but acceptance was not measured separately.

## Rollback

Revert this change. Chat returns to llama.cpp Qwen4 (Q3_K_M) from the previous PR; its cache in `/models/llama`
is still on the claim if it was not deleted, otherwise it re-downloads (about 8 minutes).

## Re-running the trial by hand

The trial pod, config and results are described in the PR. The prepared files from the trial may still be on the
claim `ai/strata-trial-data` (delete it when this is decided).
