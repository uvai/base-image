#!/usr/bin/env bash
# mmx_extras.sh — browser terminal + direct NAS output sync for the MiniMax instance.
# v3.2: an encrypted share (e.g. /volume1/subgenula) is only used while it is UNLOCKED. Locked, its path
#       is an empty plain folder that the share mounts over: the boot listed no neb* there and started
#       again at neb1, and the sync wrote renders unencrypted into it (2026-12-13). Now the boot waits
#       for the unlock before numbering the session, and every sync pass skips while it is locked.
# v3.1: ssh key keeper installs the Mac key itself (Vast is sometimes late with it).
# v3: the NAS setup runs as a fully detached worker (setsid+nohup) so it
# survives Vast reaping the on-start process group mid-boot — the failure mode
# observed 2026-08-06 where setup died silently between steps.
#
# Env (Vast template):
#   TS_AUTHKEY    Tailscale auth key (ephemeral, reusable, tag:vastbox)
#   NAS_KEY_B64   base64 (single line) of the private key authorized on the NAS
#   NAS_DEST      e.g. alchera@100.81.253.103:/volume1/homes/alchera/vast
#
# Logs: /workspace/extras_setup.log (setup), /workspace/nas_sync.log (per-pass).

set -u
LOG=/workspace/extras_setup.log
mkdir -p /workspace
echo "=== mmx_extras $(date -u +%FT%TZ) ===" >> "$LOG"

# ---------- ttyd (quick, do inline) ------------------------------------------
{
    if ! command -v ttyd >/dev/null 2>&1; then
        curl -fsSL -o /usr/local/bin/ttyd \
            https://github.com/tsl0922/ttyd/releases/latest/download/ttyd.x86_64 \
            && chmod +x /usr/local/bin/ttyd
    fi
    if command -v ttyd >/dev/null 2>&1 && ! pgrep -x ttyd >/dev/null; then
        nohup ttyd -p 7681 -i 127.0.0.1 -W tmux new -A -s vgo >/tmp/ttyd.log 2>&1 &
        echo "[extras] ttyd on 127.0.0.1:7681"
    fi
} >> "$LOG" 2>&1

# ---------- ssh key keeper (2026-11-22) ------------------------------------------
# Vast sometimes installs the account's ssh keys minutes late (or not at all), which
# locks vgo out ("Permission denied (publickey)"). Install the Mac's key ourselves and
# keep it (plus sshd-acceptable permissions) in place for the life of the instance.
# Override/extend with VGO_SSH_KEY in the template env (one or more public keys, ';'-separated).
VGO_KEYS="${VGO_SSH_KEY:-ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDw8kPMD8aqmI7VTJu8aUFvHDXG1GxC2q0kCn7qd5/YX shaveosphere-mac}"
cat > /root/vgo_keykeeper.sh <<'KEOF'
#!/usr/bin/env bash
# vgo_keykeeper.sh — keep the given public key(s) in root's authorized_keys
IFS=';' read -r -a KEYS <<< "$1"
while :; do
    mkdir -p /root/.ssh
    for K in "${KEYS[@]}"; do
        K="$(echo "$K" | sed 's/^ *//;s/ *$//')"; KB="$(echo "$K" | awk '{print $2}')"
        [ -n "$KB" ] || continue
        if ! grep -qF "$KB" /root/.ssh/authorized_keys 2>/dev/null; then
            echo "$K" >> /root/.ssh/authorized_keys
            echo "[keykeeper] $(date -u +%FT%TZ) installed key ${KB:0:16}…" >> /workspace/extras_setup.log
        fi
    done
    chown root:root /root /root/.ssh /root/.ssh/authorized_keys 2>/dev/null
    chmod go-w /root 2>/dev/null; chmod 700 /root/.ssh; chmod 600 /root/.ssh/authorized_keys 2>/dev/null
    sleep 30
