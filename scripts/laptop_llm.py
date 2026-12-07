#!/usr/bin/env python3
"""CLI and MCP stdio bridge to Ollama and llama.cpp (Qwen4) on a remote Ubuntu laptop over Tailscale SSH."""

from __future__ import annotations

import argparse
import base64
import json
import os
import socket
import subprocess
import sys
import time
from typing import Any

DEFAULT_HOSTS = ("user@100.x.y.z", "user@192.168.1.100")
FAST_MODEL = "qwen3.5:4b"
CODE_MODEL = "qwen3.5:9b"
UNCENSORED_MODEL_LABEL = "Qwen4-35B-A3B-abliterated-UD-IQ2_XS"
DEFAULT_NUM_CTX = 8192

_REMOTE_RUNNER = r"""
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

OLLAMA_URL = "http://127.0.0.1:11434/api/generate"
OLLAMA_CHAT_URL = "http://127.0.0.1:11434/api/chat"
OLLAMA_BIN = str(Path.home() / ".local/bin/ollama")
LLAMA_SERVER_BIN = str(Path.home() / ".local/bin/llama-server")
QWEN4_DIR = Path(os.environ.get("QWEN4_DIR", str(Path.home() / "models/qwen4-abliterated")))
QWEN4_MODEL = QWEN4_DIR / "Qwen4-35B-A3B-abliterated-UD-IQ2_XS-00001-of-00002.gguf"
QWEN4_READY = QWEN4_DIR / "READY"
QWEN4_STATUS = QWEN4_DIR / "status.json"
QWEN4_PID = QWEN4_DIR / "download.pid"
QWEN4_SERVER_STATE = QWEN4_DIR / "server_state.json"
QWEN4_LAST_USED = QWEN4_DIR / "last_used.ts"
QWEN4_SERVER_LOG = QWEN4_DIR / "llama_server.log"
QWEN4_WARM_PORT = 11435


def read_mem_stats():
    vals = {}
    for line in Path("/proc/meminfo").read_text(encoding="utf-8", errors="ignore").splitlines():
        if line.startswith(("MemTotal:", "MemAvailable:")):
            k, v = line.split(":", 1)
            vals[k] = int(v.strip().split()[0])
    total_kb = vals.get("MemTotal")
    avail_kb = vals.get("MemAvailable")
    if not total_kb or avail_kb is None:
        return None, None, None, None
    gib = 1024 * 1024
    total_gib = round(total_kb / gib, 2)
    avail_gib = round(avail_kb / gib, 2)
    used_gib = round(max(total_kb - avail_kb, 0) / gib, 2)
    pct = round(((total_kb - avail_kb) / total_kb) * 100.0, 1)
    return total_gib, used_gib, avail_gib, pct


def read_mem_avail_gib():
    return read_mem_stats()[2]


def read_cpu_percent():
    def snap():
        first = Path("/proc/stat").read_text(encoding="utf-8", errors="ignore").splitlines()[0]
        parts = [int(x) for x in first.split()[1:9]]
        idle = parts[3] + (parts[4] if len(parts) > 4 else 0)
        return sum(parts), idle

    try:
        tot1, idle1 = snap()
        time.sleep(0.18)
        tot2, idle2 = snap()
        dt = tot2 - tot1
        di = idle2 - idle1
        if dt <= 0:
            return 0.0
        return round(max(0.0, min(100.0, 100.0 * (1.0 - di / dt))), 1)
    except Exception:
        return None


def read_disk_stats():
    du = shutil.disk_usage("/")
    gib = 1024.0 ** 3
    total_gib = round(du.total / gib, 1)
    used_gib = round(du.used / gib, 1)
    free_gib = round(du.free / gib, 1)
    pct = round((du.used / du.total) * 100.0, 1) if du.total else 0.0
    return total_gib, used_gib, free_gib, pct


def read_swap_used_mib():
    vals = {}
    for line in Path("/proc/meminfo").read_text(encoding="utf-8", errors="ignore").splitlines():
        if line.startswith(("SwapTotal:", "SwapFree:")):
            k, v = line.split(":", 1)
            vals[k] = int(v.strip().split()[0])
    if "SwapTotal" in vals and "SwapFree" in vals:
        return round((vals["SwapTotal"] - vals["SwapFree"]) / 1024.0, 1)
    return None


def read_pkg_temp_c():
    for z in Path("/sys/class/thermal").glob("thermal_zone*"):
        if (z / "type").read_text(encoding="utf-8", errors="ignore").strip() == "x86_pkg_temp":
            return round(int((z / "temp").read_text(encoding="utf-8").strip()) / 1000.0, 1)
    return None


def read_fan_rpm():
    fan_path = Path("/sys/class/hwmon/hwmon1/fan1_input")
    if fan_path.exists():
        try:
            return int(fan_path.read_text(encoding="utf-8").strip())
        except ValueError:
            return None
    return None


def read_ollama_ps():
    out = subprocess.check_output([OLLAMA_BIN, "ps"], text=True).strip()
    lines = [ln for ln in out.splitlines() if ln.strip()]
    return lines[1:] if len(lines) > 1 else []


def is_pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def stop_warm_qwen4():
    if not QWEN4_SERVER_STATE.exists():
        return
    try:
        state = json.loads(QWEN4_SERVER_STATE.read_text(encoding="utf-8"))
        pid = int(state.get("pid", 0))
    except Exception:
        pid = 0
    if pid > 0 and is_pid_alive(pid):
        try:
            os.kill(pid, signal.SIGTERM)
            for _ in range(15):
                if not is_pid_alive(pid):
                    break
                time.sleep(0.1)
            if is_pid_alive(pid):
                os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
    QWEN4_SERVER_STATE.unlink(missing_ok=True)


def stop_all_ollama_models():
    for line in read_ollama_ps():
        parts = line.split()
        if parts:
            subprocess.run(
                [OLLAMA_BIN, "stop", parts[0]],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )


def read_loaded_models():
    models = read_ollama_ps()
    if QWEN4_SERVER_STATE.exists():
        try:
            state = json.loads(QWEN4_SERVER_STATE.read_text(encoding="utf-8"))
            pid = int(state.get("pid", 0))
            if pid > 0 and is_pid_alive(pid):
                models.append("Qwen4-35B-A3B-abliterated (warm 2m)")
            else:
                QWEN4_SERVER_STATE.unlink(missing_ok=True)
        except Exception:
            pass
    return models


def read_qwen4_download_status():
    ready = QWEN4_READY.exists() and QWEN4_MODEL.exists()
    info = {"ready": ready}
    if QWEN4_STATUS.exists():
        try:
            info.update(json.loads(QWEN4_STATUS.read_text(encoding="utf-8")))
        except Exception as exc:
            info["status_read_error"] = str(exc)
    else:
        info["state"] = "ready" if ready else "not_started"

    if QWEN4_PID.exists():
        try:
            pid = int(QWEN4_PID.read_text(encoding="utf-8").strip())
            info["downloader_pid"] = pid
            info["downloader_alive"] = is_pid_alive(pid)
        except Exception:
            pass
    return info


def collect_status():
    mem_total, mem_used, mem_avail, mem_pct = read_mem_stats()
    disk_total, disk_used, disk_free, disk_pct = read_disk_stats()
    return {
        "hostname": socket.gethostname(),
        "cpu_percent": read_cpu_percent(),
        "mem_total_gib": mem_total,
        "mem_used_gib": mem_used,
        "mem_avail_gib": mem_avail,
        "mem_percent": mem_pct,
        "disk_total_gib": disk_total,
        "disk_used_gib": disk_used,
        "disk_free_gib": disk_free,
        "disk_percent": disk_pct,
        "pkg_temp_c": read_pkg_temp_c(),
        "fan1_input": read_fan_rpm(),
        "loaded_models": read_loaded_models(),
        "qwen4_status": read_qwen4_download_status(),
    }


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _touch_last_used():
    QWEN4_LAST_USED.write_text(str(time.time()), encoding="utf-8")


def _build_qwen4_cmd(port: int, num_ctx: int, think: bool) -> list[str]:
    cmd = [
        LLAMA_SERVER_BIN,
        "-m", str(QWEN4_MODEL),
        "--host", "127.0.0.1",
        "--port", str(port),
        "-c", str(num_ctx),
        "--jinja",
        "--load-mode", "mmap",
        "--lazy-mode", "on",
        "--spec-type", "draft-mtp",
        "--spec-draft-n-max", "2",
        "--no-webui",
    ]
    if think:
        cmd.extend(["--reasoning", "on", "--reasoning-effort", "low"])
    else:
        cmd.extend(["--reasoning", "off"])
    return cmd


def _spawn_reaper(pid: int, keep_alive_s: int):
    reaper_code = (
        "import os, signal, sys, time\n"
        "from pathlib import Path\n"
        "pid = int(sys.argv[1])\n"
        "ttl = float(sys.argv[2])\n"
        "ts_path = Path(sys.argv[3])\n"
        "state_path = Path(sys.argv[4])\n"
        "while True:\n"
        "    time.sleep(10)\n"
        "    try:\n"
        "        os.kill(pid, 0)\n"
        "    except OSError:\n"
        "        state_path.unlink(missing_ok=True)\n"
        "        break\n"
        "    try:\n"
        "        last = float(ts_path.read_text(encoding='utf-8').strip())\n"
        "    except Exception:\n"
        "        last = 0.0\n"
        "    if time.time() - last >= ttl:\n"
        "        try:\n"
        "            os.kill(pid, signal.SIGTERM)\n"
        "        except OSError:\n"
        "            pass\n"
        "        state_path.unlink(missing_ok=True)\n"
        "        break\n"
    )
    subprocess.Popen(
        [
            sys.executable,
            "-c",
            reaper_code,
            str(pid),
            str(keep_alive_s),
            str(QWEN4_LAST_USED),
            str(QWEN4_SERVER_STATE),
        ],
        start_new_session=True,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def _health_ok(port: int) -> bool:
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=1.5) as resp:
            return resp.status == 200
    except Exception:
        return False


def run_qwen4_uncensored(req_data: dict):
    dl = read_qwen4_download_status()
    if not dl.get("ready"):
        return {
            "not_ready": True,
            "qwen4_status": dl,
        }

    stop_all_ollama_models()

    messages = req_data.get("messages")
    if not messages:
        messages = [{"role": "user", "content": req_data["prompt"]}]
    think = bool(req_data.get("think", False))
    max_tokens = int(req_data.get("max_tokens", 768))
    num_ctx = int(req_data.get("num_ctx", 8192))
    keep_alive_s = int(req_data.get("keep_alive_s", 0))

    t0 = time.monotonic()
    ephemeral_proc = None
    stderr_file = None

    def stop_ephemeral():
        if ephemeral_proc is not None and ephemeral_proc.poll() is None:
            ephemeral_proc.terminate()
            try:
                ephemeral_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                ephemeral_proc.kill()
                ephemeral_proc.wait(timeout=2)

    try:
        if keep_alive_s > 0:
            port = QWEN4_WARM_PORT
            reused = False
            if QWEN4_SERVER_STATE.exists():
                try:
                    st = json.loads(QWEN4_SERVER_STATE.read_text(encoding="utf-8"))
                    pid = int(st.get("pid", 0))
                    if (
                        pid > 0
                        and is_pid_alive(pid)
                        and bool(st.get("think")) == think
                        and int(st.get("num_ctx", num_ctx)) == num_ctx
                        and _health_ok(port)
                    ):
                        reused = True
                except Exception:
                    reused = False

            if reused:
                load_s = 0.0
            else:
                stop_warm_qwen4()
                cmd = _build_qwen4_cmd(port, num_ctx, think)
                log_fh = QWEN4_SERVER_LOG.open("w", encoding="utf-8", errors="replace")
                proc = subprocess.Popen(
                    cmd,
                    start_new_session=True,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=log_fh,
                )
                log_fh.close()
                deadline = t0 + 180.0
                while time.monotonic() < deadline:
                    rc = proc.poll()
                    if rc is not None:
                        err = QWEN4_SERVER_LOG.read_text(encoding="utf-8", errors="replace") if QWEN4_SERVER_LOG.exists() else ""
                        raise RuntimeError(f"llama-server exited ({rc}): {err[-1500:]}")
                    if _health_ok(port):
                        break
                    time.sleep(0.5)
                else:
                    try:
                        os.kill(proc.pid, signal.SIGTERM)
                    except OSError:
                        pass
                    raise RuntimeError("llama-server healthcheck timed out after 180s")

                _touch_last_used()
                QWEN4_SERVER_STATE.write_text(
                    json.dumps({"pid": proc.pid, "port": port, "think": think, "num_ctx": num_ctx}),
                    encoding="utf-8",
                )
                _spawn_reaper(proc.pid, keep_alive_s)
                load_s = round(time.monotonic() - t0, 2)

            _touch_last_used()
        else:
            stop_warm_qwen4()
            port = pick_free_port()
            cmd = _build_qwen4_cmd(port, num_ctx, think)
            stderr_file = tempfile.TemporaryFile(mode="w+", encoding="utf-8", errors="replace")
            ephemeral_proc = subprocess.Popen(
                cmd,
                stdout=subprocess.DEVNULL,
                stderr=stderr_file,
                text=True,
            )
            deadline = t0 + 180.0
            while time.monotonic() < deadline:
                rc = ephemeral_proc.poll()
                if rc is not None:
                    stderr_file.seek(0)
                    err = stderr_file.read()
                    raise RuntimeError(f"llama-server exited ({rc}): {err[-1500:]}")
                if _health_ok(port):
                    break
                time.sleep(0.5)
            else:
                raise RuntimeError("llama-server healthcheck timed out after 180s")
            load_s = round(time.monotonic() - t0, 2)

        chat_body = {
            "messages": messages,
            "max_tokens": max_tokens,
            "temperature": 1.0 if think else 0.7,
            "top_p": 0.95 if think else 0.80,
            "top_k": 20,
            "presence_penalty": 0.0 if think else 1.5,
            "stream": False,
        }
        chat_req = urllib.request.Request(
            f"http://127.0.0.1:{port}/v1/chat/completions",
            data=json.dumps(chat_body).encode("utf-8"),
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(chat_req, timeout=240) as cresp:
            cdata = json.loads(cresp.read().decode("utf-8"))

        if keep_alive_s > 0:
            _touch_last_used()

        wall_s = round(time.monotonic() - t0, 2)
        active_mem_avail_gib = read_mem_avail_gib()
        active_swap_used_mib = read_swap_used_mib()
        active_temp_c = read_pkg_temp_c()
        if keep_alive_s == 0:
            stop_ephemeral()

        msg = cdata["choices"][0]["message"]
        content = (msg.get("content") or "").strip()
        timings = cdata.get("timings") or {}
        usage = cdata.get("usage") or {}
        return {
            "model": "Qwen4-35B-A3B-abliterated-UD-IQ2_XS",
            "response": content,
            "load_s": load_s,
            "prompt_tokens": int(timings.get("prompt_n") or usage.get("prompt_tokens") or 0),
            "prompt_tok_s": round(float(timings.get("prompt_per_second", 0.0) or 0.0), 1),
            "eval_tokens": int(timings.get("predicted_n") or usage.get("completion_tokens") or 0),
            "eval_tok_s": round(float(timings.get("predicted_per_second", 0.0) or 0.0), 1),
            "wall_s": wall_s,
            "keep_alive_s": keep_alive_s,
            "active_mem_avail_gib": active_mem_avail_gib,
            "active_swap_used_mib": active_swap_used_mib,
            "active_temp_c": active_temp_c,
            "status_after": collect_status(),
        }
    finally:
        stop_ephemeral()
        if stderr_file is not None:
            stderr_file.close()


req_data = json.loads(sys.stdin.read())
action = req_data.get("action", "generate")

if action == "status":
    print(json.dumps(collect_status(), ensure_ascii=False))
    sys.exit(0)

if action == "download_status":
    print(json.dumps(read_qwen4_download_status(), ensure_ascii=False))
    sys.exit(0)

if action == "qwen4_uncensored":
    print(json.dumps(run_qwen4_uncensored(req_data), ensure_ascii=False))
    sys.exit(0)

if action == "ollama_chat":
    stop_warm_qwen4()
    payload = json.dumps(req_data["ollama_payload"]).encode("utf-8")
    http_req = urllib.request.Request(
        OLLAMA_CHAT_URL,
        data=payload,
        headers={"Content-Type": "application/json"},
    )
    t0 = time.monotonic()
    with urllib.request.urlopen(http_req, timeout=req_data.get("timeout", 240)) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    wall_s = round(time.monotonic() - t0, 2)
    pe_cnt = data.get("prompt_eval_count", 0) or 0
    pe_dur_s = (data.get("prompt_eval_duration", 0) or 0) / 1e9
    ev_cnt = data.get("eval_count", 0) or 0
    ev_dur_s = (data.get("eval_duration", 0) or 0) / 1e9
    load_s = round((data.get("load_duration", 0) or 0) / 1e9, 2)
    result = {
        "model": req_data["ollama_payload"]["model"],
        "response": (data.get("message", {}).get("content") or "").strip(),
        "load_s": load_s,
        "prompt_tokens": pe_cnt,
        "prompt_tok_s": round(pe_cnt / pe_dur_s, 1) if pe_dur_s > 0 else 0.0,
        "eval_tokens": ev_cnt,
        "eval_tok_s": round(ev_cnt / ev_dur_s, 1) if ev_dur_s > 0 else 0.0,
        "wall_s": wall_s,
        "keep_alive_s": req_data.get("keep_alive_s", 120),
        "status_after": collect_status(),
    }
    print(json.dumps(result, ensure_ascii=False))
    sys.exit(0)

stop_warm_qwen4()

payload = json.dumps(req_data["ollama_payload"]).encode("utf-8")
http_req = urllib.request.Request(
    OLLAMA_URL,
    data=payload,
    headers={"Content-Type": "application/json"},
)
t0 = time.monotonic()
with urllib.request.urlopen(http_req, timeout=req_data.get("timeout", 240)) as resp:
    data = json.loads(resp.read().decode("utf-8"))
wall_s = round(time.monotonic() - t0, 2)

pe_cnt = data.get("prompt_eval_count", 0) or 0
pe_dur_s = (data.get("prompt_eval_duration", 0) or 0) / 1e9
ev_cnt = data.get("eval_count", 0) or 0
ev_dur_s = (data.get("eval_duration", 0) or 0) / 1e9

result = {
    "model": req_data["ollama_payload"]["model"],
    "response": (data.get("response") or "").strip(),
    "prompt_tokens": pe_cnt,
    "prompt_tok_s": round(pe_cnt / pe_dur_s, 1) if pe_dur_s > 0 else 0.0,
    "eval_tokens": ev_cnt,
    "eval_tok_s": round(ev_cnt / ev_dur_s, 1) if ev_dur_s > 0 else 0.0,
    "wall_s": wall_s,
    "status_after": collect_status(),
}
print(json.dumps(result, ensure_ascii=False))
""".strip()

