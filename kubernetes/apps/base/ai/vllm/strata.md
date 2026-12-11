# Chat on Strata instead of llama.cpp

Status: **proposal.** This swaps the engine behind `vllm-app:8000` from llama.cpp `llama-server` to
[Strata](https://github.com/Niko1221/Strata) (SYCL engine, `q4_lite` 0.1.74). Everything the engine does was
measured by hand on 2026-12-10 on the B70 in a throwaway pod. The manifests in this change were validated
statically, and the prep script was run end to end twice in a GPU-less pod under the same hardened security
context (first run 14 minutes with every download hash-verified, second run under a second and only `run.json`
rewritten), but **the manifest was never run against the GPU**. Pictures and `--batch` were measured in a third
trial on 2026-12-10 (see "Vision" and "Parallelism"); the vision init container was then run in a GPU-less pod under
its real security context. See "Not tested".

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

## Vision

llama.cpp answered image requests (mradermacher's `mmproj-f16` via `--mmproj-url`). Strata's Qwen4 path reads
pictures through a separate reader program, `strata-vision`, that loads the same projector; the engine itself is
text-only. The Intel engine package (`strata-q4-lite-*-sycl`) contains no reader and Strata's `setup.py` refuses
Qwen4 on Intel Arc, so nothing provides one. An earlier version of this change shipped text only for that reason.

**The reader is MIT source in Strata's repo (`terminal/tools/vision`), plain C++ with no llama.cpp inside, and we
build it.** Measured on the B70 with engine 0.1.74 and 0.1.78, Strata v0.2.29, 2026-12-10:

- **CPU reader** (what this change ships): a 553 KB binary built in about a minute with cmake and a C++ compiler
  (`-DSTRATA_PORTABLE=ON`, AVX2 baseline, kernel tier picked at run time). No VRAM. Loads in about 1 s; a new
  picture takes about 2 to 4 s including the answer, a repeated one under 1.5 s; the first request after a start
  takes 13 to 18 s (one-off warm-up). Answers were correct on two test images (four colored quadrants; three
  stripes with a circle). VRAM free after load stays 3,244 MiB at 262K context.
- **SYCL (GPU) reader**, built with oneAPI DPC++ 2026.2.1 (`-DSTRATA_VISION_SYCL=ON`): also correct, 0.5 s per
  picture after warm-up, no loss of text decode speed, but **935 MiB of VRAM** and 1,810 MiB free after load
  (about 1.4 GiB less). Not shipped: it needs the 5 GB oneAPI toolchain to build and the card has little room.
- The engine has no picture support to switch on: the server adds `--vision` itself when `run.json` has a
  `"vision"` section (`exe`, `mmproj`, `model`, `gpu`). No change to Strata's launcher is needed.

`vision-build.sh` (init container `vision`, ubuntu 24.04 pinned by digest) installs the toolchain with apt, fetches
Strata's source **by commit** (`3f72fa2`, the v0.2.29 tag), compiles the reader and writes
`/models/strata/vision/strata-vision`. It is stamp-guarded; the first boot gains about 5 minutes. The reader and the
server in the image must agree on the picture protocol, so keep the commit on the same release as the image tag.
`prep.sh` fetches the mmproj (SHA-256 pinned) and writes the `vision` section.

## Parallelism: measured, not enabled

Strata's launcher says "Intel Arc: no slots until a gate says so", but that gate sits on a different code path than
the one this change uses. The engine takes `--batch N` (N requests decode together, each in its own session) and the
image's stock server passes it through when it is in the run config's `args`. Short generations (400 tokens each,
64K context per slot):

| | 4 streams, total | per stream | VRAM free |
|---|---|---|---|
| this change (one slot, 262K) | 92 tok/s, **queued one at a time** | 83 to 93 | 3,244 MiB |
| `--batch 2` | 110 (two pairs) | about 55 | 3,827 MiB |
| `--batch 4` | **154 to 160** | about 40 | 2,173 MiB (0.1.74), 3,082 MiB (0.1.78) |
| llama.cpp (previous PR) | 114 | 31 | |

Each slot costs 0.81 GiB of VRAM at 64K context, so more slots means less context per slot, not 262K each.

**It is not safe.** Two simultaneous prompts of about 6K tokens or more (and four of 18K) make the engine abort
(`SIGABRT`, "a batch window failed ... the GPU stopped waiting for the plan for its GPU share"), on both 0.1.74 and
0.1.78. The server does not restart the engine, so every request then returns 503 until the pod restarts. Short
concurrent prompts, one long prompt at a time (18K tokens in 7.5 s), and a picture sent while a text stream was
running all worked. The threshold below 6K tokens, and whether `--batch 2` avoids it, are not known. Agent clients
send long prompts, so this change keeps one slot and **does not set `--batch`**. The way to try it again is to add
`--batch 4` and `"parallel": 4` to `run.json`'s args and lower `--max-context` to 65536.

## What changes

- `vllm/app/helmrelease.yaml`: image `ghcr.io/niko1221/strata:0.2.29-sycl@sha256:b1a2da45...`; an init container
  `prep` and the server `strata serve --profile /models/strata/run.json --host 0.0.0.0 --port 8000`. The
  controller, Service (`vllm-app:8000`), PVC (`vllm-models-nvme`, now 150Gi), priority class and GPU request are
  unchanged.
- `vllm/app/resources/prep.sh`, `pdl.py` (ConfigMap `vllm-strata`): the prep chain, hash-pinned and idempotent:
  1. install the signed `q4_lite` 0.1.74 package into `/models/strata/components` (the image ships 0.1.73, which
     has no Qwen4 shape; `strata serve` never downloads an engine);
  2. download the OBLITERATUS Q4_K_M GGUF (33 GB, 3 shards) and Unsloth's MTP head, each SHA-256 checked;
  3. write the trunk view, with a patched copy of Strata's `qwen4_split_gguf.py` (below), then `iq_pack.py
     --compat-bf16`, `mtp_qwen4_rt.py` and the uniform 40x256 expert profile;
  4. fetch the pinned tokenizer files and write `run.json`.
- `vllm/app/resources/vision-build.sh` and an init container `vision`: builds the CPU picture reader (above). `prep.sh`
  also fetches the mmproj and `run.json` gets a `vision` section. `supportsVision` is back to `true` on the four
  LiteLLM aliases, as before this change.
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
   default 600 s progress deadline already failed one rollout (#2986). Expect about 22 minutes of chat downtime on
   the first rollout: 14 minutes of download and prep (measured), about 5 minutes to build the picture reader, plus
   the 2 minute load. Chat is the only consumer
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
- **Pictures through this manifest.** The reader built and the `run.json` it produces was fed through Strata's own
  argument builder (`--vision` kept) in a GPU-less pod under this security context, and the reader encoded a test
  picture there. Pictures were answered on the B70 from a hand-built pod with the same `vision` section, not from
  this manifest, and not through LiteLLM. The 50-item quality suite and the agent suite were not rerun with pictures
  on. Only 448x448 and 640x480 synthetic images were tried: a large photograph on the CPU reader is untested
  (Strata's own docs say its cost grows with the patch count).
- **`vision-build.sh` needs the network on first boot:** the Ubuntu mirrors and github.com. It fails loudly (the
  pod stays in Init) if either is unreachable.
- **Drafter acceptance on the abliterated trunk.** The MTP head is Unsloth's, trained on the stock model. Output is
  verified by the main model so quality is unaffected, but decode of 98-142 t/s against 97-135 t/s on the stock Unsloth quant in the same
  test shows no clear loss, but acceptance was not measured separately.

## Rollback

Revert this change. Chat returns to llama.cpp Qwen4 (Q3_K_M) from the previous PR; its cache in `/models/llama`
is still on the claim if it was not deleted, otherwise it re-downloads (about 8 minutes).

## Re-running the trial by hand

The trial pods, configs and results are described in the PR comments. The trial volume `ai/strata-trial-data` was
deleted on 2026-12-10 once the vision work was done, so nothing from the trials is left on the cluster: a re-run
starts from the first-boot `prep` and `vision` steps of this change (about 22 minutes).
