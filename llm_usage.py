#!/usr/bin/env python3
"""Live LLM quota TUI — Codex / Cursor / GLM / Kimi Coding / DeepSeek / Groq STT."""

from __future__ import annotations

import argparse
import base64
import getpass
import hashlib
import json
import os
import platform
import re
import shutil
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, field
from tempfile import NamedTemporaryFile
from datetime import datetime, timedelta, timezone
from pathlib import Path

from rich.console import Console, Group
from rich.live import Live
from rich.style import Style
from rich.text import Text

SECRETS = Path(os.environ.get("SKILLS_ROOT", Path.home() / ".agents" / "skills")) / ".secrets"
CURSOR_DB = (
    Path.home()
    / "Library/Application Support/Cursor/User/globalStorage/state.vscdb"
)
CURSOR_API = "https://api2.cursor.sh"
CODEX_AUTH = Path.home() / ".codex" / "auth.json"
CODEX_USAGE_API = "https://chatgpt.com/backend-api/wham/usage"
CODEX_RESET_CREDITS_API = (
    "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits"
)
# ChatGPT OAuth client id embedded in the Codex CLI binary.
CODEX_OAUTH_CLIENT_ID = "app_EMoamEEZ73f0CkXaXp7hrann"
CODEX_OAUTH_TOKEN_URL = "https://auth.openai.com/oauth/token"
# GLM Coding Plan reset cards (ZCode desktop inventory; same cards as z.ai Manage).
# Status is GET-only here. Redeem is POST …/use with
# {"idempotency_key": "<≤64 chars>", "reset_type": "FIVE_HOUR"|"WEEK"} —
# weekly also clears 5h without spending a 5h card. Never call /use from llu.
ZCODE_CREDENTIALS = Path.home() / ".zcode" / "v2" / "credentials.json"
ZCODE_RESET_STATUS_API = "https://zcode.z.ai/api/v1/coding-plan/reset/status"
# Sota often blackholes zcode.z.ai on Mac; jump via Tailscale hosts that reach it.
ZCODE_JUMP_HOSTS = tuple(
    h.strip()
    for h in os.environ.get("LLU_ZCODE_JUMP", "rog,edge").split(",")
    if h.strip()
)
# Cloudflare (api2.cursor.sh) bans Python-urllib's default User-Agent (error 1010).
# Mirror a normal desktop browser so Dashboard RPCs work.
CURSOR_HTTP_HEADERS = {
    "User-Agent": (
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        "AppleWebKit/537.36 (KHTML, like Gecko) "
        "Chrome/128.0.0.0 Safari/537.36"
    ),
    "Origin": "https://cursor.com",
    "Referer": "https://cursor.com/settings",
    "Accept": "application/json",
}
# ChatGPT account plan + entitlement expiry (Codex subscription renewal date).
CODEX_ACCOUNTS_API = "https://chatgpt.com/backend-api/accounts/check/v4-2023-04-27"
# z.ai Coding Plan subscription (GLM), business token as plain Authorization.
ZAI_SUBSCRIPTION_API = "https://api.z.ai/api/biz/subscription/list"
# Antigravity (Google Cloud Code Assist) consumer quota APIs.
ANTIGRAVITY_API_BASE = "https://daily-cloudcode-pa.googleapis.com/v1internal"
ANTIGRAVITY_FALLBACK_VER = "1.5.30"
ANTIGRAVITY_KEYCHAIN_SERVICE = "gemini"
ANTIGRAVITY_KEYCHAIN_ACCOUNT = "antigravity"
TIMEOUT_S = 15
# Groq Whisper free tier (https://console.groq.com/docs/rate-limits)
GROQ_STT_USAGE = Path.home() / ".cache" / "llm-finance" / "groq_stt_usage.json"
ZAI_WEB_TOKEN_CACHE = Path.home() / ".cache" / "llm-finance" / "zai_web_token"
ZAI_BUSINESS_LOGIN = "https://api.z.ai/api/auth/z/login"
GROQ_FREE_ASH = 7200  # audio seconds per hour
GROQ_FREE_ASD = 28800  # audio seconds per day
GROQ_FREE_RPD = 2000
GROQ_FREE_RPM = 20
GROQ_FREE_UPLOAD_MB = 25
# Widget is 64×7. Columns must sum to 64 or the Cursor bar wraps and
# looks longer than the empty grey bars.
NAME_W = 10
LINE_W = 28
VAL_W = 7
DETAIL_W = 14
# name + sp + bar + 2 + value + 2 + detail = 64
ROW_W = NAME_W + 1 + LINE_W + 2 + VAL_W + 2 + DETAIL_W


@dataclass
class Snapshot:
    name: str
    ok: bool
    pct: float = 0.0
    detail: str = ""
    error: str = ""
    kind: str = "quota"  # quota | balance | spend
    amount: str = ""  # spend/balance: shown in the shared value column
    plan: str = ""  # subscription label for the widget group header
    plan_until: str = ""  # subscription expiry, «19 Nov» style, widget badge only
    reset_at: str = ""  # ISO-8601 UTC reset timestamp for local-time formatting in widget
    spend_24h: str = ""  # optional trailing 24h spend (e.g. DeepSeek)
    spend_7d: str = ""  # optional trailing 7d spend (e.g. DeepSeek)


@dataclass
class Frame:
    rows: list[Snapshot] = field(default_factory=list)
    fetched_at: datetime = field(default_factory=lambda: datetime.now().astimezone())


def _load_dotenv(path: Path) -> None:
    if not path.is_file():
        return
    for raw in path.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, val = line.partition("=")
        key = key.strip()
        val = val.strip().strip("'").strip('"')
        if key and key not in os.environ:
            os.environ[key] = val


def load_keys() -> None:
    _load_dotenv(SECRETS / ".env")
    for name in ("deepseek.env", "kimi_code.env", "zai_glm.env"):
        _load_dotenv(SECRETS / name)


def _http_json(
    method: str,
    url: str,
    *,
    headers: dict[str, str] | None = None,
    body: dict | None = None,
    retries: int = 1,
) -> tuple[int, object]:
    """JSON request; one retry on transport errors only (status 0 — timeout,
    DNS, reset). HTTP error statuses return as-is, they are answers."""
    data = None if body is None else json.dumps(body).encode()
    h = {"Accept": "application/json", **(headers or {})}
    if body is not None:
        h.setdefault("Content-Type", "application/json")
    status, payload = 0, {"error": "no attempt"}
    for attempt in range(retries + 1):
        req = urllib.request.Request(url, data=data, headers=h, method=method)
        try:
            with urllib.request.urlopen(req, timeout=TIMEOUT_S) as resp:
                raw = resp.read().decode()
                return resp.status, json.loads(raw) if raw else {}
        except urllib.error.HTTPError as e:
            raw = e.read().decode(errors="replace")
            try:
                payload = json.loads(raw) if raw else {}
            except json.JSONDecodeError:
                payload = {"error": raw[:200]}
            return e.code, payload
        except Exception as e:  # noqa: BLE001
            status, payload = 0, {"error": str(e)}
            if attempt < retries:
                time.sleep(1)
    return status, payload


def _pct(used: float, limit: float) -> float:
    if limit <= 0:
        return 0.0
    return max(0.0, min(100.0, 100.0 * used / limit))