_REMOTE_RUNNER_B64 = base64.b64encode(_REMOTE_RUNNER.encode("utf-8")).decode("ascii")


def _get_hosts() -> tuple[str, ...]:
    raw = os.environ.get("LAPTOP_LLM_HOSTS", "").strip()
    if raw:
        return tuple(h.strip() for h in raw.split(",") if h.strip())
    return DEFAULT_HOSTS


def _run_remote(request_obj: dict[str, Any], timeout_s: int = 260) -> dict[str, Any]:
    """Execute a request on the laptop server over SSH with Tailscale-first fallback."""
    remote_cmd = (
        f"python3 -c \"import base64; exec(base64.b64decode('{_REMOTE_RUNNER_B64}').decode())\""
    )
    payload_bytes = json.dumps(request_obj, ensure_ascii=False).encode("utf-8")
    errors: list[str] = []

    for host in _get_hosts():
        cmd = [
            "ssh",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=15",
            "-o",
            "ServerAliveInterval=15",
            "-o",
            "ServerAliveCountMax=2",
            "-o",
            "ControlMaster=auto",
            "-o",
            "ControlPath=~/.ssh/laptop-llm-%C",
            "-o",
            "ControlPersist=300",
            host,
            remote_cmd,
        ]
        try:
            proc = subprocess.run(
                cmd,
                input=payload_bytes,
                capture_output=True,
                timeout=timeout_s,
                check=False,
            )
        except subprocess.TimeoutExpired:
            errors.append(f"{host}: SSH command timed out after {timeout_s}s")
            continue

        if proc.returncode == 0:
            stdout_text = proc.stdout.decode("utf-8", errors="replace").strip()
            parsed = json.loads(stdout_text)
            if isinstance(parsed, dict):
                parsed["host_used"] = host
            return parsed

        err_msg = proc.stderr.decode("utf-8", errors="replace").strip() or f"exit {proc.returncode}"
        errors.append(f"{host}: {err_msg}")
        if proc.returncode != 255:
            break

    raise RuntimeError("Unable to execute on laptop server: " + " | ".join(errors))


