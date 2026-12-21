#!/usr/bin/env python3
"""Probe VPN exits for Antigravity (Google AI) eligibility and ping, cached for LLU.

Default provider is Blanc (open VLESS subscription, zero Sota API calls).
If --provider sota is explicitly requested, runs strictly sequentially over a
small curated list (max 3 gates) using official libninelives/rate-limited sota_v2,
never parallel bursts or simultaneous multi-country tunnels.
"""
from __future__ import annotations

import argparse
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

NET_SCRIPTS = Path.home() / ".agents" / "skills" / "network-setup" / "scripts"
SOTA_SCRIPTS = Path.home() / ".agents" / "skills" / "network-setup" / "sota-proxy" / "scripts"
CACHE_PATH = Path.home() / ".cache" / "llu-mobile" / "sota_agy_nodes.json"
SINGBOX_BIN = shutil.which("sing-box") or "/usr/local/bin/sing-box"
LIVE_PROXY = "http://127.0.0.1:12081"
CLASH_API = "http://127.0.0.1:9090"

CURATED_SOTA_GATES = ("FI", "AT", "UK")
DEFAULT_BLANC_GATES = ("SK", "UK", "IE", "IT", "PT", "GR", "US", "US-MIA", "US-HOU", "CA")
BLOCKED_GOOGLE_GL = frozenset({"RU", "BY", "CN", "HK", "MO", "IR", "KP", "SY", "CU"})
UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36"


def _atomic_write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    os.replace(tmp, path)


def _probe_via_http_proxy(proxy_url: str, timeout: float = 5.0) -> dict:
    """Zero-auth Google GeoIP + CloudCode RTT probe through an HTTP proxy."""
    op = urllib.request.build_opener(urllib.request.ProxyHandler({"http": proxy_url, "https": proxy_url}))

    ccpa_ms: int | None = None
    ccpa_code = 0
    try:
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

    eligible = (ccpa_code in (200, 401, 403)) and bool(gl) and (gl not in BLOCKED_GOOGLE_GL)
    return {"ok": eligible, "ms": ccpa_ms, "gl": gl, "code": ccpa_code, "err": ""}


def _read_active_meta() -> tuple[str, str]:
    try:
        st = json.loads(urllib.request.urlopen(f"{CLASH_API}/proxies/proxy", timeout=1.5).read())
        now = str(st.get("now") or "")
        if now == "AUTO":
            ast = json.loads(urllib.request.urlopen(f"{CLASH_API}/proxies/AUTO", timeout=1.5).read())
            now = str(ast.get("now") or now)
        return now.upper(), "blanc-tun"
    except Exception:
        return "", ""


def _probe_outbounds_sequential(items: list[tuple[str, dict]]) -> list[dict]:
    """Probe each outbound strictly one at a time (zero parallel multi-country bursts)."""
    results: list[dict] = []
    port = 18421
    for code, ob in items:
        ob_copy = dict(ob)
        ob_copy["tag"] = "out-probe"
        sb_cfg = {
            "log": {"level": "error"},
            "inbounds": [{"type": "http", "tag": "in-probe", "listen": "127.0.0.1", "listen_port": port}],
            "outbounds": [ob_copy, {"type": "direct", "tag": "direct"}],
            "route": {"rules": [{"inbound": ["in-probe"], "outbound": "out-probe"}], "final": "direct"},
        }
        td = tempfile.mkdtemp(prefix="vpn-agy-probe-")
        cfg_path = Path(td) / "sb.json"
        cfg_path.write_text(json.dumps(sb_cfg), encoding="utf-8")
        proc = subprocess.Popen([SINGBOX_BIN, "run", "-c", str(cfg_path)], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        try:
            time.sleep(0.6)
            if proc.poll() is not None:
                results.append({"code": code, "ok": False, "ms": None, "gl": None, "server": str(ob.get("server") or "")})
                continue
            r = _probe_via_http_proxy(f"http://127.0.0.1:{port}", timeout=5.0)
            results.append({
                "code": code,
                "ok": bool(r["ok"]),
                "ms": r["ms"],
                "gl": r["gl"],
                "server": str(ob.get("server") or ""),
            })
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=2)
            except Exception:
                proc.kill()
                proc.wait(timeout=2)
            shutil.rmtree(td, ignore_errors=True)
    return results


