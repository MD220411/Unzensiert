# Planner: spreading models over GPUs and main memory

The planner (`scripts\Plan-Models.ps1`, computation in `scripts\lib\Planner.ps1`) works out
for every computer how a model is spread fastest over its graphics cards and main memory:
how many layers on which card, in which order, which experts into main memory, where the
image encoder goes and which context size. The installer calls it after the download; the
result is stored in `config\machine.json`.

Without the planner llama.cpp distributes the model itself (`--fit`). That makes sure
everything fits, but not that it is fast: on the development computer (RTX 5070 Ti +
RTX 3060) `local-coder` produced 44 tokens/s that way, about 60 with the split of 70/30 found
by hand, and 66 to 71 with the plan (measured, see below).

## The computation

**Memory.** For a given distribution llama.cpp itself estimates how many MiB of weights,
context and compute buffers end up on each device (`llama-fit-params --fit-print on`, about
half a second per call). The planner adds what this estimate does not know about and
compares with the free memory llama.cpp reports:

| Addition | Value | Origin |
|---|---|---|
| Reserve per card | 1024 MiB | CUDA context of the server (650 MiB measured, 540 of which are already missing from the reported free memory) and room for the measuring processes the router briefly starts for the other models after every start (about 550 MiB each). With 512 MiB a model crashed at that moment. |
| MTP drafting | 1408 MiB on the card with the last layers | own context and buffers of the draft, measured 1375 MiB at 128k |
| Draft model of its own (`spec-draft-model`) | file size + 1408 MiB on the fastest card | an MTP head in a file of its own, such as that of Qwen 3.8 Flash-Next |
| Image encoder | file size + 256 MiB | on the card that still has enough room afterwards, otherwise on the processor |

**Speed.** For every generated token every weight is read once, in a mixture-of-experts model
only the active experts (8 of 256). The time per token is therefore roughly

    t = Σ over all devices (MiB read on the device × microseconds per MiB of the device)

The MiB read follow from the estimate of llama.cpp: weights on the device, minus the inactive
experts and the token embedding that main memory only holds. The planner measures the
microseconds per MiB once per model (**calibration**, about half a minute) with
`llama-bench`: once on the processor only, then once per card "this card filled first". Each
run is an equation whose unknowns are the microseconds per MiB of the cards; a small linear
system of equations gives them. That needs no table of card data and works for AMD and Intel
as well.

On the development computer this gave 1.38 µs/MiB for the RTX 5070 Ti (≈ 760 GB/s),
3.57 µs/MiB for the RTX 3060 (≈ 294 GB/s) and 19.9 µs/MiB for main memory. The ratio of the
cards (2.6) matches that of the manufacturer figures (896 to 360 GB/s, 2.5). Two splits that
only move weights between the cards gave the same difference (2.16 and 2.10 µs per MiB
moved).

**Search.** For every context size (128k, 96k, 64k, 32k):

1. The fastest card is filled first, as far as it fits (binary search over the number of
   layers, each probe with the estimate of llama.cpp), then the next one. The fastest card
   comes last in the device list (`--device`): that way it gets the output layer and the MTP
   layer, which are read several times per token during drafting.
2. If not everything fits on the cards, with a mixture-of-experts model experts move to main
   memory first (`--n-cpu-moe`, as few as needed): from there only the few active ones are
   read per token. Only after that, and right away with dense models, do the first layers
   stay in main memory.
3. The time per token is predicted with the formula above.

The largest context size from `minCtx` (64k) up is chosen whose time is at most
`speedTolerance` (15 %) above the fastest one. More context is worth some speed: in the
benchmark the task `longcontext` only passed with 128k.

**One context per session.** `claude-local` sets the window of a session to the smallest model
of the `/model` choice, so a switch does not make any model overflow. The planner therefore
computes the default model first; the other models of the choice get at least its context if
it fits for them. Otherwise `local-fast` would have got 64k on the development computer
(200.8 instead of 171.2 tok/s) and every session with `local-coder` would have shrunk to 64k.

