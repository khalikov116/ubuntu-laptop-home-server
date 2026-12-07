#!/usr/bin/env python3
"""Resumable multi-connection downloader for Qwen4-35B-A3B-abliterated-UD-IQ2_XS."""

from concurrent.futures import ThreadPoolExecutor, as_completed
import json
import os
from pathlib import Path
import threading
import time
import urllib.request

BASE_DIR = Path(os.environ.get("QWEN4_DIR", str(Path.home() / "models/qwen4-abliterated")))
STATUS_PATH = BASE_DIR / "status.json"
LOG_PATH = BASE_DIR / "download.log"
READY_PATH = BASE_DIR / "READY"

REPO = "SC117/Qwen4-35B-A3B-abliterated-UD-GGUF"
CHUNK_SIZE = 32 * 1024 * 1024  # 32 MiB
MAX_WORKERS = 6

FILES = [
    {
        "name": "Qwen4-35B-A3B-abliterated-UD-IQ2_XS-00001-of-00002.gguf",
        "remote": "UD-IQ2_XS/Qwen4-35B-A3B-abliterated-UD-IQ2_XS-00001-of-00002.gguf",
        "size": 12954108000,
    },
    {
        "name": "Qwen4-35B-A3B-abliterated-UD-IQ2_XS-00002-of-00002.gguf",
        "remote": "UD-IQ2_XS/Qwen4-35B-A3B-abliterated-UD-IQ2_XS-00002-of-00002.gguf",
        "size": 11520258240,
    },
]
TOTAL_BYTES = sum(f["size"] for f in FILES)

DIRECT_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))
_PROXY_URL = (os.environ.get("HTTPS_PROXY") or os.environ.get("https_proxy") or "").strip()
PROXY_OPENER = (
    urllib.request.build_opener(urllib.request.ProxyHandler({"http": _PROXY_URL, "https": _PROXY_URL}))
    if _PROXY_URL
    else DIRECT_OPENER
)

_lock = threading.Lock()
_completed_before = 0
_current_file = ""
_current_done = 0
_start_ts = time.monotonic()
_bytes_this_session = 0


def log(msg: str) -> None:
    line = f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {msg}\n"
    with _lock:
        with LOG_PATH.open("a", encoding="utf-8") as fh:
            fh.write(line)


def atomic_write_json(path: Path, data: dict) -> None:
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, path)