def _fmt_countdown_secs(secs: int, *, until: datetime | None = None) -> str:
    if secs < 0:
        return "due"
    if secs < 3600:
        return f"{secs // 60}m"
    if secs < 86400:
        h, m = divmod(secs // 60, 60)
        return f"{h}h{m:02d}m"
    days = secs // 86400
    if until is None:
        until = datetime.now().astimezone() + timedelta(seconds=secs)
    return f"{days}d {until.strftime('%b')} {until.day}"


def _fmt_remaining_secs(secs: int) -> str:
    """Pure time-until countdown (no calendar date) — ZCode reset-card style."""
    if secs < 0:
        return "due"
    if secs < 3600:
        return f"{secs // 60}m"
    if secs < 86400:
        h, m = divmod(secs // 60, 60)
        return f"{h}h{m:02d}m"
    days, rem = divmod(secs, 86400)
    hours = rem // 3600
    if hours:
        return f"{days}d{hours}h"
    return f"{days}d"


def _fmt_reset(iso_or_ms: str | int | float | None, *, idle: str = "") -> str:
    if iso_or_ms is None or iso_or_ms == "":
        return idle
    try:
        if isinstance(iso_or_ms, (int, float)) or (
            isinstance(iso_or_ms, str) and iso_or_ms.isdigit()
        ):
            ms = int(iso_or_ms)
            if ms > 10_000_000_000:
                ms //= 1000
            dt = datetime.fromtimestamp(ms, tz=timezone.utc).astimezone()
        else:
            s = str(iso_or_ms).replace("Z", "+00:00")
            dt = datetime.fromisoformat(s).astimezone()
    except (ValueError, OSError, OverflowError):
        return idle
    now = datetime.now().astimezone()
    return _fmt_countdown_secs(int((dt - now).total_seconds()), until=dt)


def _parse_datetime(value: object) -> datetime | None:
    """ISO, «YYYY-MM-DD HH:MM:SS» (z.ai console, Beijing wall time) or epoch s/ms."""
    if value is None or value == "":
        return None
    try:
        if isinstance(value, (int, float)) or (
            isinstance(value, str) and value.isdigit()
        ):
            ms = int(value)
            if ms > 10_000_000_000:
                ms //= 1000
            return datetime.fromtimestamp(ms, tz=timezone.utc).astimezone()
        s = str(value).replace("Z", "+00:00").strip()
        return datetime.fromisoformat(s).astimezone()
    except (ValueError, TypeError, OSError, OverflowError):
        # z.ai console times are "YYYY-MM-DD HH:MM:SS" without tz info.
        m = re.match(r"^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2}):(\d{2})$", s)
        if m:
            try:
                return datetime(
                    *map(int, m.groups()), tzinfo=timezone(timedelta(hours=8))
                ).astimezone()
            except ValueError:
                return None
        return None


def _fmt_until(dt: datetime | None) -> str:
    """Subscription expiry badge date, «19 Nov» style (no year, no time)."""
    if dt is None:
        return ""
    return dt.strftime("%-d %b")


def _codex_window_reset(window: dict) -> str:
    """Prefer Codex's own reset_after_seconds countdown; fall back to reset_at."""
    after = window.get("reset_after_seconds")
    if after is not None and after != "":
        try:
            secs = int(after)
        except (TypeError, ValueError):
            secs = None
        if secs is not None:
            until = None
            raw_at = window.get("reset_at")
            if raw_at is not None and raw_at != "":
                try:
                    ms = int(raw_at)
                    if ms > 10_000_000_000:
                        ms //= 1000
                    until = datetime.fromtimestamp(ms, tz=timezone.utc).astimezone()
                except (TypeError, ValueError, OSError, OverflowError):
                    until = None
            return _fmt_countdown_secs(secs, until=until)
    return _fmt_reset(window.get("reset_at"), idle="")


def _glm_window_reset(
    lim: dict,
    *,
    idle_if_empty: bool = False,
) -> str:
    """Prefer API nextResetTime; 5h window omits it while unused."""
    raw = lim.get("nextResetTime")
    if raw:
        return _fmt_reset(raw)
    # unit 3 / number 5 = rolling 5h — no pending expiry until spend starts
    if idle_if_empty and float(lim.get("percentage") or 0) <= 0:
        return "idle"
    unit = lim.get("unit")
    number = lim.get("number")
    if unit == 3 and number:  # hours
        return f"{int(number)}h win"
    if unit == 6 and number:  # days
        return f"{int(number)}d win"
    return ""


def _cursor_auth_json_paths() -> list[Path]:
    home = Path.home()
    xdg = Path(os.environ.get("XDG_CONFIG_HOME") or (home / ".config"))
    # Agent CLI: darwin ~/.cursor/auth.json; linux ~/.config/cursor/auth.json
    return [
        home / ".cursor" / "auth.json",
        xdg / "cursor" / "auth.json",
    ]


def _cursor_tokens_keychain() -> list[str]:
    """All macOS Keychain JWTs for Cursor agent login.

    After a seat switch, Keychain often keeps two ``cursor-access-token`` items:
    ``cursor-user`` (current ``agent login``) and ``cursor`` (stale). Bare
    ``security … -w`` returns the stale one first, so prefer ``cursor-user``.
    """
    if platform.system() != "Darwin":
        return []
    out: list[str] = []
    queries: list[list[str]] = [
        ["-s", "cursor-access-token", "-a", "cursor-user", "-w"],
        ["-s", "cursor-access-token", "-a", "cursor", "-w"],
        ["-s", "cursor-access-token", "-w"],
    ]
    for args in queries:
        try:
            raw = subprocess.check_output(
                ["security", "find-generic-password", *args],
                text=True,
                stderr=subprocess.DEVNULL,
            )
        except (subprocess.CalledProcessError, FileNotFoundError, OSError):
            continue
        tok = raw.strip()
        if tok and tok not in out:
            out.append(tok)
    return out


def _cursor_token_auth_json() -> str | None:
    for path in _cursor_auth_json_paths():
        if not path.is_file():
            continue
        try:
            data = json.loads(path.read_text())
        except (OSError, json.JSONDecodeError):
            continue
        tok = data.get("accessToken") if isinstance(data, dict) else None
        if tok:
            return str(tok)
    return None


def _cursor_token_ide_db() -> str | None:
    if not CURSOR_DB.is_file():
        return None
    try:
        con = sqlite3.connect(f"file:{CURSOR_DB}?mode=ro", uri=True)
        row = con.execute(
            "SELECT value FROM ItemTable WHERE key = 'cursorAuth/accessToken'"
        ).fetchone()
        con.close()
    except sqlite3.Error:
        return None
    if not row or not row[0]:
        return None
    return row[0].decode() if isinstance(row[0], bytes) else str(row[0])


def _cursor_access_tokens() -> list[str]:
    """Candidate JWTs in preference order; duplicates dropped.

    auth.json first — agent CLI live OAuth login. Then IDE DB. Keychain is
    last-resort only (phantom seats after switches). No CURSOR_API_KEY
    exchange — session-only policy since 2026-10-05.
    """
    seen: set[str] = set()
    out: list[str] = []
    for getter in (
        _cursor_token_auth_json,
        _cursor_token_ide_db,
    ):
        tok = getter()
        if not tok or tok in seen:
            continue
        seen.add(tok)
        out.append(tok)
    for tok in _cursor_tokens_keychain():
        if tok not in seen:
            seen.add(tok)
            out.append(tok)
    return out


def _cursor_period_usage(token: str) -> tuple[int, object]:
    return _http_json(
        "POST",
        f"{CURSOR_API}/aiserver.v1.DashboardService/GetCurrentPeriodUsage",
        headers={
            **CURSOR_HTTP_HEADERS,
            "Authorization": f"Bearer {token}",
            "Connect-Protocol-Version": "1",
        },
        body={},
    )


def fetch_cursor() -> list[Snapshot]:
    tokens = _cursor_access_tokens()
    if not tokens:
        return [Snapshot("Cursor", False, error="not logged in")]

    status = 0
    data: object = {}
    token_ok: str | None = None
    for token in tokens:
        status, data = _cursor_period_usage(token)
        if status == 200 and isinstance(data, dict):
            token_ok = token
            break
        # Stale/dead seat → try next source. Their JWTs can flap 401/200,
        # so a one-off 200 is not proof of the live account — hence the
        # auth.json-first order in _cursor_access_tokens.
        if status in (401, 403):
            continue
        break
    else:
        return [Snapshot("Cursor", False, error=f"http {status}")]

    if status != 200 or not isinstance(data, dict) or not token_ok:
        return [Snapshot("Cursor", False, error=f"http {status}")]

    usage = data.get("planUsage") or {}
    # Bars mirror the dashboard's «Included in Pro» card (verified against
    # cursor.com/dashboard/spending 2026-10-04: Cursor Models showed 33% while
    # autoPercentUsed said 30.7 — same metric, still catching up):
    #   «Cursor»     = autoPercentUsed (Cursor Models / Grok / Composer)
    #   «Cursor API» = apiPercentUsed (Other Models)
    # Don't substitute includedSpend/limit or displayMessage: once the $20
    # plan pool is consumed both claim «usage limit» / 100% while the
    # dashboard bar keeps showing the per-bucket percent (~33%), and the
    # $138 of overage is provider-absorbed bonus (remainingBonus=false), not
    # on-demand spend. A $1/100% reading in Oct 2026 was a stale keychain
    # seat token, not this field — the 401 fallthrough below handles it.
    auto_pct = float(usage.get("autoPercentUsed") or 0)
    api_pct = float(usage.get("apiPercentUsed") or 0)
    total = float(usage.get("totalSpend") or 0)
    reset = _fmt_reset(data.get("billingCycleEnd"))
    # Monthly quota ⇒ subscription expiry is the billing-cycle reset day.
    plan_until = _fmt_until(_parse_datetime(data.get("billingCycleEnd")))
    return [
        Snapshot(
            "Cursor",
            True,
            pct=auto_pct,
            detail=reset,
            kind="spend",
            amount=f"${total / 100.0:.2f}",
            plan_until=plan_until,
        ),
        Snapshot(
            "Cursor API",
            True,
            pct=api_pct,
            detail=reset,
        ),
    ]


def _codex_banked_resets(
    usage: dict,
    *,
    headers: dict[str, str],
) -> Snapshot:
    """Banked usage-limit resets (Codex «Available N» credits)."""
    summary = usage.get("rate_limit_reset_credits") or {}
    try:
        n = int(summary.get("available_count") or 0)
    except (TypeError, ValueError):
        n = 0
    detail = "avail"
    if n > 0:
        status, payload = _http_json("GET", CODEX_RESET_CREDITS_API, headers=headers)
        if status == 200 and isinstance(payload, dict):
            soonest: datetime | None = None
            for credit in payload.get("credits") or []:
                if not isinstance(credit, dict):
                    continue
                if str(credit.get("status") or "").lower() not in ("", "available"):
                    continue
                raw = credit.get("expires_at")
                if not raw:
                    continue
                try:
                    dt = datetime.fromisoformat(str(raw).replace("Z", "+00:00")).astimezone()
                except (ValueError, OSError):
                    continue
                if soonest is None or dt < soonest:
                    soonest = dt
            if soonest is not None:
                detail = _fmt_countdown_secs(
                    int((soonest - datetime.now().astimezone()).total_seconds()),
                    until=soonest,
                )
    return Snapshot("Codex rst", True, kind="count", amount=str(n), detail=detail)


def _refresh_codex_auth(auth: dict) -> tuple[dict | None, str]:
    """Refresh Codex ChatGPT OAuth tokens and persist auth.json. Returns (auth, err)."""
    tokens = auth.get("tokens") if isinstance(auth, dict) else None
    if not isinstance(tokens, dict):
        return None, "not logged in"
    refresh = tokens.get("refresh_token")
    if not refresh:
        return None, "no refresh token"
    body = urllib.parse.urlencode(
        {
            "grant_type": "refresh_token",
            "refresh_token": refresh,
            "client_id": CODEX_OAUTH_CLIENT_ID,
        }
    ).encode()
    req = urllib.request.Request(
        CODEX_OAUTH_TOKEN_URL,
        data=body,
        headers={
            "Content-Type": "application/x-www-form-urlencoded",
            "User-Agent": "codex-cli/0.153.4",
            "Accept": "application/json",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT_S) as resp:
            payload = json.loads(resp.read().decode() or "{}")
    except urllib.error.HTTPError as e:
        raw = e.read().decode(errors="replace")
        try:
            err_body = json.loads(raw) if raw else {}
        except json.JSONDecodeError:
            err_body = {}
        detail = err_body.get("error") or err_body.get("error_description") or raw[:80]
        return None, f"refresh http {e.code}: {detail}"
    except Exception as e:  # noqa: BLE001
        return None, f"refresh failed: {e}"

    if not isinstance(payload, dict) or not payload.get("access_token"):
        return None, "refresh bad response"
    new_tokens = dict(tokens)
    new_tokens["access_token"] = payload["access_token"]
    if payload.get("refresh_token"):
        new_tokens["refresh_token"] = payload["refresh_token"]
    if payload.get("id_token"):
        new_tokens["id_token"] = payload["id_token"]
    auth = dict(auth)
    auth["tokens"] = new_tokens
    auth["last_refresh"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    try:
        CODEX_AUTH.write_text(json.dumps(auth, indent=2) + "\n")
    except OSError as e:
        return None, f"auth write failed: {e}"
    return auth, ""


def _codex_plan_until(headers: dict[str, str], account_id: str) -> str:
    """ChatGPT entitlement expiry (Plus renewal date), «12 Nov» style."""
    status, data = _http_json("GET", CODEX_ACCOUNTS_API, headers=headers)
    if status != 200 or not isinstance(data, dict):
        return ""
    accounts = data.get("accounts")
    if not isinstance(accounts, dict):
        return ""
    pick = accounts.get("default")
    if not isinstance(pick, dict):
        pick = accounts.get(account_id)
    if not isinstance(pick, dict):
        pick = next((v for v in accounts.values() if isinstance(v, dict)), None)
    if not isinstance(pick, dict):
        return ""
    entitlement = pick.get("entitlement") or {}
    if not isinstance(entitlement, dict):
        return ""
    return _fmt_until(_parse_datetime(entitlement.get("expires_at")))


def fetch_codex() -> list[Snapshot]:
    """Read the signed-in ChatGPT account's Codex allowance via its OAuth token."""
    if not CODEX_AUTH.is_file():
        return [Snapshot("Codex", False, error="not logged in")]
    try:
        auth = json.loads(CODEX_AUTH.read_text())
    except (OSError, json.JSONDecodeError):
        return [Snapshot("Codex", False, error="bad auth file")]

    tokens = auth.get("tokens") if isinstance(auth, dict) else None
    if not isinstance(tokens, dict):
        return [Snapshot("Codex", False, error="not logged in")]
    token = tokens.get("access_token")
    account_id = tokens.get("account_id")
    if not token or not account_id:
        return [Snapshot("Codex", False, error="not logged in")]

    def _headers(access: str) -> dict[str, str]:
        return {
            "Authorization": f"Bearer {access}",
            "ChatGPT-Account-Id": str(account_id),
            "User-Agent": "codex-cli/0.153.4",
        }

    headers = _headers(str(token))
    status, data = _http_json("GET", CODEX_USAGE_API, headers=headers)
    if status == 401:
        auth, err = _refresh_codex_auth(auth)
        if auth is None:
            return [Snapshot("Codex", False, error=err or "token expired")]
        tokens = auth.get("tokens") or {}
        token = tokens.get("access_token")
        if not token:
            return [Snapshot("Codex", False, error="refresh no access token")]
        headers = _headers(str(token))
        status, data = _http_json("GET", CODEX_USAGE_API, headers=headers)

    if status != 200 or not isinstance(data, dict):
        return [Snapshot("Codex", False, error=f"http {status}")]

    rate_limit = data.get("rate_limit") or {}
    window = rate_limit.get("primary_window") or {}
    used = window.get("used_percent")
    if used is None:
        return [Snapshot("Codex", False, error="no quota")]
    try:
        pct = float(used)
    except (TypeError, ValueError):
        return [Snapshot("Codex", False, error="bad quota")]

    # Detail = window countdown only (not plan_type — "plus 6d …" looked like expiry).
    plan = str(data.get("plan_type") or "").capitalize()
    plan_until = _codex_plan_until(headers, str(account_id))
    rows = [
        Snapshot(
            "Codex 5h",
            True,
            pct=pct,
            detail=_codex_window_reset(window),
            plan=plan,
            plan_until=plan_until,
        )
    ]

    weekly = rate_limit.get("secondary_window") or {}
    weekly_used = weekly.get("used_percent")
    if weekly_used is not None:
        try:
            weekly_pct = float(weekly_used)
        except (TypeError, ValueError):
            weekly_pct = None
        if weekly_pct is not None:
            rows.append(
                Snapshot(
                    "Codex wk",
                    True,
                    pct=weekly_pct,
                    detail=_codex_window_reset(weekly),
                    plan=plan,
                )
            )
    rows.append(_codex_banked_resets(data, headers=headers))
    return rows


def _zcode_credential_secret() -> str:
    env = os.environ.get("ZCODE_CREDENTIAL_SECRET")
    if env:
        return env
    try:
        user = getpass.getuser()
    except Exception:
        user = "unknown"
    # Matches ZCode's Node os.platform() + os.homedir() + username fallback.
    return f"zcode-credential-fallback:{sys.platform}:{Path.home()}:{user}"


def _zcode_decrypt(blob: str, secret: str) -> str:
    """Decrypt ZCode `enc:v1:` AES-256-GCM credential values."""
    if not blob.startswith("enc:v1:"):
        return blob
    try:
        from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    except ImportError as e:
        raise RuntimeError("cryptography required for ZCode credentials") from e
    parts = blob[len("enc:v1:") :].split(".")
    if len(parts) != 3:
        raise ValueError("bad enc:v1 blob")
    pad = "=" * (-len(parts[0]) % 4)
    iv = base64.urlsafe_b64decode(parts[0] + pad)
    pad = "=" * (-len(parts[1]) % 4)
    tag = base64.urlsafe_b64decode(parts[1] + pad)
    pad = "=" * (-len(parts[2]) % 4)
    ct = base64.urlsafe_b64decode(parts[2] + pad)
    if len(iv) != 12 or len(tag) != 16:
        raise ValueError("bad enc:v1 iv/tag")
    key = hashlib.sha256(secret.encode()).digest()
    return AESGCM(key).decrypt(iv, ct + tag, None).decode()


def _zcode_coding_plan_tokens() -> tuple[str, str] | None:
    """Return (zcode_jwt, zai_business_token) from ~/.zcode/v2/credentials.json."""
    if not ZCODE_CREDENTIALS.is_file():
        return None
    try:
        data = json.loads(ZCODE_CREDENTIALS.read_text())
    except (OSError, json.JSONDecodeError):
        return None
    if not isinstance(data, dict):
        return None
    raw_jwt = data.get("zcodejwttoken")
    raw_zai = data.get("oauth:zai:access_token")
    if not isinstance(raw_jwt, str) or not isinstance(raw_zai, str):
        return None
    secret = _zcode_credential_secret()
    try:
        return _zcode_decrypt(raw_jwt, secret), _zcode_decrypt(raw_zai, secret)
    except Exception:
        return None


CHROMIUM_BROWSERS = (
    ("Brave Safe Storage", "Brave", "BraveSoftware/Brave-Browser"),
    ("Chrome Safe Storage", "Chrome", "Google/Chrome"),
)


def _chromium_cookie_key(service: str, user: str) -> bytes | None:
    try:
        proc = subprocess.run(
            [
                "/usr/bin/security",
                "-q",
                "find-generic-password",
                "-w",
                "-a",
                user,
                "-s",
                service,
            ],
            capture_output=True,
            text=True,
            timeout=5,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    password = proc.stdout.strip()
    if proc.returncode != 0 or not password:
        return None
    try:
        from cryptography.hazmat.primitives import hashes
        from cryptography.hazmat.primitives.kdf.pbkdf2 import PBKDF2HMAC
    except ImportError:
        return None
    kdf = PBKDF2HMAC(
        algorithm=hashes.SHA1(),
        length=16,
        salt=b"saltysalt",
        iterations=1003,
    )
    return kdf.derive(password.encode())


def _decrypt_chromium_cookie(encrypted: bytes, key: bytes) -> str | None:
    if not encrypted or encrypted[:3] not in (b"v10", b"v11"):
        return None
    try:
        from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
    except ImportError:
        return None
    try:
        decryptor = Cipher(algorithms.AES(key), modes.CBC(b" " * 16)).decryptor()
        raw = decryptor.update(encrypted[3:]) + decryptor.finalize()
        pad = raw[-1]
        if pad < 1 or pad > 16:
            return None
        # Chromium prepends a 32-byte SHA256 host digest to the value.
        return raw[:-pad][32:].decode()
    except Exception:  # noqa: BLE001
        return None


def _zai_web_tokens_from_browser() -> list[str]:
    """chat.z.ai session token from Brave/Chrome (same account as ZCode)."""
    out: list[str] = []
    for service, user, rel in CHROMIUM_BROWSERS:
        base = Path.home() / "Library/Application Support" / rel
        if not base.is_dir():
            continue
        key: bytes | None = None
        for profile in sorted(base.iterdir()):
            for relpath in ("Cookies", "Network/Cookies"):
                db_path = profile / relpath
                if not db_path.is_file():
                    continue
                if key is None:
                    key = _chromium_cookie_key(service, user)
                try:
                    with NamedTemporaryFile(suffix=".db") as tmp:
                        shutil.copy2(db_path, tmp.name)
                        con = sqlite3.connect(tmp.name)
                        try:
                            cur = con.execute(
                                "SELECT value, encrypted_value FROM cookies "
                                "WHERE host_key LIKE ? AND name = ? "
                                "ORDER BY expires_utc DESC",
                                ("%z.ai%", "token"),
                            )
                            for value, encrypted in cur:
                                token = value or None
                                if not token and encrypted and key:
                                    token = _decrypt_chromium_cookie(encrypted, key)
                                if token and token not in out:
                                    out.append(token)
                        finally:
                            con.close()
                except (OSError, sqlite3.Error):
                    continue
    return out


def _read_cached_zai_web_token() -> str | None:
    try:
        token = ZAI_WEB_TOKEN_CACHE.read_text().strip()
    except OSError:
        return None
    return token or None


def _cache_zai_web_token(token: str) -> None:
    try:
        ZAI_WEB_TOKEN_CACHE.parent.mkdir(parents=True, exist_ok=True)
        ZAI_WEB_TOKEN_CACHE.write_text(token)
        ZAI_WEB_TOKEN_CACHE.chmod(0o600)
    except OSError:
        pass


def _zai_business_token() -> str | None:
    """Exchange the chat.z.ai web session for a coding-plan business token.

    The ZCode desktop OAuth token in credentials.json is short-lived and goes
    stale within an hour of the last ZCode launch. The browser session outlives
    it, and `/api/auth/z/login` mints the token the reset endpoint wants.
    """
    candidates: list[str] = []
    cached = _read_cached_zai_web_token()
    if cached:
        candidates.append(cached)
    for token in _zai_web_tokens_from_browser():
        if token not in candidates:
            candidates.append(token)
    for web_token in candidates:
        status, data = _http_json(
            "POST",
            ZAI_BUSINESS_LOGIN,
            headers={"Content-Type": "application/json"},
            body={"token": web_token},
        )
        if status != 200 or not isinstance(data, dict):
            continue
        if data.get("code") not in (None, 0, 200):
            continue
        payload = data.get("data")
        if not isinstance(payload, dict):
            continue
        token = payload.get("access_token")
        if isinstance(token, str) and token:
            if web_token != cached:
                _cache_zai_web_token(web_token)
            return token
    return None


def _glm_reset_status_headers(zcode_jwt: str, zai_tok: str) -> dict[str, str]:
    auth = zcode_jwt if zcode_jwt.lower().startswith("bearer ") else f"Bearer {zcode_jwt}"
    return {
        "Authorization": auth,
        "X-Bigmodel-Authorization": zai_tok,
        "Bigmodel-Target-Type": "PERSONAL",
        "Accept": "application/json",
        "User-Agent": (
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
            "AppleWebKit/537.36 (KHTML, like Gecko) "
            "Chrome/128.0.0.0 Safari/537.36"
        ),
    }


def _glm_reset_status_direct(zcode_jwt: str, zai_tok: str) -> tuple[int, object]:
    # Short timeout: Sota often blackholes zcode.z.ai; fail fast into jump hosts.
    h = _glm_reset_status_headers(zcode_jwt, zai_tok)
    req = urllib.request.Request(ZCODE_RESET_STATUS_API, headers=h, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=4) as resp:
            raw = resp.read().decode()
            return resp.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        raw = e.read().decode(errors="replace")
        try:
            payload = json.loads(raw) if raw else {}
        except json.JSONDecodeError:
            payload = {"error": raw[:200]}
        return e.code, payload
    except Exception as e:  # noqa: BLE001
        return 0, {"error": str(e)}


def _glm_reset_status_via_jump(
    zcode_jwt: str,
    zai_tok: str,
    host: str,
) -> tuple[int, object]:
    """GET reset status on `host` (stdin script — tokens not in argv)."""
    remote = f"""
import json, urllib.request, urllib.error, sys
zcode = {json.dumps(zcode_jwt)}
zai = {json.dumps(zai_tok)}
req = urllib.request.Request(
    {json.dumps(ZCODE_RESET_STATUS_API)},
    headers={{
        "Authorization": ("Bearer " + zcode) if not zcode.lower().startswith("bearer ") else zcode,
        "X-Bigmodel-Authorization": zai,
        "Bigmodel-Target-Type": "PERSONAL",
        "Accept": "application/json",
        "User-Agent": "Mozilla/5.0",
    }},
    method="GET",
)
try:
    with urllib.request.urlopen(req, timeout=20) as resp:
        raw = resp.read().decode()
        print(resp.status)
        print(raw)
except urllib.error.HTTPError as e:
    print(e.code)
    print(e.read().decode(errors="replace"))
except Exception as e:
    print(0)
    print(json.dumps({{"error": type(e).__name__ + ":" + str(e)}}))
"""
    try:
        proc = subprocess.run(
            [
                "ssh",
                "-o",
                "BatchMode=yes",
                "-o",
                "ConnectTimeout=8",
                "-o",
                "StrictHostKeyChecking=accept-new",
                host,
                "python3",
                "-",
            ],
            input=remote,
            capture_output=True,
            text=True,
            timeout=35,
        )
    except (OSError, subprocess.TimeoutExpired):
        return 0, {"error": f"jump {host} failed"}
    if proc.returncode != 0 and not proc.stdout.strip():
        return 0, {"error": (proc.stderr or "jump failed")[:160]}
    lines = proc.stdout.splitlines()
    if not lines:
        return 0, {"error": "jump empty"}
    try:
        status = int(lines[0].strip())
    except ValueError:
        return 0, {"error": "jump bad status"}
    body_raw = "\n".join(lines[1:])
    try:
        payload = json.loads(body_raw) if body_raw else {}
    except json.JSONDecodeError:
        payload = {"error": body_raw[:200]}
    return status, payload


def _fetch_glm_reset_status(zcode_jwt: str, zai_tok: str) -> tuple[int, object]:
    status, data = _glm_reset_status_direct(zcode_jwt, zai_tok)
    if status == 200 and isinstance(data, dict):
        return status, data
    # Direct timeout / connect failure → Tailscale jump (Sota often blocks zcode.z.ai).
    if status not in (0, None) and status < 500 and status != 200:
        # Auth/application errors: don't bother jumping with the same tokens.
        if status in (401, 403):
            return status, data
    for host in ZCODE_JUMP_HOSTS:
        st, payload = _glm_reset_status_via_jump(zcode_jwt, zai_tok, host)
        if st == 200 and isinstance(payload, dict):
            return st, payload
    return status, data


def _glm_plan_until(business: str | None) -> str:
    """GLM Coding Plan expiry from the z.ai subscription list.

    `valid` is «<period-start>-<period-end>» console time (UTC+8). When the
    next renewal boundary is still ahead (unpaid / pending switch), it is the
    moment the current paid period ends — that date is the badge.
    """
    if not business:
        return ""
    status, data = _http_json(
        "GET",
        ZAI_SUBSCRIPTION_API,
        headers={"Authorization": business, "Accept": "application/json"},
    )
    if status != 200 or not isinstance(data, dict):
        return ""
    subs = data.get("data")
    if not isinstance(subs, list) or not subs:
        return ""
    sub = next(
        (s for s in subs if isinstance(s, dict) and s.get("status") == "VALID"),
        None,
    )
    if sub is None and isinstance(subs[0], dict):
        sub = subs[0]
    if not isinstance(sub, dict):
        return ""
    m = re.match(
        r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})-(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})$",
        str(sub.get("valid") or ""),
    )
    if m:
        start = _parse_datetime(m.group(1))
        end = _parse_datetime(m.group(2))
        now = datetime.now().astimezone()
        if start and start > now:
            return _fmt_until(start)
        if end:
            return _fmt_until(end)
    return _fmt_until(_parse_datetime(sub.get("nextRenewTime")))


def _glm_banked_resets(business: str | None = None) -> list[Snapshot]:
    """Banked GLM Coding Plan reset cards (5h + weekly), ZCode inventory.

    Missing or expired ZCode credentials are not an error state for the
    dashboard: the quota bars are live and the reset line simply drops out.
    """
    tokens = _zcode_coding_plan_tokens()
    if not tokens:
        return []
    zcode_jwt, zai_tok = tokens
    if business is None:
        business = _zai_business_token()
    if business:
        zai_tok = business
    status, data = _fetch_glm_reset_status(zcode_jwt, zai_tok)
    if status != 200 or not isinstance(data, dict):
        return []
    # ZCode envelope: {code:0, data:{...}} ; tolerate unwrapped payloads.
    payload = data.get("data") if isinstance(data.get("data"), dict) else data
    if not isinstance(payload, dict):
        return []
    if data.get("code") not in (None, 0, 200) and "available_five_hour_resets" not in payload:
        return []

    def _row(name: str, items: object) -> Snapshot:
        cards = items if isinstance(items, list) else []
        n = 0
        soonest: datetime | None = None
        for card in cards:
            if not isinstance(card, dict):
                continue
            raw = card.get("expire_at")
            try:
                ms = float(raw)
            except (TypeError, ValueError):
                continue
            # API uses epoch ms; ignore already-expired cards.
            try:
                dt = datetime.fromtimestamp(ms / 1000.0, tz=timezone.utc).astimezone()
            except (OSError, OverflowError, ValueError):
                continue
            if dt <= datetime.now().astimezone():
                continue
            n += 1
            if soonest is None or dt < soonest:
                soonest = dt
        detail = "avail" if n else ""
        if soonest is not None:
            # Soonest unused card of this type (5h vs weekly). Remaining
            # countdown — not calendar date (easy to confuse with quota reset).
            detail = _fmt_remaining_secs(
                int((soonest - datetime.now().astimezone()).total_seconds())
            )
        return Snapshot(name, True, kind="count", amount=str(n), detail=detail)

    return [
        _row("GLM 5rst", payload.get("available_five_hour_resets")),
        _row("GLM wrst", payload.get("available_week_resets")),
    ]


def fetch_glm() -> list[Snapshot]:
    key = os.environ.get("ZAI_API_KEY") or os.environ.get("ZHIPU_API_KEY") or ""
    if not key:
        return [Snapshot("GLM", False, error="no ZAI_API_KEY")]
    status, data = _http_json(
        "GET",
        "https://api.z.ai/api/monitor/usage/quota/limit",
        headers={"Authorization": key},
    )
    if status != 200 or not isinstance(data, dict):
        return [Snapshot("GLM", False, error=f"http {status}")]
    if not data.get("success"):
        # An account without the Coding Plan returns HTTP 200 with code 500.
        # It is an account state, not a transport failure.
        message = str(data.get("msg") or "no coding plan")
        if data.get("code") == 500:
            message = "no coding plan"
        return [Snapshot("GLM", False, error=message)]
    payload = data.get("data") or {}
    plan = str(payload.get("level") or "").capitalize()
    # One business-token mint per cycle feeds both the reset rows and the
    # subscription expiry badge.
    business = _zai_business_token()
    plan_until = _glm_plan_until(business)
    five = Snapshot("GLM 5h", True, pct=0.0, detail="idle", plan=plan, plan_until=plan_until)
    week = Snapshot("GLM wk", True, pct=0.0, plan=plan, plan_until=plan_until)
    for lim in payload.get("limits") or []:
        # API returns CREDIT_LIMIT on coding plans; TOKENS_LIMIT is the legacy name.
        if lim.get("type") not in ("CREDIT_LIMIT", "TOKENS_LIMIT"):
            continue
        pct = float(lim.get("percentage") or 0)
        if lim.get("unit") == 3:
            five = Snapshot(
                "GLM 5h",
                True,
                pct=pct,
                detail=_glm_window_reset(lim, idle_if_empty=True),
                plan=plan,
                plan_until=plan_until,
            )
        elif lim.get("unit") == 6:
            week = Snapshot(
                "GLM wk",
                True,
                pct=pct,
                detail=_glm_window_reset(lim),
                plan=plan,
                plan_until=plan_until,
            )
    return [five, week, *_glm_banked_resets(business)]


def fetch_kimi() -> list[Snapshot]:
    key = (
        os.environ.get("KIMI_CODE_API_KEY")
        or os.environ.get("KIMI_API_KEY")
        or ""
    )
    if not key:
        return [Snapshot("Kimi", False, error="no KIMI_CODE_API_KEY")]
    status, data = _http_json(
        "GET",
        "https://api.kimi.com/coding/v1/usages",
        headers={"Authorization": f"Bearer {key}"},
    )
    if status == 429 and isinstance(data, dict) and data.get("code") == "resource_exhausted":
        return [Snapshot("Kimi", False, error="no credits")]
    if status != 200 or not isinstance(data, dict):
        return [Snapshot("Kimi", False, error=f"http {status}")]

    usage = data.get("usage") or {}
    week_limit = float(usage.get("limit") or 0)
    week_used = float(usage.get("used") or 0)
    if not week_used and week_limit:
        rem = usage.get("remaining")
        if rem is not None:
            week_used = week_limit - float(rem)
    week = Snapshot(
        "Kimi wk",
        True,
        pct=_pct(week_used, week_limit),
        detail=_fmt_reset(usage.get("resetTime")),
    )

    five = Snapshot("Kimi 5h", True, pct=0.0)
    for lim in data.get("limits") or []:
        window = lim.get("window") or {}
        detail = lim.get("detail") or {}
        if int(window.get("duration") or 0) != 300:
            continue
        limit = float(detail.get("limit") or 0)
        remaining = detail.get("remaining")
        used = detail.get("used")
        if used is not None:
            pct = _pct(float(used), limit)
        elif remaining is not None and limit:
            pct = _pct(limit - float(remaining), limit)
        else:
            pct = 0.0
        five = Snapshot(
            "Kimi 5h",
            True,
            pct=pct,
            detail=_fmt_reset(detail.get("resetTime")),
        )
        break
    return [five, week]


OPENCODE_DB = Path.home() / ".local" / "share" / "opencode" / "opencode.db"
DEEPSEEK_ROG_SPEND_CACHE = Path.home() / ".cache" / "llm-finance" / "deepseek_rog_spend.json"
DEEPSEEK_ROG_CACHE_TTL_S = 300


def _query_opencode_deepseek_spend(db_path: Path) -> tuple[float, float]:
    if not db_path.is_file():
        return 0.0, 0.0
    now_ms = int(time.time() * 1000)
    try:
        con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=3)
        try:
            cur = con.cursor()
            cur.execute(
                "SELECT "
                "  SUM(CASE WHEN time_created >= ? THEN CAST(json_extract(data, '$.cost') AS REAL) ELSE 0 END), "
                "  SUM(CAST(json_extract(data, '$.cost') AS REAL)) "
                "FROM message "
                "WHERE time_created >= ? AND json_extract(data, '$.providerID') = 'deepseek'",
                (now_ms - 86400 * 1000, now_ms - 7 * 86400 * 1000),
            )
            row = cur.fetchone() or (0.0, 0.0)
            return float(row[0] or 0.0), float(row[1] or 0.0)
        finally:
            con.close()
    except Exception:  # noqa: BLE001
        return 0.0, 0.0


def _query_rog_deepseek_spend() -> tuple[float, float]:
    """Read ROG OpenCode DeepSeek 24h/7d spend with 5-min cache and graceful offline fallback."""
    cached: tuple[float, float] = (0.0, 0.0)
    now = time.time()
    if DEEPSEEK_ROG_SPEND_CACHE.is_file():
        try:
            c = json.loads(DEEPSEEK_ROG_SPEND_CACHE.read_text(encoding="utf-8"))
            cached = (float(c.get("d1") or 0.0), float(c.get("d7") or 0.0))
            if now - float(c.get("ts") or 0.0) < DEEPSEEK_ROG_CACHE_TTL_S:
                return cached
        except Exception:  # noqa: BLE001
            pass

    if platform.system() != "Darwin":
        return 0.0, 0.0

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
        r = subprocess.run(
            ["ssh", "-o", "ConnectTimeout=2", "-o", "BatchMode=yes", "rog", "python3 -"],
            input=remote_py,
            text=True,
            capture_output=True,
            timeout=6,
            check=True,
        )
        data = json.loads(r.stdout.strip())
        d1, d7 = float(data.get("d1") or 0.0), float(data.get("d7") or 0.0)
        DEEPSEEK_ROG_SPEND_CACHE.parent.mkdir(parents=True, exist_ok=True)
        DEEPSEEK_ROG_SPEND_CACHE.write_text(
            json.dumps({"ts": now, "d1": d1, "d7": d7}), encoding="utf-8"
        )
        return d1, d7
    except Exception:  # noqa: BLE001
        return cached


def _deepseek_spend_totals() -> tuple[str, str]:
    m1, m7 = _query_opencode_deepseek_spend(OPENCODE_DB)
    r1, r7 = _query_rog_deepseek_spend()
    t1, t7 = m1 + r1, m7 + r7
    return (f"${t1:.2f}" if t1 > 0 else "$0.00", f"${t7:.2f}" if t7 > 0 else "$0.00")


def fetch_deepseek() -> list[Snapshot]:
    key = os.environ.get("DEEPSEEK_API_KEY") or ""
    if not key:
        return [Snapshot("DeepSeek", False, error="no DEEPSEEK_API_KEY", kind="balance")]
    status, data = _http_json(
        "GET",
        "https://api.deepseek.com/user/balance",
        headers={"Authorization": f"Bearer {key}"},
    )
    if status != 200 or not isinstance(data, dict):
        return [Snapshot("DeepSeek", False, error=f"http {status}", kind="balance")]
    infos = data.get("balance_infos") or []
    pick = next((i for i in infos if i.get("currency") == "USD"), None) or (
        infos[0] if infos else None
    )
    if not pick:
        return [Snapshot("DeepSeek", False, error="no balance", kind="balance")]
    total = float(pick.get("total_balance") or 0)
    s24, s7d = _deepseek_spend_totals()
    return [
        Snapshot(
            "DeepSeek",
            True,
            kind="balance",
            amount=f"${total:.2f}",
            plan="PAYG",
            spend_24h=s24,
            spend_7d=s7d,
        )
    ]


def _groq_usage_buckets() -> tuple[float, float]:
    """Return (hour_seconds_used, day_seconds_used) from local ledger."""
    if not GROQ_STT_USAGE.is_file():
        return 0.0, 0.0
    try:
        data = json.loads(GROQ_STT_USAGE.read_text())
    except (OSError, json.JSONDecodeError):
        return 0.0, 0.0
    now = datetime.now(timezone.utc)
    hour_b = now.strftime("%Y-%m-%dT%H")
    day_b = now.strftime("%Y-%m-%d")
    hour_used = float(data.get("hour_seconds") or 0) if data.get("hour_bucket") == hour_b else 0.0
    day_used = float(data.get("day_seconds") or 0) if data.get("day_bucket") == day_b else 0.0
    return hour_used, day_used


def fetch_groq_stt() -> list[Snapshot]:
    """Groq Whisper free-tier caps; usage from local ledger (transcribe_long / STT)."""
    key = os.environ.get("GROQ_API_KEY") or ""
    if not key:
        return [
            Snapshot("Groq hr", False, error="no GROQ_API_KEY"),
            Snapshot("Groq day", False, error="no GROQ_API_KEY"),
        ]
    hour_used, day_used = _groq_usage_buckets()
    return [
        Snapshot(
            "Groq hr",
            True,
            pct=_pct(hour_used, GROQ_FREE_ASH),
            detail=f"{hour_used / 60.0:.0f}m / 2h",
            plan="Free",
        ),
        Snapshot(
            "Groq day",
            True,
            pct=_pct(day_used, GROQ_FREE_ASD),
            detail=f"{day_used / 60.0:.0f}m / 8h",
            plan="Free",
        ),
    ]


def _antigravity_token_expired(tok: dict) -> bool:
    exp = (tok.get("token") or {}).get("expiry")
    if not exp:
        return False
    try:
        s = str(exp).replace("Z", "+00:00")
        if "." in s:
            head, tail = s.split(".", 1)
            for sep in ("+", "-"):
                if sep in tail:
                    frac, tz = tail.split(sep, 1)
                    s = f"{head}.{frac[:6]}{sep}{tz}"
                    break
        dt = datetime.fromisoformat(s)
        return dt.astimezone(timezone.utc) <= datetime.now(timezone.utc)
    except ValueError:
        return False


def _antigravity_load_token() -> dict | None:
    if platform.system() == "Darwin":
        try:
            raw = subprocess.check_output(
                [
                    "security",
                    "find-generic-password",
                    "-s",
                    ANTIGRAVITY_KEYCHAIN_SERVICE,
                    "-a",
                    ANTIGRAVITY_KEYCHAIN_ACCOUNT,
                    "-w",
                ],
                text=True,
                stderr=subprocess.DEVNULL,
                timeout=5,
            ).strip()
            if raw.startswith("go-keyring-base64:"):
                raw = base64.b64decode(raw.removeprefix("go-keyring-base64:")).decode("utf-8")
            tok = json.loads(raw)
            if isinstance(tok, dict) and (tok.get("token") or {}).get("access_token"):
                return tok
        except Exception:  # noqa: BLE001
            pass

    candidates: list[Path] = []
    t3_dir = Path.home() / ".t3" / "userdata" / "providers" / "antigravity"
    if t3_dir.is_dir():
        candidates.extend(sorted(t3_dir.glob("*/antigravity-acp/antigravity-oauth-token")))
    candidates.append(Path.home() / ".gemini" / "antigravity-cli" / "antigravity-oauth-token")
    for p in candidates:
        if not p.is_file():
            continue
        try:
            tok = json.loads(p.read_text(encoding="utf-8"))
            if isinstance(tok, dict) and (tok.get("token") or {}).get("access_token"):
                return tok
        except (OSError, json.JSONDecodeError):
            continue
    return None


def _antigravity_refresh_via_acp() -> None:
    for cand in (
        Path.home() / ".local" / "bin" / "agy.real",
        Path.home() / ".local" / "bin" / "agy",
    ):
        if cand.is_file() and os.access(cand, os.X_OK):
            try:
                p = subprocess.Popen(
                    [str(cand), "acp", "--stdio"],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                    text=True,
                )
                assert p.stdin and p.stdout
                p.stdin.write(
                    json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": 1,
                            "method": "initialize",
                            "params": {"protocolVersion": 1, "clientCapabilities": {}},
                        }
                    )
                    + "\n"
                )
                p.stdin.flush()
                p.stdout.readline()
                p.stdin.write(
                    json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": 2,
                            "method": "authenticate",
                            "params": {"methodId": "oauth-personal"},
                        }
                    )
                    + "\n"
                )
                p.stdin.flush()
                p.stdout.readline()
                p.terminate()
                try:
                    p.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    p.kill()
            except Exception:  # noqa: BLE001
                pass
            return