def _measure_tcp_ping_ms(host_ip: str, port: int = 22) -> float | None:
    try:
        t0 = time.perf_counter()
        with socket.create_connection((host_ip, port), timeout=3.0):
            return round((time.perf_counter() - t0) * 1000.0, 1)
    except OSError:
        return None


def query_status() -> dict[str, Any]:
    """Fetch live CPU, memory, disk, temperature, fan speed, ping, and model status."""
    res = _run_remote({"action": "status"}, timeout_s=30)
    host_used = str(res.get("host_used") or DEFAULT_HOSTS[0])
    host_ip = host_used.split("@")[-1]
    res["ping_ms"] = _measure_tcp_ping_ms(host_ip, 22)
    res["route"] = "Tailscale" if host_ip.startswith("100.") else "LAN"
    return res


def query_download_status() -> dict[str, Any]:
    """Fetch Qwen4-35B-A3B-abliterated download progress from the server."""
    return _run_remote({"action": "download_status"}, timeout_s=30)


def _format_not_ready(dl: dict[str, Any]) -> str:
    pct = dl.get("percent", 0.0)
    got = dl.get("downloaded_gib", 0.0)
    tot = dl.get("total_gib", 22.79)
    spd = dl.get("speed_mbps", 0.0)
    eta = dl.get("eta_minutes")
    eta_str = f", ETA ~{eta} мин" if eta is not None else ""
    return (
        f"Модель {UNCENSORED_MODEL_LABEL} ещё скачивается на сервере: "
        f"{pct}% ({got} / {tot} GiB, {spd} MB/s{eta_str}, state={dl.get('state')})."
    )


