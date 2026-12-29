#!/usr/bin/env python3
"""Push compact Antigravity + DeepSeek + host load + Sota AGY snapshot to edge."""
from __future__ import annotations

import json
import os
import re
import sqlite3
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

CACHE_DIR = Path.home() / ".cache" / "llu-mobile"
LAST_GOOD_PATH = CACHE_DIR / "last_good.json"
MAC_SPEND_CACHE = CACHE_DIR / "mac_spend.json"
OPENCODE_USAGE_CACHE = CACHE_DIR / "opencode_usage_cache.json"
ROG_CPU_PREV_PATH = CACHE_DIR / "rog_cpu_prev.json"
SOTA_AGY_CACHE_PATH = CACHE_DIR / "sota_agy_nodes.json"
SOTA_LIVE_CHECK_CACHE = CACHE_DIR / "sota_live_check.json"
SOTA_CHOSEN_PATH = Path.home() / ".agents" / "skills" / "network-setup" / "sota-proxy" / "runtime" / "chosen.json"
LASTGASP_PATH = Path("/var/lib/rog-remote/lastgasp.json")
BLANC_TUN_COUNTRIES = Path("/etc/blanc-tun/countries.json")
ROG_CLASH_API = "http://127.0.0.1:9090"
ANTIGRAVITY_OAUTH_GLOB = ".t3/userdata/providers/antigravity/*/antigravity-acp/antigravity-oauth-token"
T3_STATE_DB = Path.home() / ".t3" / "userdata" / "statev2.sqlite"
T3_ACTIVE_STATUSES = ("queued", "preparing", "starting", "running")
T3_TERMINAL_SUBAGENT_STATUSES = ("completed", "failed", "cancelled", "interrupted", "idle", "stopped")
OPENCODE_DB = Path.home() / ".local" / "share" / "opencode" / "opencode.db"
SECRETS_ENV = Path.home() / ".agents" / "skills" / ".secrets" / ".env"
FEED_ENV = Path.home() / ".config" / "llu-mobile" / "feed.env"
AGY_BRIDGE = Path.home() / ".local" / "bin" / "agy-usage-bridge.py"
STICKY_TTL_S = 600
MAC_SPEND_TTL_S = 300
OPENCODE_CACHE_TTL_S = 300
LIVE_SOTA_CHECK_TTL_S = 600
BLOCKED_GOOGLE_GL = frozenset({"RU", "BY", "CN", "HK", "MO", "IR", "KP", "SY", "CU"})
UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36"