def _antigravity_user_agent() -> str:
    """Standard Antigravity CLI User-Agent matching the locally installed agy binary.

    daily-cloudcode-pa:retrieveUserQuotaSummary omits the Gemini Models group
    (gemini-5h + gemini-weekly) for legacy short UAs like `antigravity/1.5.27`.
    """
    ver = ANTIGRAVITY_FALLBACK_VER
    for cand in (
        Path.home() / ".local" / "bin" / "agy.real",
        Path.home() / ".local" / "bin" / "agy",
    ):
        if cand.is_file() and os.access(cand, os.X_OK):
            try:
                out = subprocess.check_output(
                    [str(cand), "--version"],
                    text=True,
                    stderr=subprocess.DEVNULL,
                    timeout=3,
                ).strip()
                m = re.search(r"\b(\d+\.\d+\.\d+)\b", out)
                if m:
                    ver = m.group(1)
                    break
            except Exception:  # noqa: BLE001
                pass
    sys_name = platform.system().lower()
    os_type = "darwin" if sys_name == "darwin" else ("win32" if sys_name == "windows" else "linux")
    mach = platform.machine().lower()
    arch = "arm64" if mach in ("arm64", "aarch64") else "amd64"
    return f"antigravity/cli/{ver} (aidev_client; os_type={os_type}; arch={arch})"


