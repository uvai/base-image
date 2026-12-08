#!/usr/bin/env bash
# additional_params.sh — hooks run by the image's /start.sh before Jupyter/ComfyUI.
# Baseline posture: MiniMax-only (JupyterLab disabled) + ComfyUI Manager and
# the MiniMaxRefPack custom node (needed by the v4 H3 reference workflow).
#
# Hybrid H3 model (smhfacct fl2va+ref2va int8) downloads by default; set
# DOWNLOAD_HYBRID=false in the template env to skip it (~21GB).
#
# Klein sessions: set DOWNLOAD_KLEIN=true in the Vast template env to pull the
# FLUX.2 Klein 9B stack (bf16) in a detached worker via `hf download`.
# Global sage stays ON — verified clean with Klein 9B bf16 on this image
# 2026-08-10; the 2026-08-07 black-frame result traced to the old stack's
# sage build, not sage-vs-Klein (this image kernel-probes the wheel on the
# actual GPU before enabling --use-sage-attention).
#
# Downloader notes: hf/xet parallelises correctly where aria2 could not
# (single-stream ~5MB/s vs ~350MB/s observed 2026-08-10) and handles resume +
# integrity natively — no size heuristics or .aria2 checks needed. Keep aria2
# for non-hf.co hosts only.

# ── 0. pip guard: keep huggingface-hub below 2.0 ─────────────────────────────
# huggingface-hub 2.0.0 (Sep 2026) breaks this image's transformers, which
# hard-requires >=1.5,<2.0 — ComfyUI then dies at import. Any pack
# requirements.txt or a bare `pip install -U huggingface_hub` would pull it in.
# PIP_CONSTRAINT is read by every pip call (including the detached workers
# below, which inherit the env), so nothing in this script can upgrade past it.
export PIP_CONSTRAINT=/workspace/uvai-pip-constraints.txt
cat > "$PIP_CONSTRAINT" <<'EOF'
huggingface-hub>=1.5,<2.0
EOF
echo "[additional_params] pip constraints -> $PIP_CONSTRAINT (huggingface-hub<2.0)"

# ── 0b. git: HTTP/1.1 + stall timeout ───────────────────────────────────────────
# 2026-11-17: git over HTTP/2 to github.com kept stalling/dropping mid-transfer from Vast hosts
# ("HTTP/2 stream ... CANCEL", TLS resets), and every pack clone here and in the image's own boot
# runs sequentially with no timeout, so one stalled clone froze the whole boot. HTTP/1.1 avoids the
# drops; lowSpeed makes a clone stuck below 1 KB/s for 60s abort instead of hanging. Global, so the
# image's clones that run after this script get it too.
git config --global http.version HTTP/1.1
git config --global http.lowSpeedLimit 1000
git config --global http.lowSpeedTime 60
echo "[additional_params] git: HTTP/1.1, abort clones stalled >60s"

# ── 1. neuter jupyter-lab ────────────────────────────────────────────────────
mkdir -p /usr/local/sbin
cat > /usr/local/sbin/jupyter-lab <<'EOF'
#!/usr/bin/env bash
echo "[additional_params] jupyter-lab disabled by /workspace/additional_params.sh"
exit 0
EOF
chmod +x /usr/local/sbin/jupyter-lab
echo "[additional_params] JupyterLab disabled (shadowed in /usr/local/sbin)"

# ── 2. Klein 9B model stack (opt-in: DOWNLOAD_KLEIN=true) ────────────────────
if [ "${DOWNLOAD_KLEIN:-false}" = "true" ]; then
    cat > /root/klein_fetch.sh <<'WEOF'
