"""Parallel ranged download with a SHA-256 check: pdl.py URL OUT SHA256 [THREADS].

One HTTPS stream from huggingface.co ran at about 25 MB/s on talos-3 and 6-8 ranged streams at about 60 MB/s,
so the 33 GB model downloads in about 10 minutes instead of 25. Writes OUT.part, checks the hash, then renames,
so a half-written file never has the final name. The Strata image has no curl or wget, only its own Python.
"""
import hashlib, os, sys, threading, time, urllib.request

url, out, want = sys.argv[1], sys.argv[2], sys.argv[3].lower()
nthreads = int(sys.argv[4]) if len(sys.argv) > 4 else 6
part = out + ".part"

with urllib.request.urlopen(urllib.request.Request(url, method="HEAD"), timeout=60) as r:
    total = int(r.headers["Content-Length"])
fd = os.open(part, os.O_RDWR | os.O_CREAT | os.O_TRUNC)
os.ftruncate(fd, total)
CH = 128 << 20
chunks = [(o, min(CH, total - o)) for o in range(0, total, CH)]
lock = threading.Lock()
done = [0]
failed = []


def worker():
    while True:
        with lock:
            if not chunks:
                return
            off, ln = chunks.pop(0)
        for attempt in range(8):
            try:
                rq = urllib.request.Request(url, headers={"Range": f"bytes={off}-{off + ln - 1}"})
                with urllib.request.urlopen(rq, timeout=60) as r:
                    pos = off
                    while pos < off + ln:
                        b = r.read(4 << 20)
                        if not b:
                            raise IOError("short read")
                        os.pwrite(fd, b, pos)
                        pos += len(b)
                        with lock:
                            done[0] += len(b)
                break
            except Exception as e:  # noqa: BLE001 - retry the chunk
                time.sleep(2 + attempt)
        else:
            failed.append(off)
            return


ts = [threading.Thread(target=worker) for _ in range(nthreads)]
for t in ts:
    t.start()
t0 = time.time()
while any(t.is_alive() for t in ts):
    time.sleep(30)
    print(f"{os.path.basename(out)}: {done[0] / 2**30:.1f}/{total / 2**30:.1f} GiB, {done[0] / 2**20 / (time.time() - t0):.0f} MiB/s", flush=True)
os.close(fd)
if failed:
    sys.exit(f"{out}: {len(failed)} chunk(s) failed after 8 tries")
h = hashlib.sha256()
with open(part, "rb") as f:
    for blk in iter(lambda: f.read(8 << 20), b""):
        h.update(blk)
if h.hexdigest() != want:
    os.unlink(part)
    sys.exit(f"{out}: sha256 {h.hexdigest()} is not the pinned {want}")
os.rename(part, out)
print(f"{os.path.basename(out)}: ok", flush=True)