def _collect_blanc_items(codes: tuple[str, ...]) -> list[tuple[str, dict]]:
    sys.path.insert(0, str(NET_SCRIPTS))
    import blanc_common  # type: ignore

    obs, metas = blanc_common.build_blanc_outbounds(fetch=False)
    by_tag = {m["tag"]: ob for m, ob in zip(metas, obs)}
    wanted = [c.upper() for c in codes if c.upper() in by_tag]
    if not wanted:
        wanted = [m["tag"] for m in metas[:10]]
    return [(tag, by_tag[tag]) for tag in wanted]


def _collect_sota_items_polite(codes: tuple[str, ...]) -> list[tuple[str, dict]]:
    """Strictly sequential, capped at 3 gates, using auto backend (libninelives first)."""
    sys.path.insert(0, str(SOTA_SCRIPTS))
    import refresh  # type: ignore
    import sota_v2  # type: ignore

    key = sota_v2._read_secret("sota_access_key", "SOTA_ACCESS_KEY")
    hwid = sota_v2._read_secret("sota_hwid", "SOTA_HWID")
    locs = sota_v2.list_locations(key, hwid, backend="auto")
    by_short = {str(g.get("shortname") or "").upper(): int(g["id"]) for g in locs if g.get("id") is not None}

    items: list[tuple[str, dict]] = []
    for code in [c.upper() for c in codes][:3]:
        gid = by_short.get(code)
        if gid is None:
            continue
        payload = sota_v2.fetch_connect(key, hwid, gid, backend="auto")
        outs = (payload.get("configuration") or {}).get("outbounds") or []
        vless = [o for o in outs if o.get("type") == "vless"]
        cands = vless or [o for o in outs if o.get("type") in ("hysteria2", "trojan")]
        if cands:
            items.append((code, refresh._clean_outbound(dict(cands[0]))))
    return items


def run_probe(*, provider: str = "blanc", codes: tuple[str, ...] | None = None) -> dict:
    now = int(time.time())
    active_code, active_server = _read_active_meta()
    live_res = _probe_via_http_proxy(LIVE_PROXY, timeout=5.0)
    if not active_code and live_res.get("gl"):
        active_code = str(live_res["gl"])

    if provider == "sota":
        items = _collect_sota_items_polite(codes or CURATED_SOTA_GATES)
    else:
        items = _collect_blanc_items(codes or DEFAULT_BLANC_GATES)

    all_nodes = _probe_outbounds_sequential(items)
    by_code = {n["code"]: n for n in all_nodes}
    if active_code and live_res.get("ok"):
        cur = by_code.get(active_code)
        if not cur or not cur["ok"] or (
            live_res["ms"] is not None and (cur["ms"] is None or live_res["ms"] < cur["ms"])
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
        "provider": provider,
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
    ap = argparse.ArgumentParser(description="Sequential AGY node probe (Blanc default, zero Sota bursts)")
    ap.add_argument("--provider", choices=["blanc", "sota"], default="blanc")
    ap.add_argument("--codes", default="", help="Optional comma-separated country codes")
    args = ap.parse_args()
    codes = tuple(c.strip().upper() for c in args.codes.split(",") if c.strip()) or None
    res = run_probe(provider=args.provider, codes=codes)
    nodes_txt = " ".join(f"{n['code']}({n['ms']}ms)" for n in res["agy_nodes"][:10])
    act = res["active"]
    print(
        f"[{res['provider']}] active={act['code']} ok={act['ok']} gl={act['gl']} ms={act['ms']} | "
        f"agy_ok={res['ok_count']}/{res['probed_count']}: {nodes_txt}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