#!/usr/bin/env bash
# klein_fetch.sh — detached (setsid) so it survives Vast reaping the on-start
# process group (the 2026-08-06 failure mode). Written by additional_params.sh.
set -u
LOG=/workspace/extra_models.log
M=/workspace/ComfyUI/models
echo "=== klein fetch $(date -u +%FT%TZ) (worker pid $$) ===" >> "$LOG"
# Wait for the image's own model downloads first: competing streams collapsed
# the H3 pulls from ~290MB/s to single digits (2026-08-23), and on 2026-09-01
# the H3 text encoder never arrived at all. Process-name watching was fragile
# (v4 renamed things and dropped /start.sh), so watch the models dir instead:
# proceed only once its total size has stopped growing for two checks. Cap 45 min.
PREV=-1; STILL=0
for _i in $(seq 1 135); do
    CUR=$(du -sb /workspace/ComfyUI/models 2>/dev/null | cut -f1)
    CUR=${CUR:-0}
    if [ "$CUR" = "$PREV" ]; then STILL=$((STILL+1)); else STILL=0; fi
    [ "$STILL" -ge 2 ] && break
    PREV=$CUR
    sleep 20
done
echo "=== klein fetch proceeding $(date -u +%FT%TZ) ===" >> "$LOG"
pip install -q -U "huggingface_hub>=1.5,<2.0" >> "$LOG" 2>&1
mkdir -p "$M/diffusion_models" "$M/text_encoders" "$M/vae"
ok=1

# hf download into --local-dir is idempotent for the first file; the two
# moved files get explicit exists-guards since mv empties the local-dir.
hf download black-forest-labs/FLUX.2-klein-9B flux-2-klein-9b.safetensors \
    --local-dir "$M/diffusion_models" >> "$LOG" 2>&1 || ok=0

if [ ! -f "$M/text_encoders/qwen_3_8b.safetensors" ]; then
    hf download Comfy-Org/vae-text-encorder-for-flux-klein-9b \
        split_files/text_encoders/qwen_3_8b.safetensors \
        --local-dir /tmp/hf_te >> "$LOG" 2>&1 \
        && mv -f /tmp/hf_te/split_files/text_encoders/qwen_3_8b.safetensors \
                 "$M/text_encoders/" || ok=0
fi
if [ ! -f "$M/vae/flux2-vae.safetensors" ]; then
    hf download Comfy-Org/flux2-dev split_files/vae/flux2-vae.safetensors \
        --local-dir /tmp/hf_vae >> "$LOG" 2>&1 \
        && mv -f /tmp/hf_vae/split_files/vae/flux2-vae.safetensors \
                 "$M/vae/" || ok=0
fi

if [ "${DOWNLOAD_HYBRID:-true}" = "true" ] \
   && [ ! -f "$M/diffusion_models/minimax_h3_hybrid_fl2va_ref2va_b15-49-int8.safetensors" ]; then
    echo "--- hybrid H3 fl2va+ref2va (int8) ---" >> "$LOG"
    hf download smhfacct/Minimax-H3-fl2va-ref2va-hybrid-models \
        minimax_h3_hybrid_fl2va_ref2va_b15-49-int8.safetensors \
        --local-dir "$M/diffusion_models" >> "$LOG" 2>&1 || ok=0
fi

if [ "$ok" = 1 ]; then
    echo "=== extra model fetch complete ===" >> "$LOG"
else
    echo "=== klein fetch FINISHED WITH FAILURES (gated BFL repo needs HF_TOKEN with licence accepted) ===" >> "$LOG"
fi
WEOF
    chmod +x /root/klein_fetch.sh
    [ -n "${HF_TOKEN:-}" ] && export HF_TOKEN
    setsid nohup /root/klein_fetch.sh >/dev/null 2>&1 < /dev/null &
    echo "[additional_params] klein fetch detached (pid $!; log: /workspace/extra_models.log)"
else
    echo "[additional_params] DOWNLOAD_KLEIN not set — MiniMax-only session"
fi