def run_uncensored(
    prompt: str,
    *,
    context: str = "",
    think: bool = False,
    max_tokens: int = 768,
    num_ctx: int = DEFAULT_NUM_CTX,
) -> dict[str, Any]:
    """Run Qwen4-35B-A3B-abliterated via ephemeral llama-server (0 RAM when idle)."""
    full_prompt = prompt.strip()
    if context.strip():
        full_prompt = f"{full_prompt}\n\n---\n{context.strip()}"

    return _run_remote(
        {
            "action": "qwen4_uncensored",
            "prompt": full_prompt,
            "think": think,
            "max_tokens": max_tokens,
            "num_ctx": num_ctx,
        },
        timeout_s=420,
    )


def run_generation(
    prompt: str,
    *,
    model: str = FAST_MODEL,
    context: str = "",
    think: bool = False,
    max_tokens: int = 512,
    temperature: float = 0.2,
    num_ctx: int = DEFAULT_NUM_CTX,
) -> dict[str, Any]:
    """Send a prompt to Ollama on the server and immediately unload the model (keep_alive=0)."""
    full_prompt = prompt.strip()
    if context.strip():
        full_prompt = f"{full_prompt}\n\n---\n{context.strip()}"

    return _run_remote(
        {
            "action": "generate",
            "timeout": 240,
            "ollama_payload": {
                "model": model,
                "prompt": full_prompt,
                "stream": False,
                "think": think,
                "keep_alive": 0,
                "options": {
                    "num_ctx": num_ctx,
                    "num_predict": max_tokens,
                    "temperature": temperature,
                },
            },
        },
        timeout_s=260,
    )