def _antigravity_plan_label(headers: dict[str, str]) -> str:
    st, data = _http_json(
        "POST",
        f"{ANTIGRAVITY_API_BASE}:loadCodeAssist",
        headers=headers,
        body={"metadata": {"ideType": "ANTIGRAVITY"}},
    )
    if st != 200 or not isinstance(data, dict):
        return "Pro"
    paid_id = str(((data.get("paidTier") or {}).get("id")) or "").lower()
    paid_name = str(((data.get("paidTier") or {}).get("name")) or "")
    cur_id = str(((data.get("currentTier") or {}).get("id")) or "").lower()
    if "ultra" in paid_id or "ultra" in paid_name.lower():
        return "Ultra"
    if "pro" in paid_id or "pro" in paid_name.lower():
        return "Pro"
    if "plus" in paid_id or "plus" in paid_name.lower():
        return "Plus"
    if "free" in cur_id:
        return "Free"
    return "Pro"


def fetch_antigravity() -> list[Snapshot]:
    """Antigravity quotas from Cloud Code consumer endpoints."""
    tok = _antigravity_load_token()
    if tok and _antigravity_token_expired(tok):
        _antigravity_refresh_via_acp()
        tok = _antigravity_load_token() or tok
    if not tok:
        return [Snapshot("AGY", False, error="no agy auth")]

    ua = _antigravity_user_agent()
    access = str((tok.get("token") or {}).get("access_token") or "")
    headers = {"Authorization": f"Bearer {access}", "User-Agent": ua}

    st_sum, summary = _http_json(
        "POST",
        f"{ANTIGRAVITY_API_BASE}:retrieveUserQuotaSummary",
        headers=headers,
        body={"project": "aicode-consumers"},
    )
    if st_sum == 401:
        _antigravity_refresh_via_acp()
        tok = _antigravity_load_token()
        if not tok:
            return [Snapshot("AGY", False, error="auth expired")]
        access = str((tok.get("token") or {}).get("access_token") or "")
        headers = {"Authorization": f"Bearer {access}", "User-Agent": ua}
        st_sum, summary = _http_json(
            "POST",
            f"{ANTIGRAVITY_API_BASE}:retrieveUserQuotaSummary",
            headers=headers,
            body={"project": "aicode-consumers"},
        )

    gem_five: list[tuple[float, str | None]] = []
    gem_week: list[tuple[float, str | None]] = []
    tp_five: list[tuple[float, str | None]] = []
    tp_week: list[tuple[float, str | None]] = []

    if st_sum == 200 and isinstance(summary, dict):
        for g in summary.get("groups") or []:
            gname = str(g.get("displayName") or "").lower()
            is_gemini = "gemini" in gname
            for b in g.get("buckets") or []:
                rf = b.get("remainingFraction")
                if not isinstance(rf, (int, float)):
                    continue
                win = str(b.get("window") or "").lower()
                bid = str(b.get("bucketId") or "").lower()
                if "argon" in gname or "argon" in bid:
                    continue
                item = (float(rf), b.get("resetTime"))
                if is_gemini or bid.startswith("gemini"):
                    if win == "5h":
                        gem_five.append(item)
                    elif win == "weekly":
                        gem_week.append(item)
                else:
                    if win == "5h":
                        tp_five.append(item)
                    elif win == "weekly":
                        tp_week.append(item)

    st_rq = 0
    if not (gem_five or gem_week):
        st_rq, rq = _http_json(
            "POST",
            f"{ANTIGRAVITY_API_BASE}:retrieveUserQuota",
            headers=headers,
            body={"project": "aicode-consumers"},
        )
        if st_rq == 200 and isinstance(rq, dict):
            gem_buckets = [
                b
                for b in (rq.get("buckets") or [])
                if str(b.get("modelId") or "").startswith("gemini-")
                and isinstance(b.get("remainingFraction"), (int, float))
            ]
            if gem_buckets:
                worst = min(gem_buckets, key=lambda b: float(b["remainingFraction"]))
                gem_five.append((float(worst["remainingFraction"]), worst.get("resetTime")))

    if not (gem_five or gem_week or tp_five or tp_week):
        err = f"http {st_sum}/{st_rq}"
        return [Snapshot("AGY", False, error=err)]

    plan = _antigravity_plan_label(headers)
    out: list[Snapshot] = []
    for label, pool in (
        ("AGY G 5h", gem_five),
        ("AGY G wk", gem_week),
        ("AGY 3p 5h", tp_five),
        ("AGY 3p wk", tp_week),
    ):
        if not pool:
            continue
        rem, rt = min(pool, key=lambda x: x[0])
        rem = max(0.0, min(1.0, rem))
        out.append(
            Snapshot(
                label,
                True,
                pct=(1.0 - rem) * 100.0,
                detail=_fmt_reset(rt),
                plan=plan,
                reset_at=str(rt or ""),
            )
        )
    return out