# ── 2b. OpenRouter key for ComfyUI itself ────────────────────────────────────
# The Vast template carries the key as OPENROUTER_KEY; the RefPack's References Manager reads
# OPENROUTER_API_KEY / LLM_KEY. Export it under the stock name here (covers a sourced hook) AND
# patch the export into /start.sh right before the ComfyUI launch line (covers a hook run as a
# child process, where our exports would not reach ComfyUI). mmx-comfy-nodes bridges it from
# PID 1's env inside the process as a third fallback, and MMX References Manager reads
# OPENROUTER_KEY itself. Idempotent: the marker line is added once.
export OPENROUTER_API_KEY="${OPENROUTER_API_KEY:-${OPENROUTER_KEY:-${LLM_KEY:-}}}"
if [ -f /start.sh ] && ! grep -q "mmx: OPENROUTER_API_KEY" /start.sh; then
    LN=$(grep -n 'main\.py" --listen\|main\.py --listen\|python.*main\.py' /start.sh | head -1 | cut -d: -f1)
    if [ -n "$LN" ]; then
        sed -i "${LN}i export OPENROUTER_API_KEY=\"\${OPENROUTER_API_KEY:-\${OPENROUTER_KEY:-\${LLM_KEY:-}}}\"  # mmx: OPENROUTER_API_KEY for the References Manager" /start.sh \
            && echo "[additional_params] OPENROUTER_API_KEY export patched into /start.sh before line $LN"
    else
        echo "[additional_params] WARN: no ComfyUI launch line found in /start.sh — key export not patched (the pack's PID-1 bridge still applies)"
    fi
fi

# ── 3. ComfyUI Manager + MiniMax RefPack ─────────────────────────────────────
# v4 image: the app lives at /ComfyUI (not /workspace/ComfyUI) and the H3
# reference workflow needs Hearmeman24/ComfyUI-MiniMaxRefPack, whose registry
# install fails silently (2026-08-23). Clone it directly, install Manager,
# and patch --enable-manager into start.sh's launch line before it runs.
CUI=""
for d in /ComfyUI /workspace/ComfyUI; do
    [ -f "$d/main.py" ] && CUI="$d" && break
done
if [ -n "$CUI" ]; then
    python3 -m pip install -q -U --pre comfyui-manager \
        && echo "[additional_params] comfyui-manager installed"
    if [ -f /start.sh ] && ! grep -q "enable-manager" /start.sh; then
        sed -i 's|/main\.py" --listen|/main.py" --enable-manager --listen|' /start.sh \
            && echo "[additional_params] --enable-manager patched into /start.sh"
    fi
    CN="$CUI/custom_nodes"
    mkdir -p "$CN"
    if [ ! -d "$CN/ComfyUI-MiniMaxRefPack" ]; then
        git clone --depth 1 https://github.com/Hearmeman24/ComfyUI-MiniMaxRefPack \
            "$CN/ComfyUI-MiniMaxRefPack" >/dev/null 2>&1 \
            && { [ -f "$CN/ComfyUI-MiniMaxRefPack/requirements.txt" ] \
                 && python3 -m pip install -q -r "$CN/ComfyUI-MiniMaxRefPack/requirements.txt"; \
                 echo "[additional_params] MiniMaxRefPack installed -> $CN"; } \
            || echo "[additional_params] WARN: MiniMaxRefPack clone failed"
    else
        echo "[additional_params] MiniMaxRefPack already present"
    fi
else
    echo "[additional_params] WARN: no ComfyUI main.py found — manager/refpack skipped"
fi