def run_chat_json(chat_req: dict[str, Any]) -> dict[str, Any]:
    """Run multi-turn chat against fast/code/uncensored model with warm 2m cache."""
    model_key = str(chat_req.get("model", "fast"))
    think = bool(chat_req.get("think", False))
    keep_alive_s = int(chat_req.get("keep_alive_s", 120))
    messages = list(chat_req.get("messages") or [])
    num_ctx = int(chat_req.get("num_ctx", DEFAULT_NUM_CTX))

    if model_key == "uncensored":
        max_tokens = int(chat_req.get("max_tokens") or 768)
        return _run_remote(
            {
                "action": "qwen4_uncensored",
                "messages": messages,
                "think": think,
                "max_tokens": max_tokens,
                "num_ctx": num_ctx,
                "keep_alive_s": keep_alive_s,
            },
            timeout_s=420,
        )

    if model_key == "code":
        ollama_model = CODE_MODEL
        default_max_tokens = 1024
        temperature = 0.15
    else:
        ollama_model = FAST_MODEL
        default_max_tokens = 512
        temperature = 0.2

    max_tokens = int(chat_req.get("max_tokens") or default_max_tokens)
    keep_alive_val: Any = f"{keep_alive_s}s" if keep_alive_s > 0 else 0
    return _run_remote(
        {
            "action": "ollama_chat",
            "timeout": 240,
            "keep_alive_s": keep_alive_s,
            "ollama_payload": {
                "model": ollama_model,
                "messages": messages,
                "stream": False,
                "think": think,
                "keep_alive": keep_alive_val,
                "options": {
                    "num_ctx": num_ctx,
                    "num_predict": max_tokens,
                    "temperature": temperature,
                },
            },
        },
        timeout_s=260,
    )


