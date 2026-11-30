#!/bin/bash
# Cold boot for an uncensored-LLM pod with NO network volume: download the model + build llama.cpp
# onto the container disk, serve on 127.0.0.1:8080, announce on ntfy, self-delete when idle. Baked
# into the pod env (base64) so a queued pod runs it wherever it lands. Builds a fat CUDA binary
# (arch 80;90;100;120) so it runs on any card.
# Model: KIMI_MODEL=glm (default — abliterated GLM-5.3, ~217 GB, mainline llama.cpp) or kimi
#        (Kimi-K3 IQ1_S, ~540 GB, unsloth k3 fork).
# Env from create-pod: LLAMA_API_KEY NTFY_TOPIC NTFY_TOKEN [KIMI_MODEL=glm] [KIMI_IDLE_MIN=30]
#   [KIMI_MAX_MIN=180] [KIMI_ARCH] [KIMI_CTX] [KIMI_NP]
set -u
N=https://${NTFY_HOST:-ntfy.sh}/$NTFY_TOPIC
IDLE=${KIMI_IDLE_MIN:-30}; MAX=${KIMI_MAX_MIN:-180}
CTX=${KIMI_CTX:-131072}; NP=${KIMI_NP:-2}
ARCHS="${KIMI_ARCH:-80;90;100;120}"
M=/models/llm; SRC=/opt/llama.cpp; LOG=/tmp/server.log

# Model selection. First choice: abliterated GLM-5.3 (smaller → fewer/cheaper cards). KIMI_MODEL=kimi
# falls back to Kimi-K3. Each model pins its own llama.cpp: GLM needs mainline, Kimi needs the k3 PR.
MODEL="${KIMI_MODEL:-glm}"
case "$MODEL" in
  glm)
    HF_REPO="huihui-ai/Huihui-GLM-5.3-abliterated-GGUF"; HF_INCLUDE="UD-IQ1_S/*"
    GGUF="$M/UD-IQ1_S/GLM-5.3-UD-IQ1_S-00001-of-00006.gguf"
    LCPP_GIT="https://github.com/ggml-org/llama.cpp"; LCPP_REF="" ;;
  kimi)
    HF_REPO="Ryanchen911/Kimi-K3-Uncensored-GGUF"; HF_INCLUDE="*IQ1_S-XS-*"
    GGUF="$M/Kimi-K3-abliterated-IQ1_S-XS-00001-of-00034.gguf"
    LCPP_GIT="https://github.com/unslothai/llama.cpp"; LCPP_REF="pull/48/head:k3" ;;
  *) GGUF="" ;;
esac

NTFY_TOKEN=${NTFY_TOKEN:-}; NAUTH=(); [ -n "$NTFY_TOKEN" ] && NAUTH=(-H "Authorization: Bearer $NTFY_TOKEN")
say() { curl -s -m 10 "${NAUTH[@]}" -d "$*" "$N" > /dev/null; }
bye() { say "down $RUNPOD_POD_ID $1"; curl -s -m 15 -X DELETE -H "Authorization: Bearer $RUNPOD_API_KEY" "https://api.runpod.io/v2/pods/$RUNPOD_POD_ID"; exit 0; }
t0=$(date +%s); mins() { echo $(( ($(date +%s) - $1) / 60 )); }
[ -n "$GGUF" ] || bye "unknown KIMI_MODEL=$MODEL"

say "boot $RUNPOD_POD_ID $RUNPOD_PUBLIC_IP $RUNPOD_TCP_PORT_22 downloading+building ($MODEL)"
mkdir -p "$M"
# timeout 2400: a stalled HF download can't run the pod forever (it exits without DL_DONE -> bye)
( pip install -q -U "huggingface_hub[hf_xet]" &&
  HF_XET_HIGH_PERFORMANCE=1 timeout 2400 hf download "$HF_REPO" \
    --local-dir "$M" --include "$HF_INCLUDE" && echo DL_DONE ) > /tmp/dl.log 2>&1 &
dl=$!
( git clone -q "$LCPP_GIT" "$SRC" && cd "$SRC" &&
  { [ -z "$LCPP_REF" ] || { git fetch -q origin "$LCPP_REF" && git checkout -q "${LCPP_REF##*:}"; }; } &&
  export CUDACXX=/usr/local/cuda/bin/nvcc PATH=/usr/local/cuda/bin:$PATH &&
  cmake -B build -DBUILD_SHARED_LIBS=OFF -DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES="$ARCHS" \
    -DCMAKE_BUILD_TYPE=Release -DLLAMA_CURL=OFF &&
  cmake --build build --config Release -j "$(nproc)" --target llama-server && echo BUILD_DONE ) > /tmp/build.log 2>&1 &
bd=$!
wait $dl $bd
grep -q DL_DONE /tmp/dl.log && grep -q BUILD_DONE /tmp/build.log || bye "setup failed (dl/build)"

"$SRC/build/bin/llama-server" \
  -m "$GGUF" \
  -ngl 99 -c "$CTX" -np "$NP" --no-warmup --jinja \
  --host 127.0.0.1 --port 8080 --api-key "$LLAMA_API_KEY" \
  --temp 1.0 --top-p 0.95 > "$LOG" 2>&1 &
# Measure the load timeout from SERVER LAUNCH, not boot start — a slow download must never
# self-delete a pod whose server is about to come up (the old t0-based check did exactly that).
ts=$(date +%s)
until grep -q "listening on" "$LOG" 2>/dev/null; do
  sleep 10
  pgrep -f llama-server > /dev/null || bye "server died on load: $(tail -1 "$LOG")"
  [ "$(mins $ts)" -ge 20 ] && bye "server not up 20 min after launch: $(tail -1 "$LOG")"
done
say "up $RUNPOD_POD_ID $RUNPOD_PUBLIC_IP $RUNPOD_TCP_PORT_22 $(( $(date +%s) - t0 ))s"

while sleep 60; do
  pgrep -f llama-server > /dev/null || bye "server died: $(tail -1 "$LOG")"
  [ "$(mins "$(stat -c %Y "$LOG")")" -ge "$IDLE" ] && bye "idle ${IDLE} min"
  [ "$(mins $t0)" -ge "$MAX" ] && bye "max ${MAX} min"
done