FETCHERS = (
    fetch_antigravity,
    fetch_codex,
    fetch_cursor,
    fetch_glm,
    fetch_kimi,
    fetch_deepseek,
    fetch_groq_stt,
)


def collect() -> Frame:
    order = (
        "AGY G 5h",
        "AGY G wk",
        "AGY 3p 5h",
        "AGY 3p wk",
        "AGY",
        "Codex 5h",
        "Codex wk",
        "Codex rst",
        "Codex",  # login / http / refresh errors (ok rows use Codex 5h/wk/rst)
        "Cursor",
        "Cursor API",
        "GLM 5h",
        "GLM wk",
        "GLM 5rst",
        "GLM wrst",
        "Kimi 5h",
        "Kimi wk",
        "DeepSeek",
        "Groq hr",
        "Groq day",
        "GLM",
        "Kimi",
    )
    by_name: dict[str, Snapshot] = {}
    with ThreadPoolExecutor(max_workers=len(FETCHERS)) as pool:
        futs = [pool.submit(fn) for fn in FETCHERS]
        for fut in as_completed(futs):
            for snap in fut.result():
                by_name[snap.name] = snap
    rows = [by_name[n] for n in order if n in by_name]
    return Frame(rows=rows)


def _fill_color(pct: float) -> str:
    if pct >= 85:
        return "#e06c75"
    if pct >= 60:
        return "#e5c07b"
    if pct >= 30:
        return "#d19a66"
    return "#98c379"