def _format_telemetry(res: dict[str, Any]) -> str:
    st = res.get("status_after") or {}
    parts = [
        res["model"],
        f"prompt {res['prompt_tok_s']} tok/s ({res.get('prompt_tokens', 0)} tok)",
        f"gen {res['eval_tok_s']} tok/s ({res.get('eval_tokens', 0)} tok)",
    ]
    if "load_s" in res:
        parts.append(f"load {res['load_s']}s")
    parts.append(f"wall {res['wall_s']}s")
    if res.get("active_temp_c") is not None:
        parts.append(f"peak CPU {res['active_temp_c']}°C")
    else:
        parts.append(f"CPU {st.get('pkg_temp_c')}°C")
    if res.get("active_mem_avail_gib") is not None:
        parts.append(
            f"active free {res['active_mem_avail_gib']} GiB (swap {res.get('active_swap_used_mib')} MiB)"
        )
    parts.append(f"idle free {st.get('mem_avail_gib')} GiB")
    ka_s = int(res.get("keep_alive_s", 0) or 0)
    parts.append(f"keep_alive={ka_s}s" if ka_s > 0 else "keep_alive=0")
    return "[" + " | ".join(parts) + "]"


def _mcp_tools_schema() -> list[dict[str, Any]]:
    return [
        {
            "name": "laptop_llm_ask",
            "description": (
                "Fast routine inference on the remote Ubuntu laptop (qwen3.5:4b, ~12.6 tok/s, "
                "think=false, auto-unloads from RAM). Best for log parsing, text summarization, "
                "and compressing bulky context."
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "prompt": {"type": "string", "description": "Instruction or question."},
                    "context": {
                        "type": "string",
                        "description": "Optional log snippet, text, or data to analyze.",
                    },
                },
                "required": ["prompt"],
            },
        },
        {
            "name": "laptop_llm_code",
            "description": (
                "Higher-quality coding inference on the remote Ubuntu laptop (qwen3.5:9b, "
                "~7 tok/s, think=false, auto-unloads from RAM). Best for code drafts, "
                "refactoring ideas, unit tests, and JSON/schema generation."
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "prompt": {"type": "string", "description": "Coding task or specification."},
                    "code_context": {
                        "type": "string",
                        "description": "Optional source code, error trace, or types.",
                    },
                },
                "required": ["prompt"],
            },
        },
        {
            "name": "laptop_llm_uncensored",
            "description": (
                "Uncensored (abliterated) Qwen4-35B-A3B-UD-IQ2_XS via ephemeral llama.cpp "
                "server on the remote Ubuntu laptop (mmap n-gram table on NVMe SSD, 0 RAM when idle)."
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "prompt": {"type": "string", "description": "Prompt for uncensored Qwen4."},
                    "context": {
                        "type": "string",
                        "description": "Optional extra context or code.",
                    },
                    "think": {
                        "type": "boolean",
                        "description": "Enable low-effort reasoning mode (default false).",
                    },
                },
                "required": ["prompt"],
            },
        },
        {
            "name": "laptop_llm_status",
            "description": (
                "Check live available RAM, CPU temperature (x86_pkg_temp), fan RPM, "
                "loaded Ollama models, and Qwen4 download/ready status on the remote Ubuntu laptop."
            ),
            "inputSchema": {"type": "object", "properties": {}},
        },
    ]