def write_status(state: str, error: str = "") -> None:
    with _lock:
        done_total = _completed_before + _current_done
        elapsed = max(time.monotonic() - _start_ts, 0.1)
        speed_bps = _bytes_this_session / elapsed
        remaining = max(TOTAL_BYTES - done_total, 0)
        eta_min = round((remaining / speed_bps) / 60.0, 1) if speed_bps > 1024 else None
        payload = {
            "state": state,
            "pid": os.getpid(),
            "current_file": _current_file,
            "downloaded_bytes": done_total,
            "total_bytes": TOTAL_BYTES,
            "downloaded_gib": round(done_total / (1024**3), 2),
            "total_gib": round(TOTAL_BYTES / (1024**3), 2),
            "percent": round((done_total / TOTAL_BYTES) * 100.0, 2),
            "speed_mbps": round(speed_bps / (1024 * 1024), 2),
            "eta_minutes": eta_min,
            "updated_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        }
        if error:
            payload["error"] = error
        atomic_write_json(STATUS_PATH, payload)


def fetch_chunk(remote_path: str, start: int, end: int) -> bytes:
    expected_len = end - start + 1
    sources = [
        (f"https://huggingface.co/{REPO}/resolve/main/{remote_path}", PROXY_OPENER),
        (f"https://hf-mirror.com/{REPO}/resolve/main/{remote_path}", DIRECT_OPENER),
    ]
    last_err = None
    for attempt in range(6):
        url, opener = sources[attempt % len(sources)]
        try:
            req = urllib.request.Request(
                url,
                headers={"Range": f"bytes={start}-{end}", "User-Agent": "Mozilla/5.0"},
            )
            with opener.open(req, timeout=45) as resp:
                if resp.status != 206:
                    raise RuntimeError(f"Expected HTTP 206, got {resp.status} from {url}")
                data = resp.read()
                if len(data) != expected_len:
                    raise RuntimeError(f"Short read {len(data)} != {expected_len} for {start}-{end}")
                return data
        except Exception as exc:  # noqa: BLE001
            last_err = exc
            time.sleep(min(2 * (attempt + 1), 10))
    raise RuntimeError(f"Chunk {start}-{end} failed: {last_err}")


def download_file(spec: dict) -> None:
    global _completed_before, _current_file, _current_done, _bytes_this_session

    name = spec["name"]
    remote = spec["remote"]
    total_size = spec["size"]
    final_path = BASE_DIR / name
    part_path = BASE_DIR / (name + ".part")
    state_path = BASE_DIR / (name + ".parts.json")

    if final_path.exists() and final_path.stat().st_size == total_size:
        with _lock:
            _completed_before += total_size
            _current_file = name
            _current_done = 0
        log(f"Already complete: {name}")
        return

    ranges = []
    pos = 0
    idx = 0
    while pos < total_size:
        end = min(pos + CHUNK_SIZE - 1, total_size - 1)
        ranges.append((idx, pos, end))
        pos = end + 1
        idx += 1

    done_set: set[int] = set()
    if part_path.exists() and state_path.exists():
        try:
            saved = json.loads(state_path.read_text(encoding="utf-8"))
            if saved.get("size") == total_size:
                done_set = set(saved.get("done", []))
        except Exception:
            done_set = set()

    if not part_path.exists() or part_path.stat().st_size != total_size:
        fd_init = os.open(part_path, os.O_CREAT | os.O_RDWR, 0o644)
        try:
            os.ftruncate(fd_init, total_size)
        finally:
            os.close(fd_init)
        done_set = set()

    already_bytes = sum((ranges[i][2] - ranges[i][1] + 1) for i in done_set if i < len(ranges))
    with _lock:
        _current_file = name
        _current_done = already_bytes

    pending = [r for r in ranges if r[0] not in done_set]
    log(f"Downloading {name}: {len(pending)}/{len(ranges)} chunks remaining")

    fd = os.open(part_path, os.O_RDWR)
    completed_since_save = 0
    try:
        with ThreadPoolExecutor(max_workers=MAX_WORKERS) as pool:
            futs = {
                pool.submit(fetch_chunk, remote, start, end): (cidx, start, end)
                for (cidx, start, end) in pending
            }
            for fut in as_completed(futs):
                cidx, start, end = futs[fut]
                data = fut.result()
                os.pwrite(fd, data, start)
                chunk_len = end - start + 1
                with _lock:
                    done_set.add(cidx)
                    _current_done += chunk_len
                    _bytes_this_session += chunk_len
                    completed_since_save += 1
                    if completed_since_save >= 4:
                        atomic_write_json(state_path, {"size": total_size, "done": sorted(done_set)})
                        completed_since_save = 0
    finally:
        os.fsync(fd)
        os.close(fd)

    atomic_write_json(state_path, {"size": total_size, "done": sorted(done_set)})
    if len(done_set) != len(ranges):
        raise RuntimeError(f"Incomplete download for {name}: {len(done_set)}/{len(ranges)}")

    os.replace(part_path, final_path)
    if final_path.stat().st_size != total_size:
        raise RuntimeError(f"Size mismatch after rename for {name}")
    state_path.unlink(missing_ok=True)
    with _lock:
        _completed_before += total_size
        _current_done = 0
    log(f"Finished {name} ({total_size} bytes)")


def main() -> int:
    BASE_DIR.mkdir(parents=True, exist_ok=True)
    stop_evt = threading.Event()

    def ticker() -> None:
        while not stop_evt.wait(5.0):
            write_status("downloading")

    t = threading.Thread(target=ticker, daemon=True)
    t.start()
    try:
        write_status("downloading")
        for spec in FILES:
            download_file(spec)
        READY_PATH.write_text("ok\n", encoding="utf-8")
        write_status("ready")
        log("All files ready.")
        return 0
    except Exception as exc:  # noqa: BLE001
        log(f"ERROR: {exc}")
        write_status("error", str(exc))
        return 1
    finally:
        stop_evt.set()
        t.join(timeout=2.0)


if __name__ == "__main__":
    raise SystemExit(main())