# ── 3b. mmx-comfy-nodes (MMX preset / sequence / chain / library / deck nodes) ──
# Clone into custom_nodes before ComfyUI starts and reset to origin/main on EVERY boot (a
# fresh instance never runs behind the workflow files); the commit is logged. The preset store (/workspace/mmx/presets.json) and the Deck's
# phrase chips (/workspace/mmx/phrases.json) are both mirrored from/to the NAS share
# (/volume1/subgenula/mmx/) by the pack itself on load and after every save — the same
# transport, so a re-rent restores presets and phrases together (deletions carry tombstones).
if [ -n "$CUI" ]; then
    mkdir -p /workspace/mmx
    MMXN="$CUI/custom_nodes/mmx-comfy-nodes"
    if [ ! -d "$MMXN/.git" ]; then
        git clone --depth 1 https://github.com/uvai/mmx-comfy-nodes "$MMXN" >/dev/null 2>&1 \
            && echo "[additional_params] mmx-comfy-nodes installed -> $MMXN" \
            || echo "[additional_params] WARN: mmx-comfy-nodes clone failed"
    fi
    # EVERY boot: bring the pack to origin/main. A plain `pull --ff-only` on a shallow / detached
    # / locally-edited clone silently stays behind, so fetch the tip and reset to it, then log the
    # commit so the boot log says exactly which pack the workflow files are running against.
    if [ -d "$MMXN/.git" ]; then
        if git -C "$MMXN" fetch -q --depth 1 origin main 2>/dev/null \
           && git -C "$MMXN" reset -q --hard origin/main 2>/dev/null; then
            echo "[additional_params] mmx-comfy-nodes at $(TZ=UTC git -C "$MMXN" log -1 --format='%h %cd %s' --date=format-local:%Y-%m-%dT%H:%MZ 2>/dev/null) (origin/main)"
        else
            echo "[additional_params] WARN: mmx-comfy-nodes update failed — running $(git -C "$MMXN" log -1 --format='%h %s' 2>/dev/null || echo 'unknown commit')"
        fi
    fi
    [ -f "$MMXN/requirements.txt" ] && python3 -m pip install -q -r "$MMXN/requirements.txt" >/dev/null 2>&1

    # ── 3c. library mirror for MMX Library Image ─────────────────────────────
    # /volume1/subgenula/{Subjects,VideoRef,Sets} (recursive) -> /workspace/mmx/library, over
    # the nas_worker's ssh path. With --wait the script polls every 60 s for up to 2 h until the
    # NAS is reachable AND the share is unlocked (the share is usually still locked at boot),
    # then mirrors; the node's "Mirror from NAS" button re-runs it as a single attempt. The
    # Library Image node shows the last mirror log line while the library is empty.
    if [ -f "$MMXN/tools/mmx_library_sync.sh" ]; then
        cp -f "$MMXN/tools/mmx_library_sync.sh" /root/mmx_library_sync.sh && chmod +x /root/mmx_library_sync.sh
        mkdir -p /workspace/mmx/library
        export NAS_DEST="${NAS_DEST:-}"
        setsid nohup /root/mmx_library_sync.sh --wait >/dev/null 2>&1 < /dev/null &
        echo "[additional_params] mmx library mirror detached (pid $!; log: /workspace/mmx_library_sync.log)"
    else
        echo "[additional_params] WARN: mmx_library_sync.sh not in the pack — library mirror skipped"
    fi
fi