def _handle_mcp_tool_call(name: str, args: dict[str, Any]) -> dict[str, Any]:
    if name == "laptop_llm_status":
        status = query_status()
        return {"content": [{"type": "text", "text": json.dumps(status, ensure_ascii=False, indent=2)}]}

    if name == "laptop_llm_ask":
        res = run_generation(
            str(args.get("prompt", "")),
            model=FAST_MODEL,
            context=str(args.get("context", "")),
            max_tokens=512,
            temperature=0.2,
        )
        return {
            "content": [
                {"type": "text", "text": f"{res['response']}\n\n{_format_telemetry(res)}"}
            ]
        }

    if name == "laptop_llm_code":
        res = run_generation(
            str(args.get("prompt", "")),
            model=CODE_MODEL,
            context=str(args.get("code_context", "")),
            max_tokens=1024,
            temperature=0.15,
        )
        return {
            "content": [
                {"type": "text", "text": f"{res['response']}\n\n{_format_telemetry(res)}"}
            ]
        }

    if name == "laptop_llm_uncensored":
        res = run_uncensored(
            str(args.get("prompt", "")),
            context=str(args.get("context", "")),
            think=bool(args.get("think", False)),
        )
        if res.get("not_ready"):
            return {
                "content": [{"type": "text", "text": _format_not_ready(res["qwen4_status"])}],
                "isError": True,
            }
        return {
            "content": [
                {"type": "text", "text": f"{res['response']}\n\n{_format_telemetry(res)}"}
            ]
        }

    return {"content": [{"type": "text", "text": f"Unknown tool: {name}"}], "isError": True}