**Cache of earlier conversations.** Every model process of `llama-server` keeps the state of
earlier conversations in main memory, so that a conversation that comes back does not have
to be read in again (`--cache-ram`, 8 GiB by default). With the Qwen 3.6 models one entry is
3.4 to 7.4 GB (they keep up to 32 checkpoints of their recurrent state per conversation), so
the default holds a single conversation: when two conversations take turns, for example two
sessions or a session and a side request, each one is read in completely every time
(measured on the development computer: prompts of 53,000 to 60,000 tokens, 63 to 74 s each).
The planner therefore gives every model what is left of the main memory after `ramReserveGiB`
and the model's own share there, divided by `modelsMax` of `config\server.json` (that many
models can be loaded at once), at most `cacheRamMaxGiB`. If that is not more than the 8 GiB of
llama.cpp, the option stays out. On the development computer (128 GB) that is 32 GiB per
model. The limit is not reserved: the cache only takes memory for conversations that are
actually kept. Measured with two conversations of about 33,000 tokens and 37 requests each,
taking turns: with 8 GiB each one was read in completely when it came back (35 to 36 s), with
32 GiB only the new 300 tokens (0.8 s).

**Weights in main memory: measured variants.** When a plan leaves experts or whole layers in
main memory, two things change the speed that the formula does not know: to read a prompt the
cards fetch those weights from main memory once per batch of tokens, and while writing every
token crosses from the card to the processor and back at every layer whose experts are there.
The planner therefore measures up to three variants with `llama-bench` (writing 32 tokens,
reading 2,048) and takes the one with the least time per written token, counting 2.2 tokens
read per token written (`readPerWrittenToken`, the ratio of the agent runs):

1. the plan as computed,
2. the same with a batch size of 2,048 for reading (`hostUbatch`; the larger buffers are part
   of the memory estimate, so the plan may move a few more experts to main memory),
3. with several cards and experts in main memory: batch 2,048 and the **fastest card first**
   in the device order. It then takes the first layers, those whose experts are in main
   memory, and the slowest card the last layers with their experts and the output layer.

Measured with Qwen 3.8 Flash-Next (experts of 36 of 48 layers in main memory, RTX 5070 Ti
+ RTX 3060 at PCIe x4, 2026-11-19):

| Variant | Writing | Reading 2,048 tokens |
|---|---|---|
| as computed (RTX 3060 first, batch 512) | 22.2 tok/s | 159 tok/s |
| batch 2,048 | | 398 tok/s |
| batch 2,048, RTX 5070 Ti first | 29.0 tok/s | 844 tok/s |

In the server with 128k context and MTP the third variant gave 26.7 instead of 22.4 tok/s
writing and 590 instead of 121 tok/s reading 26,000 tokens. A plan with all weights on the
cards (`local-coder`) is not touched.

**Experts in main memory: the expert cache.** llama.cpp can keep the experts used most on the
cards while all of them stay in main memory (`--moe-cache-mib`); of the experts not cached the
processor computes a share (`--moe-cache-cpu-share`), the rest is copied to the card. When the
plan taken so far keeps experts in main memory, the planner builds one more variant: every
expert in main memory, every layer still on the cards, and the room this frees there as cache
(llama.cpp splits it over the cards like the layers, so the fullest card decides; at least
`moeCache.minMiB`). `llama-bench` has no option for the cache, so the plan so far and this
variant are measured through the server, with MTP as the model runs later: four answers of
400 tokens after one that warms up (median) and reading about 26,000 tokens, about a minute
each. The one with the least time per written token is taken, as above.

Measured with `local-fast` on the RTX 5070 Ti alone (2026-11-30, 128k, batch 2,048, six answers
each, median of the last five):

| Variant | Writing | Reading 26,000 tokens |
|---|---|---|
| experts of 24 layers in main memory (as computed) | 83 tok/s | 1,660 tok/s |
| every expert there, 8,200 MiB cached, share 0 | 111 tok/s | 1,450 tok/s |
| every expert there, 8,200 MiB cached, share 0.9 | 126 tok/s | 1,455 tok/s |
| every expert there, 8,600 MiB cached, share 0.9 | 132 tok/s | 1,490 tok/s (card at 15.1 of 16 GB, too close) |