def render_line(
    pct: float,
    width: int = LINE_W,
    *,
    empty: str = "#3e4451",
) -> Text:
    """Continuous thin rule — used span tinted, remainder dim white."""
    width = max(4, width)
    filled = int(round(width * min(max(pct, 0.0), 100.0) / 100.0))
    filled = max(0, min(width, filled))
    color = _fill_color(pct) if filled else empty
    out = Text()
    out.append("─" * filled, style=Style(color=color))
    out.append("─" * (width - filled), style=Style(color=empty))
    return out


def _cell(text: str, width: int) -> str:
    text = text.replace("\n", " ").strip()
    if len(text) > width:
        text = text[:width]
    return f"{text:<{width}}"


def _value_cell(snap: Snapshot) -> str:
    if not snap.ok:
        return _cell(snap.error or "error", VAL_W)
    if snap.kind == "count":
        return _cell(str(snap.amount or "0"), VAL_W)
    if snap.amount:
        n = float(snap.amount.lstrip("$").replace(",", ""))
        return _cell(f"${n:.2f}", VAL_W)
    return _cell(f"{snap.pct:.1f}%", VAL_W)


def render_row(snap: Snapshot) -> Text:
    line = Text()
    err = not snap.ok
    line.append(f"{snap.name:<{NAME_W}}", style="#e06c75" if err else "#abb2bf")
    line.append(" ")
    ghost = err or snap.kind in ("balance", "count")
    line.append_text(
        render_line(
            0.0 if ghost else snap.pct,
            empty="#252830" if ghost else "#3e4451",
        )
    )
    val_style = "#e06c75" if err else "#abb2bf"
    line.append(f"  {_value_cell(snap)}", style=val_style)
    line.append("  ")
    line.append(_cell(snap.detail, DETAIL_W), style="#5c6370")
    return line