# ── 3d. REQUIRED_PACKS: custom-node packs the daily workflows depend on ──────
# One line per pack: "<git url>[|<pip deps>]". Clone if missing, otherwise fetch + reset to the
# remote default branch on EVERY boot (same reasoning as 3b), install requirements.txt and any
# listed pip deps, and log one line per pack. A present/missing summary closes the section, so
# the boot log states plainly whether a fresh rent can load the workflows.
if [ -n "$CUI" ]; then
    CN="$CUI/custom_nodes"; mkdir -p "$CN"
    REQUIRED_PACKS=(
        "https://github.com/Adudeguyman/ComfyUI-H3-Project-Suite|av numpy"   # latent-space chaining (H3 Context / Project Hub)
        "https://github.com/Luisacaotica/ComfyUI-MiniMaxH3Mod"               # RefMods (character adapters through conditioning)
        "https://github.com/Fannovel16/ComfyUI-Frame-Interpolation|einops kornia scipy"   # RIFE → vgo-swap's 48 fps post step (no requirements.txt: skips its opencv-contrib, which would fight the image's opencv)
    )
    # the Project Suite refuses to load next to its ancestor pack
    if [ -d "$CN/ComfyUI-H3-Motion-Context" ]; then
        rm -rf "$CN/ComfyUI-H3-Motion-Context" && echo "[additional_params] removed ComfyUI-H3-Motion-Context (conflicts with H3-Project-Suite)"
    fi
    PACKS_OK=(); PACKS_MISSING=()
    for spec in "${REQUIRED_PACKS[@]}"; do
        url="${spec%%|*}"; deps=""; [ "$spec" != "$url" ] && deps="${spec#*|}"
        name="$(basename "$url" .git)"; dir="$CN/$name"
        if [ ! -d "$dir/.git" ]; then
            git clone --depth 1 "$url" "$dir" >/dev/null 2>&1 \
                && echo "[additional_params] $name installed -> $dir" \
                || echo "[additional_params] WARN: $name clone failed"
        elif git -C "$dir" fetch -q --depth 1 origin 2>/dev/null; then
            def="$(git -C "$dir" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')"
            [ -z "$def" ] && def="$(git -C "$dir" rev-parse --abbrev-ref HEAD 2>/dev/null)"
            git -C "$dir" reset -q --hard "origin/${def:-main}" 2>/dev/null || true
        fi
        if [ -d "$dir/.git" ]; then
            [ -f "$dir/requirements.txt" ] && python3 -m pip install -q -r "$dir/requirements.txt" >/dev/null 2>&1
            [ -n "$deps" ] && python3 -m pip install -q $deps >/dev/null 2>&1
            echo "[additional_params] $name at $(git -C "$dir" log -1 --format='%h %s' 2>/dev/null | cut -c1-70)"
            PACKS_OK+=("$name")
        else
            PACKS_MISSING+=("$name")
        fi
    done
    echo "[additional_params] packs present: ${PACKS_OK[*]:-none}"
    [ ${#PACKS_MISSING[@]} -gt 0 ] && echo "[additional_params] WARN: packs MISSING: ${PACKS_MISSING[*]} — workflows using them will show missing node types"
fi

# ── 3e. Kandinsky 6 Video SR nodes (vgo-swap's ×2 upscale post step) ─────────
# The pack's ComfyUI nodes live in the comfyui/ folder of kandinskylab/kandinsky-video-sr, so it
# can't go through REQUIRED_PACKS: clone (or update) the repo to /workspace/uvai/ext and copy that
# folder in as custom_nodes/kandinsky6-sr — the name vgo-swap checks for. Models: the @upscale group
# in models.manifest (fetched detached in §6). vgo-swap still installs both itself if either is missing.
if [ -n "$CUI" ]; then
    K6SRC=/workspace/uvai/ext/kandinsky-video-sr; K6DST="$CUI/custom_nodes/kandinsky6-sr"
    mkdir -p /workspace/uvai/ext
    if [ -d "$K6SRC/.git" ]; then
        timeout 60 git -C "$K6SRC" fetch -q --depth 1 origin 2>/dev/null \
            && git -C "$K6SRC" reset -q --hard FETCH_HEAD 2>/dev/null
    else
        timeout 120 git clone -q --depth 1 https://github.com/kandinskylab/kandinsky-video-sr "$K6SRC" 2>/dev/null \
            || echo "[additional_params] WARN: kandinsky-video-sr clone failed"
    fi
    if [ -f "$K6SRC/comfyui/__init__.py" ]; then
        rm -rf "$K6DST" && cp -r "$K6SRC/comfyui" "$K6DST"
        python3 -m pip install -q -r "$K6DST/requirements.txt" >/dev/null 2>&1
        echo "[additional_params] kandinsky6-sr at $(git -C "$K6SRC" log -1 --format='%h %s' 2>/dev/null | cut -c1-60)"
    else
        echo "[additional_params] WARN: kandinsky6-sr nodes missing — vgo-swap will install them on first upscale"
    fi
fi

# ── 4. mmx runner (headless MiniMax studio backend, port 8190) ───────────────
# Fetched from this repo's main so the studio's canonical backend rides with
# the provisioning script; the runner inherits the Vast template env here
# (OPENROUTER_KEY lives there) and replaces any predecessor itself (pidfile +
# /proc scan — no fuser/lsof on this image). The supervisor loop restarts it
# after a crash; a re-run of this script just starts a second loop whose
# runner evicts the first, and the orphaned loop dies on its next iteration
# because a healthy runner refuses to be replaced by an identical version.
MMX_RAW="https://raw.githubusercontent.com/uvai/base-image/main/derivatives/pytorch/derivatives/comfyui/provisioning_scripts/mmx/mmx_runner.py"
if curl -fsSL "$MMX_RAW" -o /workspace/mmx_runner.py.new \
   && python3 -c "import ast,sys; ast.parse(open('/workspace/mmx_runner.py.new').read())" 2>/dev/null; then
    mv -f /workspace/mmx_runner.py.new /workspace/mmx_runner.py
    echo "[additional_params] mmx_runner.py fetched"
else
    rm -f /workspace/mmx_runner.py.new
    echo "[additional_params] WARN: mmx_runner.py fetch failed$( [ -f /workspace/mmx_runner.py ] && echo ' — keeping existing copy')"
fi
if [ -f /workspace/mmx_runner.py ]; then
    cat > /root/mmx_supervise.sh <<'MEOF'
#!/usr/bin/env bash
# mmx_supervise.sh — keep mmx_runner.py alive. Written by additional_params.sh.
# One loop per boot: a second copy exits as soon as it sees another loop alive.
LOCK=/workspace/mmx_supervise.pid
if [ -f "$LOCK" ] && kill -0 "$(cat "$LOCK")" 2>/dev/null && [ "$(cat "$LOCK")" != "$$" ]; then
    exit 0
fi
echo $$ > "$LOCK"
cd /workspace
while true; do
    echo "=== mmx_runner start $(date -u +%FT%TZ) ===" >> /workspace/mmx_runner.log
    python3 /workspace/mmx_runner.py >> /workspace/mmx_runner.log 2>&1
    echo "=== mmx_runner exited rc=$? $(date -u +%FT%TZ) ===" >> /workspace/mmx_runner.log
    sleep 3
done
MEOF
    chmod +x /root/mmx_supervise.sh
    # export the key under the name the runner reads first, whichever the
    # template used; the runner itself also falls back through all three
    export OPENROUTER_API_KEY="${OPENROUTER_API_KEY:-${OPENROUTER_KEY:-${LLM_KEY:-}}}"
    setsid nohup /root/mmx_supervise.sh >/dev/null 2>&1 < /dev/null &
    echo "[additional_params] mmx runner supervisor detached (pid $!; log: /workspace/mmx_runner.log)"
fi

# ── 5. final hf-hub re-pin + import check ────────────────────────────────────
# Belt-and-braces for anything that bypassed the constraint (e.g. a pack's own
# install.py). Prints the result so a bad state is visible in the boot log.
python3 -m pip install -q "huggingface-hub>=1.5,<2.0" >/dev/null 2>&1
if python3 -c "import transformers" 2>/dev/null; then
    echo "[additional_params] huggingface-hub $(python3 -c 'import huggingface_hub as h; print(h.__version__)' 2>/dev/null) — transformers imports OK"
else
    echo "[additional_params] WARN: transformers import still failing — check: python3 -c 'import transformers'"
fi

# ── 6. uvai (minimal): ComfyUI pin + Qwen models + loras_essential ───────────
# Nothing here can hold up the boot: one quick tag fetch (max 60s); the downloads run detached.
#
# ComfyUI version: the image's runtime resets ComfyUI at launch to the SHA in /comfyui-approved-ref
# (its default COMFYUI_VERSION=approved) and reinstalls requirements itself, torch-constrained.
# We only point that ref at our tested release. To move versions, test on a running box first
# (bash /workspace/uvai/comfy_update.sh --test vX.Y.Z), then change UVAI_COMFY_PIN here.
UVAI_COMFY_PIN=v0.45.5   # tested 2026-11-17: all packs import, Qwen-Image 2.1 nodes present
# Model groups from models.manifest (h3, swap, hybrid, krea also available). Add groups here.
# A MODEL_GROUPS in the template env replaces this list entirely — include upscale there too if you set it.
UVAI_MODEL_GROUPS="${MODEL_GROUPS:-upscale,qwen,essential}"   # upscale = Kandinsky SR ×2 models for vgo-swap

UVAI_RAW="https://raw.githubusercontent.com/uvai/base-image/main/derivatives/pytorch/derivatives/comfyui/provisioning_scripts"
mkdir -p /workspace/uvai
for f in fetch_models.py models.manifest comfy_update.sh; do
  curl -fsSL --max-time 30 "$UVAI_RAW/$f" -o "/workspace/uvai/$f.new" \
    && mv -f "/workspace/uvai/$f.new" "/workspace/uvai/$f" \
    || { rm -f "/workspace/uvai/$f.new"; echo "[additional_params] WARN: uvai/$f fetch failed"; }
done

# 6a. ComfyUI pin via the runtime's approved ref
if [ -f /ComfyUI/main.py ] && { [ -d /comfyui-runtime ] || [ -e /comfyui-approved-ref ]; }; then
  git config --global --add safe.directory /ComfyUI 2>/dev/null
  UVAI_SHA=$(git -C /ComfyUI rev-parse --verify -q "$UVAI_COMFY_PIN^{commit}" 2>/dev/null)
  if [ -z "$UVAI_SHA" ]; then
    timeout 60 git -C /ComfyUI fetch -q origin "refs/tags/$UVAI_COMFY_PIN:refs/tags/$UVAI_COMFY_PIN" 2>/dev/null
    UVAI_SHA=$(git -C /ComfyUI rev-parse --verify -q "$UVAI_COMFY_PIN^{commit}" 2>/dev/null)
  fi
  if [ -n "$UVAI_SHA" ] && echo "$UVAI_SHA" > /comfyui-approved-ref 2>/dev/null; then
    echo "[additional_params] ComfyUI pinned to $UVAI_COMFY_PIN (runtime moves to it at launch)"
  else
    echo "[additional_params] WARN: could not pin ComfyUI $UVAI_COMFY_PIN — staying on the image's version"
  fi
fi

# 6b. models + loras_essential (Drive, via the GDRIVE_CREDENTIALS_B64 service account), detached
if [ -f /workspace/uvai/fetch_models.py ]; then
  cat > /root/uvai_fetch.sh <<'WEOF'
#!/usr/bin/env bash
# uvai_fetch.sh — detached model fetch. Written by additional_params.sh §6.
set -u
LOG=/workspace/fetch_models.log
echo "=== uvai fetch $(date -u +%FT%TZ) groups=$UVAI_MODEL_GROUPS (pid $$) ===" >> "$LOG"
# let the image's own MiniMax downloads/volume-sync finish first: proceed once the models trees
# have stopped growing for two checks (cap 45 min)
PREV=-1; STILL=0
for _i in $(seq 1 135); do
  CUR=$(du -sbL /workspace/ComfyUI/models /ComfyUI/models 2>/dev/null | awk '{s+=$1} END {print s+0}')
  if [ "$CUR" = "$PREV" ]; then STILL=$((STILL+1)); else STILL=0; fi
  [ "$STILL" -ge 2 ] && break
  PREV=$CUR
  sleep 20
done
python3 -c "import googleapiclient, google.oauth2" 2>/dev/null \
  || timeout 600 python3 -m pip install -q google-api-python-client google-auth >> "$LOG" 2>&1
python3 /workspace/uvai/fetch_models.py /workspace/uvai/models.manifest --group "$UVAI_MODEL_GROUPS" >> "$LOG" 2>&1
echo "=== uvai fetch finished rc=$? $(date -u +%FT%TZ) ===" >> "$LOG"
WEOF
  chmod +x /root/uvai_fetch.sh
  export UVAI_MODEL_GROUPS
  setsid nohup /root/uvai_fetch.sh >/dev/null 2>&1 < /dev/null &
  echo "[additional_params] model fetch detached: $UVAI_MODEL_GROUPS (log: /workspace/fetch_models.log)"
fi