def _send_jsonrpc(msg: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(msg, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def run_mcp_server() -> int:
    """Run a line-delimited JSON-RPC 2.0 MCP server over stdio."""
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue

        try:
            req = json.loads(line)
        except json.JSONDecodeError as exc:
            _send_jsonrpc(
                {
                    "jsonrpc": "2.0",
                    "id": None,
                    "error": {"code": -32700, "message": f"Parse error: {exc}"},
                }
            )
            continue

        if "id" not in req:
            continue

        req_id = req["id"]
        method = req.get("method", "")
        params = req.get("params") or {}

        if method == "initialize":
            _send_jsonrpc(
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "protocolVersion": params.get("protocolVersion", "2024-11-05"),
                        "capabilities": {"tools": {}},
                        "serverInfo": {"name": "laptop-llm", "version": "1.1.0"},
                    },
                }
            )
        elif method == "ping":
            _send_jsonrpc({"jsonrpc": "2.0", "id": req_id, "result": {}})
        elif method == "tools/list":
            _send_jsonrpc(
                {"jsonrpc": "2.0", "id": req_id, "result": {"tools": _mcp_tools_schema()}}
            )
        elif method == "tools/call":
            tool_name = params.get("name", "")
            tool_args = params.get("arguments") or {}
            try:
                tool_res = _handle_mcp_tool_call(tool_name, tool_args)
            except Exception as exc:  # noqa: BLE001
                tool_res = {
                    "content": [{"type": "text", "text": f"Error: {exc}"}],
                    "isError": True,
                }
            _send_jsonrpc({"jsonrpc": "2.0", "id": req_id, "result": tool_res})
        else:
            _send_jsonrpc(
                {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "error": {"code": -32601, "message": f"Method not found: {method}"},
                }
            )
    return 0


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Run local Ollama and Qwen4 models on the remote Ubuntu laptop over Tailscale SSH."
    )
    parser.add_argument("prompt", nargs="*", help="Prompt text (optional if piped via stdin).")
    parser.add_argument("--fast", action="store_true", help=f"Use {FAST_MODEL} (default).")
    parser.add_argument("--code", action="store_true", help=f"Use {CODE_MODEL} for coding.")
    parser.add_argument(
        "--uncensored",
        "--qwen4",
        action="store_true",
        help=f"Use {UNCENSORED_MODEL_LABEL} via ephemeral llama-server.",
    )
    parser.add_argument("--model", default="", help="Explicit Ollama model tag override.")
    parser.add_argument("--think", action="store_true", help="Enable model thinking mode.")
    parser.add_argument("--max-tokens", type=int, default=0, help="Override max output tokens.")
    parser.add_argument("--status", action="store_true", help="Print server RAM/temp/ps/qwen4 JSON.")
    parser.add_argument(
        "--download-status",
        action="store_true",
        help="Print Qwen4-35B-A3B download progress JSON.",
    )
    parser.add_argument(
        "--chat-json",
        action="store_true",
        help="Read multi-turn chat JSON from stdin and respond.",
    )
    parser.add_argument("--mcp", action="store_true", help="Run as MCP stdio server.")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)

    if args.mcp:
        return run_mcp_server()

    if args.chat_json:
        chat_req = json.loads(sys.stdin.read())
        res = run_chat_json(chat_req)
        if res.get("not_ready"):
            print(_format_not_ready(res["qwen4_status"]), file=sys.stderr)
            return 1
        print(res["response"])
        print(_format_telemetry(res), file=sys.stderr)
        return 0

    if args.download_status:
        print(json.dumps(query_download_status(), ensure_ascii=False, indent=2))
        return 0

    if args.status:
        print(json.dumps(query_status(), ensure_ascii=False, indent=2))
        return 0

    stdin_context = ""
    if not sys.stdin.isatty():
        stdin_context = sys.stdin.read().strip()

    prompt_text = " ".join(args.prompt).strip()
    if not prompt_text and not stdin_context:
        print("Error: provide a prompt argument or pipe text via stdin.", file=sys.stderr)
        return 2

    if not prompt_text:
        prompt_text = stdin_context
        stdin_context = ""

    if args.uncensored:
        max_tokens = args.max_tokens if args.max_tokens > 0 else 768
        res = run_uncensored(
            prompt_text,
            context=stdin_context,
            think=args.think,
            max_tokens=max_tokens,
        )
        if res.get("not_ready"):
            print(_format_not_ready(res["qwen4_status"]), file=sys.stderr)
            return 1
        print(res["response"])
        print(_format_telemetry(res), file=sys.stderr)
        return 0

    if args.model:
        model = args.model
        default_max_tokens = 1024 if ":9b" in model else 512
        temperature = 0.15 if ":9b" in model else 0.2
    elif args.code:
        model = CODE_MODEL
        default_max_tokens = 1024
        temperature = 0.15
    else:
        model = FAST_MODEL
        default_max_tokens = 512
        temperature = 0.2

    max_tokens = args.max_tokens if args.max_tokens > 0 else default_max_tokens

    res = run_generation(
        prompt_text,
        model=model,
        context=stdin_context,
        think=args.think,
        max_tokens=max_tokens,
        temperature=temperature,
    )
    print(res["response"])
    print(_format_telemetry(res), file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