The first answer of a model just loaded is far slower (4.8 tok/s once): weights come from the
disk and the cache fills. Reports of others go both ways (a model of 256 experts became slower
with the cache on an 8 GB card), hence the measurement on every computer. A draft model of its own (an MTP head in a file of its own,
`spec-draft-model`) always goes to the fastest card; the MTP layer inside the model stays on
the card with the last layers.

**Slots: several requests at the same time.** An agent model can serve the author and its
helpers at once (several reviewers of the second look, a tester, parallel attempts):
`llama-server --parallel N` with one context shared by all slots (`--kv-unified`). A request
that runs alone has the whole window. A slot that waits is saved to main memory when another
one starts (`--cache-idle-slots`, on by default, needs the cache in main memory). Each further
slot costs memory: its state, which `llama-fit-params` counts with `-np`, and, for models that
guess ahead with MTP, buffers of its own on every card with layers, which the estimate leaves
out (`mtpSlotMiBPerKEmbd` per 1,024 of the model width). `llama-fit-params` does not know
`--kv-unified` and gives every slot only its share of the context, so its compute buffers
are too small; the planner takes those of one slot. It plans the model with one slot first,
then with `agentSlots` down to 2, and takes the most slots that keep the context of the plan
with one slot and are at most `slotSpeedTolerance` slower. Other roles (the completion model)
keep one slot.

Measured with `local-coder` on RTX 5070 Ti + RTX 3060 (2026-12-01, MTP, 128k shared):

| Slots | Memory after loading | One request alone | Requests at once: writing together |
|---|---|---|---|
| 1 | 14.9 + 10.2 GB | 67 to 71 tok/s | 1: 61 to 73 tok/s |
| 2 | 15.5 + 10.6 GB | 70 to 73 tok/s | 2: 99 to 107 tok/s |
| 3 | 15.9 + 10.9 GB | 67 tok/s | |
| 4 | | | 4: 138 to 151 tok/s, llama.cpp gave up pipeline parallelism |

An author of 63,000 tokens came back after three helpers of 21,000 tokens each in 2.9 s with 26
tokens read anew. Two requests that together needed more than the context both finished: the
server cleared the slot that was done.

**Result.** In `config\machine.json` under `models.<profile>.args`: `ctx-size`,
`gpu-layers`, `device` (slowest card first, or fastest first when measured faster),
`tensor-split` (units per card; the output layer counts as one unit), `n-cpu-moe`,
`mmproj-device` or `mmproj-offload: false`, `cache-ram`, `ubatch-size` and `batch-size` (only
with weights in main memory), `moe-cache-mib` and `moe-cache-cpu-share` (only with the expert
cache), `spec-draft-device` and `spec-draft-ngl` (only with a draft model of its own),
`parallel` and `kv-unified` (only with more than one slot), and
`fit: off` so that llama.cpp moves nothing any more. Next to it
`plans.<profile>` (prediction, the variant taken with its measured speeds, measured speed of
the test) and `calibration.<profile>` (the measuring runs).

## Using it

```
powershell -ExecutionPolicy Bypass -File scripts\Plan-Models.ps1            # all downloaded agent models
powershell -ExecutionPolicy Bypass -File scripts\Plan-Models.ps1 -Verify    # then load and test
... -Model local-fast    only this profile
... -Recalibrate         measure again (otherwise only when the cards have changed)
... -Show                show the saved plans
```

The planner stops the server so the cards are empty. Plan again after changing the graphics
card or when other programs permanently take graphics memory. `-Verify` loads every model and
checks it with `Test-Model.ps1`; if it does not load or the model process crashes under a
request, it plans again with 1 GB more reserve per card (at most twice) and remembers the
reserve in `machine.json` (`planner.reserveMiB`).

### Choosing the cards