done
KEOF
chmod +x /root/vgo_keykeeper.sh
pgrep -f vgo_keykeeper.sh >/dev/null || setsid nohup /root/vgo_keykeeper.sh "$VGO_KEYS" >/dev/null 2>&1 < /dev/null &
echo "[extras] ssh key keeper started" >> "$LOG"

# ---------- NAS sync: hand everything to a detached worker --------------------
if [ -z "${TS_AUTHKEY:-}" ] || [ -z "${NAS_KEY_B64:-}" ] || [ -z "${NAS_DEST:-}" ]; then
    echo "[extras] TS_AUTHKEY/NAS_KEY_B64/NAS_DEST not all set — skipping NAS sync" >> "$LOG"
    exit 0
fi

WORKER=/root/nas_worker.sh
cat > "$WORKER" <<'WEOF'
#!/usr/bin/env bash
# nas_worker.sh — detached: deps, tailscale, key, session folder, sync loop.
set -u
LOG=/workspace/extras_setup.log
log() { echo "[nas-worker] $*" >> "$LOG"; }

log "started (pid $$)"

# deps
command -v rsync >/dev/null 2>&1 || apt-get install -y -qq rsync >>"$LOG" 2>&1
command -v nc    >/dev/null 2>&1 || apt-get install -y -qq netcat-openbsd >>"$LOG" 2>&1

# tailscale
if ! command -v tailscale >/dev/null 2>&1; then
    log "installing tailscale"
    curl -fsSL https://tailscale.com/install.sh | sh >>"$LOG" 2>&1 \
        || { log "ERROR: tailscale install failed"; exit 1; }
fi
if ! pgrep -x tailscaled >/dev/null; then
    nohup tailscaled --state=/root/ts.state \
        --tun=userspace-networking \
        --socks5-server=127.0.0.1:1055 >/tmp/tailscaled.log 2>&1 &
    sleep 3
fi
tailscale up --authkey="$TS_AUTHKEY" \
    --hostname="mmx-vast-$(hostname | tr -c 'a-zA-Z0-9\n' -)" >>"$LOG" 2>&1 \
    || { log "ERROR: tailscale up failed (see /tmp/tailscaled.log)"; exit 1; }
log "tailnet joined as $(tailscale ip -4 2>/dev/null | head -1)"

# NAS key
mkdir -p /root/.ssh && chmod 700 /root/.ssh
if ! echo "$NAS_KEY_B64" | base64 -d > /root/.ssh/mmx_nas_key 2>/dev/null \
   || ! grep -q "BEGIN OPENSSH PRIVATE KEY" /root/.ssh/mmx_nas_key; then
    log "ERROR: NAS_KEY_B64 does not decode to an OpenSSH key"; exit 1
fi
chmod 600 /root/.ssh/mmx_nas_key

NAS_USERHOST="${NAS_DEST%%:*}"
NAS_BASE="${NAS_DEST#*:}"
NAS_SSH="ssh -i /root/.ssh/mmx_nas_key -o ProxyCommand='nc -X 5 -x 127.0.0.1:1055 %h %p' -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=15"

# wait for the NAS to be reachable through the fresh tailnet path — the first
# seconds after tailscale up can drop connections, and a failed listing must
# not be mistaken for an empty directory (the neb1 bug, 2026-08-07).
NAS_UP=""
for i in $(seq 1 12); do
    if eval "$NAS_SSH" "$NAS_USERHOST" "\"true\"" 2>/dev/null; then NAS_UP=1; break; fi
    log "NAS not reachable yet (attempt $i/12), retrying in 5s"
    sleep 5
done
[ -z "$NAS_UP" ] && { log "ERROR: NAS unreachable after 60s — no sync this session"; exit 1; }

