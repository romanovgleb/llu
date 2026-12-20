#!/usr/bin/env python3
"""Probe Sota v2 gates for Antigravity (Google AI) eligibility and ping, cached for LLU."""
from __future__ import annotations

import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

SOTA_SCRIPTS = Path.home() / ".agents" / "skills" / "network-setup" / "sota-proxy" / "scripts"
SOTA_RUNTIME = Path.home() / ".agents" / "skills" / "network-setup" / "sota-proxy" / "runtime"
LASTGASP_PATH = Path("/var/lib/rog-remote/lastgasp.json")
CACHE_PATH = Path.home() / ".cache" / "llu-mobile" / "sota_agy_nodes.json"
SINGBOX_BIN = shutil.which("sing-box") or "/usr/local/bin/sing-box"
LIVE_PROXY = "http://127.0.0.1:12081"

EXCLUDED_GATES = frozenset({"RU", "BRRUSE", "BRRULV", "BST"})
BLOCKED_GOOGLE_GL = frozenset({"RU", "BY", "CN", "HK", "MO", "IR", "KP", "SY", "CU"})
UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36"


def _atomic_write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    os.replace(tmp, path)


def _probe_via_http_proxy(proxy_url: str, timeout: float = 4.5) -> dict:
    """Zero-auth Google GeoIP + CloudCode RTT probe through an HTTP proxy."""
    op = urllib.request.build_opener(urllib.request.ProxyHandler({"http": proxy_url, "https": proxy_url}))

    ccpa_ms: int | None = None
    ccpa_code = 0
    try:
        # 2 calls: 1st warms TCP/TLS through proxy, 2nd measures steady CloudCode RTT.
        times: list[int] = []
        for _ in range(2):
            t0 = time.monotonic()
            req = urllib.request.Request(
                "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist",
                data=b"{}",
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            try:
                with op.open(req, timeout=timeout) as r:
                    ccpa_code = r.status
            except urllib.error.HTTPError as e:
                ccpa_code = e.code
            times.append(int((time.monotonic() - t0) * 1000))
        ccpa_ms = times[-1]
    except Exception as exc:
        return {"ok": False, "ms": None, "gl": None, "code": 0, "err": type(exc).__name__}

    gl: str | None = None
    try:
        req_yt = urllib.request.Request(
            "https://www.youtube.com/",
            headers={"User-Agent": UA, "Accept-Language": "en-US,en;q=0.9"},
        )
        with op.open(req_yt, timeout=timeout) as r:
            body = r.read(90000).decode("utf-8", "replace")
            m = re.search(r'"GL":"([A-Z]{2})"', body)
            if m:
                gl = m.group(1).upper()
    except Exception:
        pass

    if not gl:
        try:
            req_g = urllib.request.Request(
                "https://www.google.com/",
                headers={"User-Agent": UA, "Accept-Language": "en-US,en;q=0.9"},
            )
            with op.open(req_g, timeout=timeout) as r:
                body = r.read(20000).decode("utf-8", "replace")
                m = re.search(r'<html[^>]+lang="([a-zA-Z]{2})(?:[-_]([a-zA-Z]{2}))?"', body)
                if m:
                    lang = (m.group(2) or m.group(1)).upper()
                    if lang == "RU":
                        gl = "RU"
        except Exception:
            pass

    eligible = (ccpa_code in (200, 401, 403)) and bool(gl) and (gl not in BLOCKED_GOOGLE_GL)
    return {"ok": eligible, "ms": ccpa_ms, "gl": gl, "code": ccpa_code, "err": ""}


def _read_active_meta() -> tuple[str, str]:
    code = ""
    server = ""
    chosen_p = SOTA_RUNTIME / "chosen.json"
    if chosen_p.is_file():
        try:
            c = json.loads(chosen_p.read_text(encoding="utf-8"))
            code = str(c.get("shortname") or "").upper()
        except Exception:
            pass
    if LASTGASP_PATH.is_file():
        try:
            lg = json.loads(LASTGASP_PATH.read_text(encoding="utf-8"))
            node = str(lg.get("node") or "")
            server = node.split(":")[0] if node else ""
        except Exception:
            pass
    return code, server


def run_probe() -> dict:
    sys.path.insert(0, str(SOTA_SCRIPTS))
    import refresh  # type: ignore
    import sota_v2  # type: ignore

    now = int(time.time())
    key = sota_v2._read_secret("sota_access_key", "SOTA_ACCESS_KEY")
    hwid = sota_v2._read_secret("sota_hwid", "SOTA_HWID")

    # 1. Probe live local sota-proxy (:12081) first.
    active_code, active_server = _read_active_meta()
    live_res = _probe_via_http_proxy(LIVE_PROXY, timeout=5.0)
    if not active_code and live_res.get("gl"):
        active_code = str(live_res["gl"])

    # 2. Fetch Sota v2 locations and connect configs (fast timeouts, direct + proxy fallback).
    def _fast_get(path: str, query: dict | None = None, timeout: int = 5) -> object:
        last_exc: Exception | None = None
        attempts = (
            ("https://wifikitten.com", None),
            ("https://lteswag.com", None),
            ("https://meowconnect.com", None),
            ("https://wifikitten.com", LIVE_PROXY),
            ("https://lteswag.com", LIVE_PROXY),
        )
        for host, px in attempts:
            try:
                return sota_v2.get_json(
                    path,
                    key,
                    hwid,
                    query=query,
                    host=host,
                    timeout=timeout,
                    backend="python",
                    proxy_url=px,
                    prefer_proxy=False,
                )
            except Exception as exc:
                last_exc = exc
        raise RuntimeError(f"sota v2 failed: {last_exc}")

    gates_raw = _fast_get("/api/v2/public/connection/list", timeout=5)
    if isinstance(gates_raw, dict) and "response" in gates_raw:
        gates_raw = gates_raw["response"]
    gates = [
        (g["id"], str(g.get("shortname") or "").upper())
        for g in (gates_raw or [])
        if g.get("shortname") and str(g.get("shortname")).upper() not in EXCLUDED_GATES
    ]
    # Deduplicate by shortname preserving order
    seen: set[str] = set()
    uniq_gates: list[tuple[int, str]] = []
    for gid, sn in gates:
        if sn not in seen:
            seen.add(sn)
            uniq_gates.append((gid, sn))

    def fetch_one(item: tuple[int, str]) -> tuple[str, dict | None]:
        gid, sn = item
        try:
            resp = _fast_get("/api/v2/public/connection/connect", query={"gate_id": str(gid)}, timeout=4)
            if isinstance(resp, dict) and "response" in resp:
                resp = resp["response"]
            outs = ((resp.get("configuration") or resp).get("outbounds") or []) if isinstance(resp, dict) else []
            cands = [o for o in outs if o.get("type") in ("vless", "hysteria2", "trojan", "vmess", "shadowsocks")]
            if not cands:
                return sn, None
            vless = [o for o in cands if o.get("type") == "vless"]
            chosen = refresh._clean_outbound(dict(vless[0] if vless else cands[0]))
            chosen["tag"] = f"out-{sn}"
            return sn, chosen
        except Exception:
            return sn, None

    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
        fetched = list(ex.map(fetch_one, uniq_gates))

    inbounds: list[dict] = []
    outbounds: list[dict] = [{"type": "direct", "tag": "direct"}]
    rules: list[dict] = []
    port_map: dict[str, tuple[int, str]] = {}
    base_port = 18420
    for idx, (sn, out) in enumerate(fetched):
        if not out:
            continue
        port = base_port + idx
        in_tag = f"in-{sn}"
        inbounds.append({"type": "http", "tag": in_tag, "listen": "127.0.0.1", "listen_port": port})
        outbounds.append(out)
        rules.append({"inbound": [in_tag], "outbound": out["tag"]})
        port_map[sn] = (port, str(out.get("server") or ""))

    ok_nodes: list[dict] = []
    all_nodes: list[dict] = []
    if port_map:
        sb_cfg = {
            "log": {"level": "error"},
            "inbounds": inbounds,
            "outbounds": outbounds,
            "route": {"rules": rules, "final": "direct"},
        }
        td = tempfile.mkdtemp(prefix="sota-agy-probe-")
        cfg_path = Path(td) / "sb.json"
        cfg_path.write_text(json.dumps(sb_cfg), encoding="utf-8")
        proc = subprocess.Popen(
            [SINGBOX_BIN, "run", "-c", str(cfg_path)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        try:
            time.sleep(1.0)
            if proc.poll() is not None:
                raise RuntimeError(f"sing-box exited early: {proc.stderr.read().decode('utf-8', 'replace')[:200]}")

            def _run_one(item: tuple[str, tuple[int, str]]) -> dict:
                sn, (port, srv) = item
                r = _probe_via_http_proxy(f"http://127.0.0.1:{port}", timeout=4.5)
                return {
                    "code": sn,
                    "ok": bool(r["ok"]),
                    "ms": r["ms"],
                    "gl": r["gl"],
                    "server": srv,
                }

            with concurrent.futures.ThreadPoolExecutor(max_workers=16) as ex:
                all_nodes = list(ex.map(_run_one, port_map.items()))
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except Exception:
                proc.kill()
                proc.wait(timeout=2)
            shutil.rmtree(td, ignore_errors=True)

    # Merge live active node if it passed even if pool gave a different server for same country.
    by_code = {n["code"]: n for n in all_nodes}
    if active_code and live_res.get("ok"):
        cur_entry = by_code.get(active_code)
        if not cur_entry or not cur_entry["ok"] or (
            live_res["ms"] is not None and (cur_entry["ms"] is None or live_res["ms"] < cur_entry["ms"])
        ):
            by_code[active_code] = {
                "code": active_code,
                "ok": True,
                "ms": live_res["ms"],
                "gl": live_res["gl"],
                "server": active_server,
            }

    ok_nodes = [
        {"code": n["code"], "ms": n["ms"], "gl": n["gl"]}
        for n in by_code.values()
        if n.get("ok") and n.get("ms") is not None
    ]
    ok_nodes.sort(key=lambda x: (x["ms"], x["code"]))

    result = {
        "probed_epoch": now,
        "active": {
            "code": active_code or "?",
            "server": active_server,
            "ok": bool(live_res["ok"]),
            "ms": live_res["ms"],
            "gl": live_res["gl"],
        },
        "agy_nodes": ok_nodes,
        "probed_count": len(all_nodes),
        "ok_count": len(ok_nodes),
    }
    _atomic_write_json(CACHE_PATH, result)
    return result


def main() -> int:
    res = run_probe()
    nodes_txt = " ".join(f"{n['code']}({n['ms']}ms)" for n in res["agy_nodes"][:10])
    act = res["active"]
    print(
        f"active={act['code']} ok={act['ok']} gl={act['gl']} ms={act['ms']} | "
        f"agy_ok={res['ok_count']}/{res['probed_count']}: {nodes_txt}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