def _load_env_file(path: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    if not path.is_file():
        return out
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        out[k.strip()] = v.strip().strip('"').strip("'")
    return out


def _http_json(method: str, url: str, headers: dict[str, str], body: bytes | None = None, timeout: int = 10) -> tuple[int, dict | None]:
    for attempt in range(2):
        req = urllib.request.Request(url, data=body, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8")
                return resp.status, json.loads(raw) if raw.strip() else {}
        except urllib.error.HTTPError as e:
            return e.code, None
        except Exception:
            if attempt == 0:
                time.sleep(1.0)
                continue
            return 0, None
    return 0, None


def _stat_sig(path: Path) -> list[int] | None:
    try:
        st = path.stat()
        return [st.st_mtime_ns, st.st_size]
    except OSError:
        return None


def _opencode_db_signature(db_path: Path) -> dict[str, object] | None:
    db_sig = _stat_sig(db_path)
    if db_sig is None:
        return None
    return {
        "db_path": str(db_path),
        "db": db_sig,
        "wal": _stat_sig(Path(f"{db_path}-wal")),
    }


def _atomic_write_json(path: Path, payload: dict) -> None:
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{time.time_ns()}.tmp")
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp.write_text(json.dumps(payload), encoding="utf-8")
        os.replace(tmp, path)
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass


def _count_t3_agents() -> tuple[int, int]:
    """Strictly read-only count of active T3 runs + active native subagents (~2 ms, mode=ro)."""
    if not T3_STATE_DB.is_file():
        return 0, 0
    try:
        uri = T3_STATE_DB.resolve().as_uri() + "?mode=ro"
        con = sqlite3.connect(uri, uri=True, timeout=2.0, isolation_level=None)
        try:
            con.execute("PRAGMA query_only=ON")
            con.execute("PRAGMA busy_timeout=1500")
            marks = ",".join("?" for _ in T3_ACTIVE_STATUSES)
            row = con.execute(
                f"SELECT COUNT(DISTINCT r.thread_id) "
                f"FROM orchestration_v2_projection_runs r "
                f"JOIN orchestration_v2_projection_threads t ON t.thread_id = r.thread_id "
                f"WHERE r.status IN ({marks}) "
                f"  AND r.completed_at IS NULL "
                f"  AND t.deleted_at IS NULL "
                f"  AND t.archived_at IS NULL",
                T3_ACTIVE_STATUSES,
            ).fetchone()
            runs_cnt = int(row[0]) if row else 0

            sub_cnt = 0
            try:
                term_marks = ",".join("?" for _ in T3_TERMINAL_SUBAGENT_STATUSES)
                srow = con.execute(
                    f"SELECT COUNT(DISTINCT s.subagent_id) "
                    f"FROM orchestration_v2_projection_subagents s "
                    f"JOIN orchestration_v2_projection_threads t ON t.thread_id = s.thread_id "
                    f"WHERE s.completed_at IS NULL "
                    f"  AND s.status NOT IN ({term_marks}) "
                    f"  AND t.deleted_at IS NULL "
                    f"  AND t.archived_at IS NULL "
                    f"  AND (s.child_thread_id IS NULL OR s.child_thread_id NOT IN ("
                    f"    SELECT r.thread_id FROM orchestration_v2_projection_runs r "
                    f"    WHERE r.status IN ({marks}) AND r.completed_at IS NULL"
                    f"  ))",
                    T3_TERMINAL_SUBAGENT_STATUSES + T3_ACTIVE_STATUSES,
                ).fetchone()
                sub_cnt = int(srow[0]) if srow else 0
            except sqlite3.OperationalError:
                sub_cnt = 0

            return runs_cnt, sub_cnt
        finally:
            con.close()
    except Exception:
        return 0, 0


def _count_external_agents() -> int:
    """Count live non-T3 headless agent workers (ACP/CLI) via /proc (~15 ms, no subprocess)."""
    procs: dict[int, tuple[int, list[str]]] = {}
    my_uid = os.getuid()
    my_pid = os.getpid()
    try:
        entries = os.listdir("/proc")
    except OSError:
        return 0

    for pid_s in entries:
        if not pid_s.isdigit():
            continue
        pid = int(pid_s)
        if pid == my_pid:
            continue
        pdir = f"/proc/{pid}"
        try:
            if os.stat(pdir).st_uid != my_uid:
                continue
            raw_cmd = Path(f"{pdir}/cmdline").read_bytes()
            if not raw_cmd:
                continue
            stat_txt = Path(f"{pdir}/stat").read_text(encoding="utf-8", errors="ignore")
            rest = stat_txt.rsplit(")", 1)[1].split()
            if rest[0] == "Z":
                continue
            ppid = int(rest[1])
            argv = [a.decode("utf-8", "ignore") for a in raw_cmd.split(b"\x00") if a]
            if argv:
                procs[pid] = (ppid, argv)
        except OSError:
            continue

    t3_pids: set[int] = set()
    excluded_parents: set[int] = {my_pid}
    for pid, (_, argv) in procs.items():
        base = os.path.basename(argv[0])
        if base == "t3" or "T3 Code" in argv[0]:
            t3_pids.add(pid)
        elif any("agy-usage-bridge" in a or "llu-mobile-push" in a for a in argv):
            excluded_parents.add(pid)

    ext = 0
    for pid, (ppid, argv) in procs.items():
        if ppid in t3_pids or ppid in excluded_parents:
            continue
        base = os.path.basename(argv[0])
        parent_argv = procs.get(ppid, (0, []))[1]
        parent_base = os.path.basename(parent_argv[0]) if parent_argv else ""
        args = argv[1:]

        if base in ("agy", "agy.real"):
            # Skip shell/wrapper parent+child double count; skip usage/version/help/login commands.
            if parent_base in ("agy", "agy.real"):
                continue
            if ("acp" in args[:2] or "-p" in args or "--print" in args) and "--version" not in args:
                ext += 1
        elif base == "opencode":
            if "run" in args[:2]:
                ext += 1
        elif base == "codex" or (base == "node" and any(a.endswith("/codex.js") or a.endswith("/codex") for a in args[:2])):
            if "exec" in args[:3]:
                ext += 1
        elif base == "claude" or (base == "node" and any("claude-code" in a for a in args[:2])):
            if any(flag in args for flag in ("-p", "--print", "--input-format")) and "--version" not in args:
                ext += 1

    return ext


def _count_rog_agents() -> int:
    """Combined count: active T3 threads + active T3 native subagents + external headless workers."""
    runs_cnt, sub_cnt = _count_t3_agents()
    return runs_cnt + sub_cnt + _count_external_agents()


def _read_rog_host_stats(now: float) -> dict:
    """Zero-sleep <1 ms ROG CPU% (delta across 60s ticks) + RAM% from /proc."""
    cpu_pct = 0
    try:
        parts = [int(x) for x in Path("/proc/stat").read_text(encoding="utf-8").splitlines()[0].split()[1:]]
        idle = parts[3] + (parts[4] if len(parts) > 4 else 0)
        total = sum(parts)
        prev = None
        if ROG_CPU_PREV_PATH.is_file():
            try:
                prev = json.loads(ROG_CPU_PREV_PATH.read_text(encoding="utf-8"))
            except Exception:
                prev = None
        if prev and isinstance(prev, dict) and total > int(prev.get("total", 0)):
            dt = total - int(prev["total"])
            di = idle - int(prev["idle"])
            cpu_pct = max(0, min(100, int(round(100.0 * (1.0 - di / dt)))))
        else:
            # First tick fallback: load1 / nproc
            load1 = os.getloadavg()[0]
            ncpu = os.cpu_count() or 1
            cpu_pct = max(0, min(100, int(round(100.0 * load1 / ncpu))))
        _atomic_write_json(ROG_CPU_PREV_PATH, {"idle": idle, "total": total, "ts": int(now)})
    except Exception:
        pass

    ram_pct = 0
    try:
        mi: dict[str, int] = {}
        for line in Path("/proc/meminfo").read_text(encoding="utf-8").splitlines():
            if ":" in line:
                k, v = line.split(":", 1)
                tok = v.strip().split()
                if tok and tok[0].isdigit():
                    mi[k] = int(tok[0])
        tot = mi.get("MemTotal", 0)
        avail = mi.get("MemAvailable", 0)
        if tot > 0:
            ram_pct = max(0, min(100, int(round(100.0 * (1.0 - avail / tot)))))
    except Exception:
        pass

    return {"cpu": cpu_pct, "ram": ram_pct, "agents": _count_rog_agents(), "ts": int(now)}


def _fetch_edge_hosts(feed_url: str, write_tok: str) -> dict:
    """Read host pings (corp, mac) stored on edge via /llu-api/hosts."""
    base = feed_url.rsplit("/", 1)[0]
    hosts_url = f"{base}/hosts"
    status, data = _http_json(
        "GET",
        hosts_url,
        headers={"Authorization": f"Bearer {write_tok}", "User-Agent": "llu-mobile-push/1.0"},
        timeout=5,
    )
    if status == 200 and isinstance(data, dict):
        return data
    return {}


def _load_antigravity_access_token() -> str:
    for p in sorted(Path.home().glob(ANTIGRAVITY_OAUTH_GLOB)):
        try:
            d = json.loads(p.read_text(encoding="utf-8"))
            tok = ((d.get("token") or {}) if isinstance(d, dict) else {}).get("access_token")
            if isinstance(tok, str) and tok.strip():
                return tok.strip()
        except Exception:
            continue
    return ""


def _quick_live_sota_check(server: str, now: float) -> dict | None:
    """Lightweight single-node Antigravity eligibility check on :12081 when active node changes."""
    if SOTA_LIVE_CHECK_CACHE.is_file():
        try:
            c = json.loads(SOTA_LIVE_CHECK_CACHE.read_text(encoding="utf-8"))
            if c.get("server") == server and 0 <= (now - float(c.get("ts") or 0)) < LIVE_SOTA_CHECK_TTL_S:
                return c
        except Exception:
            pass
    try:
        op = urllib.request.build_opener(
            urllib.request.ProxyHandler({"http": "http://127.0.0.1:12081", "https": "http://127.0.0.1:12081"})
        )
        # Prefer real Antigravity fetchConfig check (avoids YouTube GL=RU false negatives on Sota AT)
        tok = _load_antigravity_access_token()
        if tok:
            req_ag = urllib.request.Request(
                "https://aicode.googleapis.com/v1alpha:fetchConfig",
                headers={
                    "Authorization": f"Bearer {tok}",
                    "User-Agent": "antigravity/cli/1.5.30 (aidev_client; os_type=linux; arch=amd64)",
                },
            )
            t0 = time.monotonic()
            try:
                with op.open(req_ag, timeout=6) as r:
                    ms = int((time.monotonic() - t0) * 1000)
                    if r.status == 200:
                        res = {"server": server, "gl": "OK", "ok": True, "ms": ms, "ts": int(now)}
                        _atomic_write_json(SOTA_LIVE_CHECK_CACHE, res)
                        return res
            except urllib.error.HTTPError as e:
                if e.code == 403:
                    res = {"server": server, "gl": "RU", "ok": False, "ms": None, "ts": int(now)}
                    _atomic_write_json(SOTA_LIVE_CHECK_CACHE, res)
                    return res
                # 401 (expired token) falls through to YouTube GL fallback

        req = urllib.request.Request(
            "https://www.youtube.com/",
            headers={"User-Agent": UA, "Accept-Language": "en-US,en;q=0.9"},
        )
        with op.open(req, timeout=4) as r:
            body = r.read(90000).decode("utf-8", "replace")
            m = re.search(r'"GL":"([A-Z]{2})"', body)
            gl = m.group(1).upper() if m else None
        res = {
            "server": server,
            "gl": gl,
            "ok": bool(gl) and (gl not in BLOCKED_GOOGLE_GL),
            "ts": int(now),
        }
        _atomic_write_json(SOTA_LIVE_CHECK_CACHE, res)
        return res
    except Exception:
        return None


def _read_rog_clash_active() -> tuple[str, str, str]:
    """Read live active exit from ROG sing-box TUN Clash API (:9090). Returns (code, provider, key)."""
    try:
        with urllib.request.urlopen(f"{ROG_CLASH_API}/proxies/proxy", timeout=1.5) as r:
            st = json.loads(r.read().decode("utf-8"))
        now_tag = str(st.get("now") or "").strip()
        if not now_tag:
            return "", "", ""
        if now_tag == "direct":
            return "OFF", "off", "direct"
        if now_tag == "AUTO":
            try:
                with urllib.request.urlopen(f"{ROG_CLASH_API}/proxies/AUTO", timeout=1.5) as r2:
                    now_tag = str(json.loads(r2.read().decode("utf-8")).get("now") or now_tag)
            except Exception:
                pass
        if now_tag.startswith("SOTA-"):
            code = now_tag[5:].upper()
            return code, "sota", f"sota:{code}"
        if now_tag.startswith("BLANC-"):
            code = now_tag[6:].upper()
            return code, "blanc", f"blanc:{code}"
        return now_tag.upper(), "blanc", f"blanc:{now_tag.upper()}"
    except Exception:
        return "", "", ""


def _read_sota_status(now: float) -> dict:
    """Zero-cost read of ROG active VPN node + passive exit_caps cache (0 Sota API calls)."""
    active_code, active_provider, active_server = _read_rog_clash_active()

    if not active_code and SOTA_CHOSEN_PATH.is_file():
        try:
            c = json.loads(SOTA_CHOSEN_PATH.read_text(encoding="utf-8"))
            active_code = str(c.get("shortname") or "").upper()
            active_provider = "sota"
        except Exception:
            pass
    if not active_server and LASTGASP_PATH.is_file():
        try:
            lg = json.loads(LASTGASP_PATH.read_text(encoding="utf-8"))
            node = str(lg.get("node") or "")
            active_server = node.split(":")[0] if node else ""
        except Exception:
            pass

    exit_caps: dict[str, dict] = {}
    try:
        import sys as _sys

        _net_scripts = str(Path.home() / ".agents" / "skills" / "network-setup" / "scripts")
        if _net_scripts not in _sys.path:
            _sys.path.insert(0, _net_scripts)
        import vpn_exit_probe  # type: ignore

        exit_caps = vpn_exit_probe.load_cache()
        if active_provider in ("sota", "blanc") and active_code and active_code != "OFF":
            _, _, active_key = vpn_exit_probe.normalize_exit_key(active_provider, active_code)
            cur = exit_caps.get(active_key)
            stale = (
                not isinstance(cur, dict)
                or cur.get("host") == "seed"
                or (now - float(cur.get("ts") or 0)) >= 1800
            )
            if stale:
                updated = vpn_exit_probe.probe_active_exit(
                    provider=active_provider,
                    code=active_code,
                    http_proxy="http://127.0.0.1:12081",
                    socks_proxy="socks5://127.0.0.1:12080",
                )
                if updated:
                    exit_caps = vpn_exit_probe.load_cache()
    except Exception:
        exit_caps = {}

    cached: dict = {}
    if SOTA_AGY_CACHE_PATH.is_file():
        try:
            cached = json.loads(SOTA_AGY_CACHE_PATH.read_text(encoding="utf-8"))
        except Exception:
            cached = {}

    cached_provider = str(cached.get("provider") or "sota").lower()
    same_provider = (not active_provider) or (cached_provider == active_provider)
    act_cached = (cached.get("active") if isinstance(cached.get("active"), dict) else {}) if same_provider else {}
    agy_nodes = (cached.get("agy_nodes") if isinstance(cached.get("agy_nodes"), list) else []) if same_provider else []
    probed_epoch = int(cached.get("probed_epoch") or 0) if same_provider else 0

    active_ok = act_cached.get("ok")
    active_ms = act_cached.get("ms")
    active_gl = act_cached.get("gl")

    if active_provider in ("sota", "blanc") and active_code and active_code != "OFF":
        cap_rec = exit_caps.get(f"{active_provider}:{active_code}")
        if isinstance(cap_rec, dict) and cap_rec.get("agy") is not None:
            active_ok = bool(cap_rec.get("agy"))
            active_ms = cap_rec.get("agy_ms")
            active_gl = cap_rec.get("yt_gl") or ("OK" if active_ok else "RU")
            probed_epoch = max(probed_epoch, int(cap_rec.get("ts") or 0))

    # Fallback live check if exit_caps didn't have AGY status for active node
    cached_srv = str(act_cached.get("server") or "")
    if active_code == "OFF":
        active_ok = False
        active_gl = "OFF"
        active_ms = None
    elif active_server and (active_ok is None or (not exit_caps and active_server != cached_srv)):
        q = _quick_live_sota_check(active_server, now)
        if q is not None:
            active_ok = q.get("ok")
            active_gl = q.get("gl")
            active_ms = q.get("ms")

    if not active_code and active_gl:
        active_code = str(active_gl)
    if not active_code and act_cached.get("code"):
        active_code = str(act_cached["code"])

    # Prefer verified exit_caps for agy_nodes list (fixes empty pills when provider=sota)
    target_prov = active_provider if active_provider in ("sota", "blanc") else "sota"
    cap_agy = [
        {"code": str(r["code"]), "ms": int(r.get("agy_ms") or 500), "ts": int(r.get("ts") or 0)}
        for r in exit_caps.values()
        if isinstance(r, dict)
        and str(r.get("provider") or "").lower() == target_prov
        and r.get("agy") is True
        and r.get("code")
    ]
    if cap_agy:
        cap_agy.sort(key=lambda x: (x["ms"], x["code"]))
        compact_nodes = [{"code": x["code"], "ms": x["ms"]} for x in cap_agy[:8]]
        probed_epoch = max(probed_epoch, max((x["ts"] for x in cap_agy), default=0))
    else:
        compact_nodes = [
            {"code": str(n["code"]), "ms": int(n["ms"])}
            for n in agy_nodes[:8]
            if isinstance(n, dict) and n.get("code") and n.get("ms") is not None
        ]

    return {
        "active": active_code or "?",
        "active_ok": bool(active_ok) if active_ok is not None else None,
        "active_ms": int(active_ms) if isinstance(active_ms, (int, float)) else None,
        "active_gl": active_gl or "",
        "server": active_server,
        "agy_nodes": compact_nodes,
        "probed_epoch": probed_epoch,
        "exit_caps": exit_caps,
    }


def _query_local_opencode_spend(db_path: Path, cache_path: Path | None = None) -> tuple[float, float]:
    if not db_path.is_file():
        return 0.0, 0.0
    sig = _opencode_db_signature(db_path)
    if sig is None:
        return 0.0, 0.0
    now = time.time()
    cpath = OPENCODE_USAGE_CACHE if cache_path is None else cache_path
    if cpath.is_file():
        try:
            c = json.loads(cpath.read_text(encoding="utf-8"))
            if (
                isinstance(c, dict)
                and c.get("sig") == sig
                and 0 <= (now - float(c.get("ts") or 0.0)) < OPENCODE_CACHE_TTL_S
            ):
                return float(c.get("d1") or 0.0), float(c.get("d7") or 0.0)
        except Exception:
            pass

    now_ms = int(now * 1000)
    try:
        uri_path = urllib.parse.quote(str(db_path.resolve()), safe="/")
        con = sqlite3.connect(f"file:{uri_path}?mode=ro", uri=True, timeout=3)
        try:
            row = con.execute(
                "SELECT "
                "  SUM(CASE WHEN time_created >= ? THEN CAST(json_extract(data, '$.cost') AS REAL) ELSE 0 END), "
                "  SUM(CAST(json_extract(data, '$.cost') AS REAL)) "
                "FROM message "
                "WHERE time_created >= ? AND json_extract(data, '$.providerID') = 'deepseek'",
                (now_ms - 86400 * 1000, now_ms - 7 * 86400 * 1000),
            ).fetchone() or (0.0, 0.0)
            d1, d7 = float(row[0] or 0.0), float(row[1] or 0.0)
        finally:
            con.close()
    except Exception:
        return 0.0, 0.0

    _atomic_write_json(cpath, {"ts": now, "sig": sig, "d1": d1, "d7": d7})
    return d1, d7


MAC_SSH_CMD = ["ssh", "-o", "ConnectTimeout=2", "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes", "mac"]


def _query_mac_opencode_spend() -> tuple[float, float]:
    now = time.time()
    cached = (0.0, 0.0)
    if MAC_SPEND_CACHE.is_file():
        try:
            c = json.loads(MAC_SPEND_CACHE.read_text(encoding="utf-8"))
            cached = (float(c.get("d1") or 0.0), float(c.get("d7") or 0.0))
            if now - float(c.get("ts") or 0.0) < MAC_SPEND_TTL_S:
                return cached
        except Exception:
            pass
    remote_py = (
        "import json,os,sqlite3,time\n"
        "p=os.path.expanduser('~/.local/share/opencode/opencode.db')\n"
        "now=int(time.time()*1000)\n"
        "r=(0,0)\n"
        "if os.path.isfile(p):\n"
        "  con=sqlite3.connect(f'file:{p}?mode=ro',uri=True,timeout=3)\n"
        "  r=con.execute(\"SELECT SUM(CASE WHEN time_created>=? THEN CAST(json_extract(data,'$.cost') AS REAL) ELSE 0 END),"
        "SUM(CAST(json_extract(data,'$.cost') AS REAL)) FROM message WHERE time_created>=? AND json_extract(data,'$.providerID')='deepseek'\","
        "(now-86400000,now-604800000)).fetchone() or (0,0)\n"
        "  con.close()\n"
        "print(json.dumps({'d1':float(r[0] or 0),'d7':float(r[1] or 0)}))\n"
    )
    try:
        res = subprocess.run(
            MAC_SSH_CMD + ["python3 -"],
            input=remote_py,
            text=True,
            capture_output=True,
            timeout=6,
            check=True,
        )
        d = json.loads(res.stdout.strip())
        d1, d7 = float(d.get("d1") or 0.0), float(d.get("d7") or 0.0)
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        MAC_SPEND_CACHE.write_text(json.dumps({"ts": now, "d1": d1, "d7": d7}), encoding="utf-8")
        return d1, d7
    except Exception:
        return cached


def fetch_agy() -> dict:
    if not AGY_BRIDGE.is_file():
        return {"ok": False, "error": "no bridge"}
    try:
        res = subprocess.run(
            ["python3", str(AGY_BRIDGE), "--json"],
            text=True,
            capture_output=True,
            timeout=20,
            check=True,
        )
        payload = json.loads(res.stdout)
    except Exception as e:
        return {"ok": False, "error": f"agy err: {type(e).__name__}"}

    groups = ((payload.get("command") or {}).get("data") or {}).get("groups") or []
    out: dict[str, object] = {"ok": False, "error": ""}
    mapping = {
        "gemini-5h": "gem_5h",
        "gemini-weekly": "gem_wk",
        "3p-5h": "tp_5h",
        "3p-weekly": "tp_wk",
    }
    found = 0
    for g in groups:
        for b in g.get("buckets") or []:
            key = mapping.get(b.get("id", ""))
            if not key:
                continue
            rf = b.get("remaining_fraction")
            if rf is None:
                continue
            rem = max(0.0, min(100.0, float(rf) * 100.0))
            out[key] = {
                "rem": round(rem, 1),
                "reset_at": str(b.get("reset_time") or ""),
            }
            found += 1
    if found > 0:
        out["ok"] = True
    else:
        out["error"] = "no buckets"
    return out


def fetch_deepseek(api_key: str) -> dict:
    if not api_key:
        return {"ok": False, "error": "no api key"}
    status, data = _http_json(
        "GET",
        "https://api.deepseek.com/user/balance",
        headers={"Authorization": f"Bearer {api_key}", "User-Agent": "llu-mobile/1.0"},
    )
    if status != 200 or not isinstance(data, dict):
        return {"ok": False, "error": f"http {status}"}
    infos = data.get("balance_infos") or []
    pick = next((i for i in infos if i.get("currency") == "USD"), None) or (infos[0] if infos else None)
    if not pick:
        return {"ok": False, "error": "no balance"}
    total = float(pick.get("total_balance") or 0.0)
    l1, l7 = _query_local_opencode_spend(OPENCODE_DB)
    m1, m7 = _query_mac_opencode_spend()
    t1, t7 = l1 + m1, l7 + m7
    return {
        "ok": True,
        "balance": f"${total:.2f}",
        "spend_24h": f"${t1:.2f}",
        "spend_7d": f"${t7:.2f}",
        "error": "",
    }


def main() -> int:
    secrets = _load_env_file(SECRETS_ENV)
    feed = _load_env_file(FEED_ENV)
    url = feed.get("LLU_FEED_URL") or os.environ.get("LLU_FEED_URL", "")
    write_tok = feed.get("LLU_FEED_WRITE_TOKEN") or os.environ.get("LLU_FEED_WRITE_TOKEN", "")
    ds_key = secrets.get("DEEPSEEK_API_KEY") or os.environ.get("DEEPSEEK_API_KEY", "")
    if not url or not write_tok:
        raise SystemExit("Missing LLU_FEED_URL / LLU_FEED_WRITE_TOKEN")

    now = time.time()
    prev: dict = {}
    if LAST_GOOD_PATH.is_file():
        try:
            prev = json.loads(LAST_GOOD_PATH.read_text(encoding="utf-8"))
        except Exception:
            prev = {}

    agy = fetch_agy()
    if agy.get("ok"):
        agy["ok_epoch"] = int(now)
    elif prev.get("agy", {}).get("ok") and now - float(prev["agy"].get("ok_epoch") or 0) < STICKY_TTL_S:
        agy = prev["agy"]

    ds = fetch_deepseek(ds_key)
    if ds.get("ok"):
        ds["ok_epoch"] = int(now)
    elif prev.get("deepseek", {}).get("ok") and now - float(prev["deepseek"].get("ok_epoch") or 0) < STICKY_TTL_S:
        ds = prev["deepseek"]

    rog_stats = _read_rog_host_stats(now)
    edge_hosts = _fetch_edge_hosts(url, write_tok)
    prev_hosts = prev.get("hosts") if isinstance(prev.get("hosts"), dict) else {}
    hosts: dict[str, dict] = {"rog": rog_stats}
    for name in ("mac", "corp"):
        rec = edge_hosts.get(name)
        if isinstance(rec, dict) and "cpu" in rec and "ram" in rec:
            entry = {
                "cpu": int(rec["cpu"]),
                "ram": int(rec["ram"]),
                "ts": int(rec.get("rx_epoch") or rec.get("ts") or 0),
            }
            if isinstance(rec.get("agents"), (int, float)):
                entry["agents"] = max(0, int(rec["agents"]))
            hosts[name] = entry
        elif isinstance(prev_hosts.get(name), dict):
            hosts[name] = prev_hosts[name]

    sota = _read_sota_status(now)

    snap = {
        "fetched_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        "fetched_epoch": int(now),
        "source": "rog",
        "agy": agy,
        "deepseek": ds,
        "hosts": hosts,
        "sota": sota,
    }
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    if agy.get("ok") or ds.get("ok"):
        _atomic_write_json(LAST_GOOD_PATH, snap)

    body = json.dumps(snap, separators=(",", ":")).encode("utf-8")
    status, _ = _http_json(
        "PUT",
        url,
        headers={
            "Authorization": f"Bearer {write_tok}",
            "Content-Type": "application/json",
            "User-Agent": "llu-mobile-push/1.0",
        },
        body=body,
        timeout=10,
    )
    if status != 200:
        raise SystemExit(f"push failed: HTTP {status}")
    print(
        f"pushed ok: agy={agy.get('ok')} ds={ds.get('ok')} bal={ds.get('balance', '?')} "
        f"rog={rog_stats['cpu']}/{rog_stats['ram']} ag={rog_stats.get('agents', 0)} sota={sota['active']}({sota['active_ok']})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