`/gpu` in `unzensiert` chooses which cards llama.cpp may use, one or several: `/gpu` alone
lists the cards with numbers and asks, `/gpu 2` takes the second, `/gpu 1 2` both, `/gpu
CUDA1` a card by its id, `/gpu all` every card again. How much of a model goes on which of
them stays the planner's decision. The choice is stored in `config\machine.json` (section
`server`, `devices`; "all" takes the key out, so a card added later is used as well). Then
`/gpu` runs `Plan-Models.ps1` once per agent model (the default model first, see "One context
per session"); the model of the session is loaded and tested as well (`-Verify`). A model
that cannot be planned loses its plan, so llama.cpp places it by itself. Esc stops; models
not planned yet are then placed by llama.cpp on the chosen cards.

- **The planner** only reads and plans the chosen cards and lists the others as "not used".
  A calibration of more cards serves a choice of fewer of them: the time per MiB is a
  property of the card. Going back to cards that were not calibrated measures again.
- **The server** starts every model with the chosen cards only (`--device`, generated in
  `<installRoot>\run\models.ini`). A model whose plan names another card (one of another
  role, or planning was stopped) loses the options of that plan there and llama.cpp fits it
  onto the chosen cards; a comment in `models.ini` says so. An id that no card has any more
  (another llama.cpp package) is ignored; if none of the chosen cards is there, every card is
  used.
- **A card that is gone** (taken out, another llama.cpp package): `llama-server` refuses a
  `--device` it does not know, and the model does not load (measured 2026-11-30, after the
  RTX 3060 was taken out). So the server asks llama.cpp for its cards at every start (about a
  second); a model whose plan names a card that is not listed loses the options of the plan
  and llama.cpp fits it onto the cards that are there, as with `/gpu`. For an agent model
  `unzensiert` and `claude-local` say so at the start; `Plan-Models.ps1` lists the models of
  other roles still planned for such a card. When llama.cpp lists no card at all (it could also
  be a failed listing), nothing is changed.
- **The installer** counts only the chosen cards when it suggests a model.

Measured on the development computer (2026-11-21), `/gpu 2` (only the RTX 3060): the three
agent models were planned in 317 s including the test of `local-fast`, without a new
calibration. `local-fast` 128k: every layer on the card, experts of 32 layers in main memory,
batch 2,048, **47.3 tok/s**; the RTX 5070 Ti stayed at 7 MiB during the test. `local-coder` and
`local-qwen38` keep 45 and 40 of their layers in main memory there (predicted 4.5 and 5.1
tok/s, not measured). `/gpu all` went back in 228 s to exactly the former plans (the options
in `machine.json` were the same as before), `local-coder` 68.9 tok/s.

## Measured

All runs on 2026-11-17 on the development computer, with `Test-Model.ps1` (speed with MTP
drafting; it varies by a few percent with the hit rate of the draft), plus reading 26,177
tokens. Tool calls and image input OK in all runs. Raw values: `logs\model-tests.log`.

| Cards | Model, context | `--fit` | By hand | Planner |
|---|---|---|---|---|
| RTX 5070 Ti + RTX 3060 | `local-coder`, 128k | 44 tok/s | 58.5 / 61.8 | **65.7 / 70.7** |
| RTX 5070 Ti alone | `local-coder`, 64k | 20.9 tok/s, prompt 572/s | | **21.8**, prompt 591/s |
| RTX 5070 Ti alone | `local-fast`, 64k | 97.1 tok/s, prompt 775/s | | **105.7**, prompt 844/s |
| RTX 3060 alone | `local-fast`, 64k | 62.2 tok/s, prompt 244/s | | **65.0**, prompt 260/s |

On the development computer, both cards, free choice (current state in `machine.json`):
`local-coder` 128k at 66.9 tok/s, `local-qwen38` 128k at 70.5 tok/s (by hand before about 55
to 58), `local-fast` 128k at 171.2 tok/s (by hand before 83 to 140; with 64k it would be
200.8, see "One context per session"). The setting made by hand is kept in
`<installRoot>\run\machine.json.vor-planer`.

Without constraints the planner chose: on the RTX 5070 Ti alone 96k for `local-coder`
(18.7 tok/s), on the RTX 3060 alone 128k for `local-fast` (58.2 tok/s), on the RTX 3060 with
4 GB kept free (≈ an 8 GB card) 128k (53.6 tok/s).

The gain on two cards comes mostly from the order: output and MTP layer on the fast card. The
setting of 70/30 by hand with the reverse order did not load at all any more; only the
computation finds the fitting split (38 and 37 layers on the RTX 5070 Ti). On one card the
plan gains 4 to 9 %: image encoder on the processor, exactly as many experts moved out as
needed.

The values the planner predicts (without MTP, about 28 tok/s for the plan on two cards) are
lower than the ones measured with MTP; only the ratios between the variants matter for the
choice.

## Limits

- **Windows moves memory out silently.** When a card is full, the NVIDIA driver moves memory
  into main memory (sysmem fallback), without an error, only slower. The amount in use then
  sits at a fixed limit (RTX 5070 Ti: 15.58 GB). The reserve is meant to prevent that;
  `Plan-Models.ps1 -Verify` only checks that the model runs, not whether it is moved out.
- **Mixture of experts calibrates badly.** On the processor such a model is limited by
  computing rather than reading; the card values from its runs are unreliable (measured:
  0.55 µs/MiB for the RTX 3060, impossible). That does not matter for the choice on one card;
  with several cards the planner takes the card values from the calibration of a dense model
  on the same cards, if there is one. It replaces implausible values (≤ 0 or slower than main
  memory) by a twelfth of the main memory value and reports that.
- **Prediction wrong with experts moved out.** For `local-fast` the planner predicted 32 %
  less speed with the experts of one layer in main memory than without; about 15 % was
  measured. For Qwen 3.8 Flash-Next with the experts of 36 layers there it predicted 67.9
  tok/s and 22.5 were measured: the processor computes those experts, and every token crosses
  to it and back at each of these layers. The main memory value of a MoE model comes from a
  run on the processor only, where it is limited by computing. The choice of the context can
  therefore be off; the variants above are measured, not predicted.
- **`-Verify` measures the first answer.** `Test-Model.ps1` writes one answer right after the
  model was loaded; with the expert cache that is the answer in which the cache fills (74
  tok/s for `local-fast` on 2026-11-30, the planner measured 113 after it). The planner's
  own figures (`servedWriting` in `plans`) are the ones to compare.
- **The expert cache uses only the cards that hold layers.** With every expert in main memory
  the layers may fit on the fastest card alone; a second card then gets neither layers nor
  cache. Not measured on two cards.
- **The formula knows no context depth.** In a long conversation every token also reads the
  context cache; the prediction applies to a short conversation.
- **Untested:** real computers with other cards, AMD and Intel through Vulkan (the
  computation is the same, but `Get-GpuMemory` shows nothing there), more than two cards.

## Settings (`config\planner.json`)

| Key | Value | Purpose |
|---|---|---|
| `reserveMiB` | `1024` | kept free per card, see above |
| `mtpReserveMiB` | `1408` | addition for MTP drafting on the card with the last layers |
| `mtpSlotMiBPerKEmbd` | `88` | addition for MTP drafting per further slot and card with layers, per 1,024 of the model width, see "Slots" |
| `agentSlots` | `3` | requests an agent model serves at the same time at most, see "Slots"; `1` = one at a time |
| `slotSpeedTolerance` | `0.05` | this much slower (predicted) a plan with more slots may be than one with one slot |
| `ramReserveGiB` | `6` | main memory for Windows and other programs |
| `cacheRamMaxGiB` | `32` | upper limit of the cache of earlier conversations per model, see "Cache of earlier conversations" |
| `mmprojExtraMiB` | `256` | compute buffer of the image encoder |
| `ctxCandidates` | `131072, 98304, 65536, 32768` | context sizes tried |
| `minCtx` | `65536` | smaller only when nothing else fits |
| `speedTolerance` | `0.15` | this much slower a larger context may be |
| `hostUbatch` | `2048` | batch size tried for reading when weights are in main memory, see "Weights in main memory"; `0` = never |
| `moeCache` | `cpuShare 0.9, minMiB 2048, measureRuns 4` | the expert cache variant, see "Experts in main memory: the expert cache" |
| `readPerWrittenToken` | `2.2` | tokens read per token written when the measured variants are compared |
| `bench` | `tokens 32, repetitions 2, cpuTokens 12, promptTokens 2048` | measuring runs of the calibration and of the variants |

A computer can override single values in `config\machine.json` under `planner`. After a
change: `scripts\Plan-Models.ps1 -Verify`.
