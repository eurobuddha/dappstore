#!/bin/bash
# Keep this host pinned to the CURRENT PandaDapps store snapshot. Runs on maxlite from a timer.
#
# PULL, NOT PUSH — and deliberately so. The obvious design has the Pi rsync its staged snapshot to
# the mirror and run `ipfs add` there, but that needs a root SSH key from the Pi to this box, ships
# 1.1 GB of files, and leaves the mirror stale whenever the Pi's build aborts. Instead the mirror
# reads one small file over HTTPS and fetches the snapshot over IPFS itself:
#
#   - no cross-host SSH trust, and no new key to hold or rotate
#   - bitswap moves only the blocks that actually CHANGED between snapshots, not the whole tree
#   - self-healing: if this box is down for a day, the next tick pins whatever is current, with no
#     queue to drain and nothing on the Pi that has to remember we exist
#   - the Pi's build cannot fail because of anything here, which is the standing rule that
#     redundancy is never a gate
#
# The Pi sits behind a residential NAT but advertises a public QUIC address, and both nodes carry
# each other in Peering.Peers, so kubo keeps the link up and reconnects on its own.
set -euo pipefail

CID_URL=https://eurobuddha.com/ipfs-cid-current.txt
FALLBACK_URL=https://store.eurobuddha.com/ipfs-cid-current.txt   # sally mirrors the webroot
IPFS_PATH=/var/lib/ipfs
STATE=/var/lib/ipfs-mirror/current.cid
# Allow incremental peer transfer first. A stalled peer must leave enough time for the
# publisher's HTTPS gateway to deliver the same current-only tree.
PEER_TIMEOUT=120
GATEWAY=https://ipfs.eurobuddha.com

export IPFS_PATH
as_ipfs(){ sudo -u ipfs env IPFS_PATH="$IPFS_PATH" "$@"; }
log(){ echo "[ipfs-mirror $(date '+%F %T')] $*"; }

install -d -m 755 "$(dirname "$STATE")"

# single-instance: a slow first fetch must not overlap the next tick
exec 9>/var/lock/ipfs-mirror-sync.lock
flock -n 9 || { log "another sync is running - exiting"; exit 0; }

fetch_cid(){
    curl -fsSL --max-time 30 "$CID_URL" 2>/dev/null || curl -fsSL --max-time 30 "$FALLBACK_URL" 2>/dev/null || true
}

CID=$(fetch_cid | tr -d '[:space:]')
if ! [[ "$CID" =~ ^bafy[a-z2-7]{55}$ ]]; then
    log "WARN could not read the store snapshot CID"
    exit 1
fi

HAVE=$(cat "$STATE" 2>/dev/null || echo none)
if [ "$CID" = "$HAVE" ] && as_ipfs ipfs pin ls --type=recursive "$CID" >/dev/null 2>&1; then
    log "already pinned $CID"
    exit 0
fi

log "fetching $CID"
if ! as_ipfs ipfs --timeout="${PEER_TIMEOUT}s" pin add --recursive --progress=false "$CID"; then
    log "peer fetch timed out or failed; importing $CID from the store gateway"
    as_ipfs python3 - "$GATEWAY" "$CID" <<'MIRROR_PY'
import json
import subprocess
import sys
import tempfile
from pathlib import PurePosixPath
from urllib.parse import urlsplit

gateway, root = sys.argv[1:]
catalog_url = "https://raw.githubusercontent.com/eurobuddha/minima-core-apks/main/apks.json"

def ipfs(*args):
    return subprocess.check_output(["ipfs", *args], text=True).strip()

def present(cid):
    return subprocess.run(["ipfs", "--offline", "dag", "stat", "--progress=false", cid],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0

def download(url, output):
    subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location",
                    "--connect-timeout", "20", "--max-time", "14400", url], stdout=output, check=True)
    output.seek(0)

def import_car(cid, block_only=False):
    query = "?format=car&dag-scope=block" if block_only else "?format=car"
    with tempfile.TemporaryFile() as archive:
        download(gateway + "/ipfs/" + cid + query, archive)
        subprocess.run(["ipfs", "dag", "import", "--pin-roots=false", "--silent"], stdin=archive, check=True)

def directory(cid):
    import_car(cid, block_only=True)
    return {link["Name"]: link["Hash"]["/"] for link in json.loads(ipfs("--offline", "dag", "get", cid))["Links"]}

def release_matches(url, expected):
    try:
        with tempfile.TemporaryFile() as binary:
            download(url, binary)
            actual = subprocess.check_output(["ipfs", "add", "--cid-version=1", "--pin=false", "-Q"],
                                             stdin=binary, text=True).strip()
            return actual == expected
    except subprocess.CalledProcessError:
        return False

# The catalogue supplies download locations. Only a CID from the requested snapshot establishes identity.
urls = {}
try:
    with tempfile.TemporaryFile() as catalog:
        download(catalog_url, catalog)
        for row in json.load(catalog)["apps"]:
            url = row["file"]
            if url.startswith(("https://github.com/eurobuddha/", "https://raw.githubusercontent.com/eurobuddha/")):
                urls[PurePosixPath(urlsplit(url).path).name] = url
except (subprocess.CalledProcessError, ValueError, KeyError):
    pass

top = directory(root)
for name, cid in directory(top.pop("apks")).items():
    if present(cid):
        continue
    if name in urls and release_matches(urls[name], cid):
        print("verified", name, flush=True)
    else:
        import_car(cid)
for name, cid in top.items():
    if not present(cid):
        import_car(cid)
MIRROR_PY
    as_ipfs ipfs --timeout="${PEER_TIMEOUT}s" pin add --recursive --progress=false "$CID"
fi
as_ipfs ipfs pin ls --type=recursive "$CID" >/dev/null
echo "$CID" > "$STATE.tmp"
mv "$STATE.tmp" "$STATE"
log "pinned $CID"

# Retire only the previous snapshot recorded by this job.
if [[ "$HAVE" != "$CID" && "$HAVE" =~ ^bafy[a-z2-7]{55}$ ]] && \
        as_ipfs ipfs pin ls --type=recursive "$HAVE" >/dev/null 2>&1; then
    as_ipfs ipfs pin rm "$HAVE" >/dev/null
fi
as_ipfs ipfs repo gc >/dev/null
log "done - this host now provides $CID"