# is NAS_BASE usable? Prints OK, LOCKED (an encrypted share that isn't mounted — its path is then just
# an empty plain folder under the mount point, never to be listed or written) or MISSING.
share_state() {
    eval "$NAS_SSH" "\"$NAS_USERHOST\"" "sh -s -- \"$NAS_BASE\"" <<'SEOF' 2>/dev/null
b=$1; enc="$(dirname "$b")/@$(basename "$b")@"
if [ -d "$enc" ] && ! awk -v m="$b" '$2 == m {f=1} END {exit !f}' /proc/mounts; then echo LOCKED
elif [ -d "$b" ]; then echo OK
else echo MISSING; fi
SEOF
}

# wait for the share to be unlocked before numbering the session (counting the nebs of a locked share
# finds none and starts again at neb1)
SAID=""
while :; do
    ST=$(share_state)
    case "$ST" in
        OK) break ;;
        LOCKED)
            [ -z "$SAID" ] && { log "$NAS_BASE is LOCKED — unlock it (viewer or vgo dash); waiting"; SAID=1; }
            echo "$(date '+%F %T') waiting: $NAS_BASE is locked — unlock it to start this session's folder" >> /workspace/nas_sync.log
            sleep 30 ;;
        MISSING) log "ERROR: $NAS_BASE missing on NAS — check NAS_DEST"; exit 1 ;;
        *) sleep 15 ;;                                 # no answer: try again
    esac
done
[ -n "$SAID" ] && log "$NAS_BASE is unlocked — carrying on"

# session folder (sticky per instance)
NEB_FILE=/root/.neb_session
if [ -f "$NEB_FILE" ]; then
    NEB=$(cat "$NEB_FILE")
    log "resuming session $NEB"
else
    LISTING=$(eval "$NAS_SSH" "$NAS_USERHOST" "\"ls -1d $NAS_BASE/neb* 2>/dev/null\"") || LISTING=""
    LAST=$(printf '%s\n' "$LISTING" | grep -oE 'neb[0-9]+$' | grep -oE '[0-9]+' | sort -n | tail -1)
    # empty listing on a base dir that should have history is suspicious — verify
    # the base dir itself before defaulting to neb1
    if [ -z "$LAST" ] && ! eval "$NAS_SSH" "$NAS_USERHOST" "\"test -d $NAS_BASE\""; then
        log "ERROR: $NAS_BASE missing on NAS — check NAS_DEST"; exit 1
    fi
    NEB="neb$(( ${LAST:-0} + 1 ))"
    eval "$NAS_SSH" "$NAS_USERHOST" "\"mkdir -p $NAS_BASE/$NEB\"" \
        || { log "ERROR: cannot create $NAS_BASE/$NEB"; exit 1; }
    echo "$NEB" > "$NEB_FILE"
    log "session folder: $NAS_BASE/$NEB"
fi

# sync loop with heartbeat
mkdir -p /workspace/ComfyUI/output
log "sync loop starting -> $NAS_BASE/$NEB (every 60s)"
while true; do
    ST=$(share_state)
    if [ "$ST" = LOCKED ]; then                        # never write under the mount point of a locked share
        echo "$(date '+%F %T') pass skipped: $NAS_BASE is locked — unlock it" >> /workspace/nas_sync.log
    elif [ "$ST" = OK ] && eval rsync -a --partial -e "\"$NAS_SSH\"" \
        /workspace/ComfyUI/output/ "$NAS_USERHOST:$NAS_BASE/$NEB/" >/dev/null 2>&1; then
        echo "$(date '+%F %T') pass ok -> $NEB" >> /workspace/nas_sync.log
    else
        echo "$(date '+%F %T') pass FAILED" >> /workspace/nas_sync.log
    fi
    sleep 60
done
WEOF
chmod +x "$WORKER"

# export env for the worker, then fully detach it from this process group
export TS_AUTHKEY NAS_KEY_B64 NAS_DEST
setsid nohup "$WORKER" >/dev/null 2>&1 < /dev/null &
echo "[extras] nas_worker detached (pid $!)" >> "$LOG"