def render_frame(frame: Frame) -> Group:
    return Group(*[render_row(s) for s in frame.rows])


def run_once(console: Console) -> int:
    frame = collect()
    console.print(render_frame(frame))
    # Some providers may legitimately be unavailable (for example a depleted
    # Kimi balance). The dashboard is still useful if it fetched any live row.
    return 0 if any(r.ok for r in frame.rows) else 1


def run_live(console: Console, interval: float) -> int:
    frame = collect()

    # Alternate screen so each refresh replaces the previous frame cleanly.
    with Live(
        render_frame(frame),
        console=console,
        refresh_per_second=2,
        screen=True,
        transient=False,
    ) as live:
        while True:
            time.sleep(interval)
            frame = collect()
            live.update(render_frame(frame))
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--once", action="store_true", help="single fetch, no loop")
    parser.add_argument(
        "--interval",
        type=float,
        default=60.0,
        help="refresh seconds (default 60)",
    )
    parser.add_argument("--json", action="store_true", help="machine-readable dump")
    args = parser.parse_args(argv)

    load_keys()
    if args.json:
        frame = collect()
        out = {
            "fetched_at": frame.fetched_at.isoformat(),
            "providers": [
                {
                    "name": r.name,
                    "ok": r.ok,
                    "pct": r.pct,
                    "detail": r.detail,
                    "error": r.error,
                    "kind": r.kind,
                    "amount": r.amount,
                    "plan": r.plan,
                    "planUntil": r.plan_until,
                    "resetAt": r.reset_at,
                    "spend24h": r.spend_24h,
                    "spend7d": r.spend_7d,
                }
                for r in frame.rows
            ],
        }
        print(json.dumps(out, indent=2))
        # Match --once: one live provider is enough. The Mac widget pump used to
        # treat exit 1 as total failure and skip writing the snapshot, so a
        # single dead Codex session froze every other bar for days.
        return 0 if any(r.ok for r in frame.rows) else 1

    console = Console(highlight=False)
    if args.once:
        return run_once(console)
    try:
        return run_live(console, args.interval)
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    sys.exit(main())
