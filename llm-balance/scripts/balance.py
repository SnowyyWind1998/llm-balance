#!/usr/bin/env python3
"""Query balance / subscription quota for the providers configured in Kimi Code.

Stdlib only, Python 3.8+. Never prints credentials.
"""
import argparse
import http.client
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path
from urllib.parse import urlparse

TIMEOUT = 10
BAR_WIDTH = 20
REFRESH_MARGIN = 30

OAUTH_EXPIRED_HINT = "OAuth 登录已过期：请打开 Kimi Code 桌面端（或执行 /login）后重试"


def kimi_home():
    return Path(os.environ.get("KIMI_CODE_HOME") or Path.home() / ".kimi-code")


# ---------- minimal TOML reader for [providers.*] ----------

def _strip_comment(line):
    quote = None
    for i, ch in enumerate(line):
        if quote:
            if ch == quote:
                quote = None
        elif ch in "\"'":
            quote = ch
        elif ch == "#":
            return line[:i]
    return line


def _split_dotted(s):
    parts, cur, quote = [], "", None
    for ch in s:
        if quote:
            if ch == quote:
                quote = None
            else:
                cur += ch
        elif ch in "\"'":
            quote = ch
        elif ch == ".":
            parts.append(cur)
            cur = ""
        else:
            cur += ch
    parts.append(cur)
    return parts


def _unquote(v):
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        return v[1:-1]
    return v


def parse_providers(path):
    providers = {}
    if not path.exists():
        return providers
    current = None
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = _strip_comment(raw).strip()
        if not line:
            continue
        if line.startswith("[") and line.endswith("]"):
            parts = _split_dotted(line[1:-1])
            if len(parts) == 2 and parts[0] == "providers":
                current = providers.setdefault(parts[1], {"name": parts[1], "env": {}})
            elif len(parts) == 3 and parts[0] == "providers" and parts[2] in ("oauth", "env"):
                current = providers.setdefault(parts[1], {"name": parts[1], "env": {}}).setdefault(parts[2], {})
            else:
                current = None
            continue
        m = re.match(r"^([A-Za-z0-9_-]+)\s*=\s*(.+)$", line)
        if not m or current is None:
            continue
        key, val = m.group(1), m.group(2).strip()
        if val.startswith("["):
            try:
                val = json.loads(val.replace("'", '"'))
            except ValueError:
                val = []
        elif isinstance(current, dict):
            val = _unquote(val) if val.startswith(("\"", "'")) else val
        current[key] = val
    for p in providers.values():
        p.setdefault("type", "")
        p.setdefault("base_url", "")
        p.setdefault("api_key", "")
        p.setdefault("api_key_env", "")
        p.setdefault("display_name", "")
    return providers


def resolve_credential(home, provider):
    """Return (api_key, oauth_meta, credential_path). Priority follows the Kimi Code docs."""
    if provider.get("api_key"):
        return provider["api_key"], None, None
    if provider.get("api_key_env"):
        return os.environ.get(provider["api_key_env"]) or None, None, None
    oauth = provider.get("oauth") or {}
    key = oauth.get("key")
    if key:
        candidates = [home / "credentials" / key, home / "credentials" / f"{key}.json"]
        if "/" in key:
            stripped = key.split("/", 1)[-1]
            candidates += [home / "credentials" / stripped, home / "credentials" / f"{stripped}.json"]
        for cand in candidates:
            if cand.exists():
                try:
                    data = json.loads(cand.read_text(encoding="utf-8"))
                    return data.get("access_token"), data, cand
                except (OSError, ValueError):
                    continue
        return None, {"missing": key}, None
    return None, None, None


def local_server(home):
    """The running Kimi Code desktop/web server as (base_url, token), or None.

    auth.kimi.com does not accept the refresh_token grant, but the local server's
    /api/v1/oauth/usage route makes Kimi Code refresh its own OAuth credential as a
    side effect, so that is the only way to renew an expired access_token.
    """
    token_path = home / "server.token"
    instances_dir = home / "server" / "instances"
    if not token_path.exists() or not instances_dir.is_dir():
        return None
    instances = sorted(instances_dir.glob("*.json"), key=lambda p: p.stat().st_mtime, reverse=True)
    if not instances:
        return None
    try:
        info = json.loads(instances[0].read_text(encoding="utf-8"))
        token = token_path.read_text(encoding="utf-8").strip()
        if not token:
            return None
        return f"http://{info.get('host') or '127.0.0.1'}:{info['port']}", token
    except (OSError, ValueError, KeyError):
        return None


def renew_oauth_via_local_server(home, path):
    """Ask the local Kimi Code server for usage so Kimi Code renews its own OAuth token.

    The server may answer with kind "error" when its own upstream call fails even though
    the token on disk was renewed, so success is decided by the credential file, not by
    the response. Returns (renewed, detail).
    """
    server = local_server(home)
    if not server:
        return False, "未找到运行中的 Kimi Code 桌面端本地服务"
    base_url, token = server
    detail = ""
    try:
        data = http_get_json(f"{base_url}/api/v1/oauth/usage", {"Authorization": f"Bearer {token}"})
        payload = data.get("data") if isinstance(data.get("data"), dict) else data
        if payload.get("kind") != "ok":
            detail = str(payload.get("message") or payload.get("errorCode") or payload.get("kind") or "").strip()
    except (HttpError, ConnectionError, ValueError) as e:
        detail = str(e)
    try:
        current = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        current = {}
    renewed = bool(current.get("access_token")) and (current.get("expires_at") or 0) > datetime.now().timestamp() + REFRESH_MARGIN
    return renewed, detail


# ---------- HTTP ----------

class HttpError(Exception):
    def __init__(self, code, body):
        super().__init__(f"HTTP {code}: {body}")
        self.code = code


def http_get_json(url, headers, attempts=3):
    req = urllib.request.Request(url, headers={"Accept": "application/json", "User-Agent": "llm-balance/0.1", **headers})
    for attempt in range(attempts):
        try:
            with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            body = e.read().decode("utf-8", "replace")
            try:
                body = json.loads(body).get("error", {}).get("message", body)
            except (ValueError, AttributeError):
                pass
            raise HttpError(e.code, str(body)[:200]) from None
        except urllib.error.URLError as e:
            # Apple's Python 3.9 TLS stack intermittently gets "EOF occurred in violation of
            # protocol" from the Kimi hosts; a fresh connection succeeds.
            last = ConnectionError(f"网络错误: {e.reason}")
        except (http.client.HTTPException, TimeoutError, OSError) as e:
            last = ConnectionError(f"网络错误: {e}")
        except ValueError:
            raise ValueError("响应不是合法 JSON") from None
        if attempt + 1 < attempts:
            time.sleep(0.5 * (attempt + 1))
    raise last


# ---------- adapters ----------

def _ratio_from_detail(detail):
    try:
        limit, remaining = float(detail["limit"]), float(detail["remaining"])
        if limit <= 0:
            return None
        return max(0.0, 1.0 - remaining / limit)
    except (KeyError, TypeError, ValueError, ZeroDivisionError):
        return None


def parse_kimi_code(data):
    windows = []
    # New plans have no weekly window; legacy plans still report limit_7d. Order by scope:
    # rate window first, then the Kimi Code monthly quota, then the shared monthly total.
    labels = [
        ("limit_5h", "5 小时窗口"),
        ("limit_7d", "7 天窗口"),
        ("limit_month_code", "月额度（Kimi Code）"),
        ("limit_month_total", "月总额度（含 Kimi Work）"),
    ]
    usages = data.get("usages") or {}
    total_month = usages.get("limit_month_total") if isinstance(usages.get("limit_month_total"), dict) else {}
    code_month = usages.get("limit_month_code") if isinstance(usages.get("limit_month_code"), dict) else {}
    # Both monthly ratios are measured against the same pool, so they become one stacked
    # bar: Kimi Code's share, everything else (Kimi Work etc.), and the remainder.
    stacked = isinstance(total_month.get("used_ratio"), (int, float)) and isinstance(code_month.get("used_ratio"), (int, float))
    ordered = [key for key, _ in labels if key in usages] + [key for key in usages if key not in dict(labels)]
    for key in ordered:
        val = usages[key]
        if stacked and key in ("limit_month_total", "limit_month_code"):
            continue
        if isinstance(val, dict):
            windows.append({"label": dict(labels).get(key, key), "used_ratio": val.get("used_ratio"), "reset": val.get("reset_time")})
    if stacked:
        windows.insert(1 if windows else 0, {
            "label": "月额度",
            "used_ratio": total_month["used_ratio"],
            "reset": total_month.get("reset_time"),
            "segments": [
                {"label": "Kimi Code", "ratio": code_month["used_ratio"]},
                {"label": "Kimi Work 等", "ratio": max(0.0, total_month["used_ratio"] - code_month["used_ratio"])},
            ],
        })
    if not windows:
        for item in data.get("limits") or []:
            window, detail = item.get("window") or {}, item.get("detail") or {}
            if "MINUTE" in str(window.get("timeUnit", "")):
                label = f"{window.get('duration')} 分钟窗口"
            else:
                label = f"{window.get('duration')} {window.get('timeUnit', '')}".strip()
            windows.append({"label": label, "used_ratio": _ratio_from_detail(detail), "reset": detail.get("resetTime")})
    extras = []
    wallet = data.get("booster_wallet") or {}
    left, total = wallet.get("combinedMoneyLeft") or {}, wallet.get("combinedMoneyTotal") or {}
    if left.get("priceInCents") is not None:
        currency = left.get("currency", "")
        status = wallet.get("status")
        suffix = "（未启用）" if status == "STATUS_DISABLED" else (f"（{status}）" if status and status != "STATUS_ACTIVE" else "")
        extras.append(f"加油包 {currency} {int(left['priceInCents']) / 100:.2f} / {int(total.get('priceInCents', 0)) / 100:.2f}{suffix}")
    plan = data.get("tier") or data.get("plan") or data.get("subscription")
    return {"kind": "quota", "windows": windows, "extras": extras, "plan": plan}


def parse_moonshot_balance(data):
    d = data.get("data") or {}
    balances = [{
        "currency": "CNY",
        "total": d.get("available_balance"),
        "granted": d.get("voucher_balance"),
        "topped_up": d.get("cash_balance"),
    }] if d else []
    return {"kind": "balance", "balances": balances, "windows": []}


def parse_deepseek(data):
    balances = [{
        "currency": b.get("currency", ""),
        "total": b.get("total_balance"),
        "granted": b.get("granted_balance"),
        "topped_up": b.get("topped_up_balance"),
    } for b in data.get("balance_infos") or []]
    return {"kind": "balance", "balances": balances, "windows": []}


ZAI_UNITS = {3: "小时", 6: "周"}


def parse_zai(data):
    d = data.get("data") or {}
    windows = []
    for lim in d.get("limits") or []:
        unit, number = lim.get("unit"), lim.get("number")
        unit_name = ZAI_UNITS.get(unit, f"unit{unit}")
        label = unit_name if number == 1 else f"{number} {unit_name}"
        windows.append({
            "label": label,
            "used_ratio": (lim.get("percentage") or 0) / 100.0 if lim.get("percentage") is not None else None,
            "used": lim.get("currentValue"),
            "total": lim.get("usage"),
            "reset": lim.get("nextResetTime"),
        })
    return {"kind": "quota", "windows": windows, "extras": [], "plan": d.get("level")}


MINIMAX_URL_CN = "https://api.minimaxi.com/v1/token_plan/remains"
MINIMAX_URL_GLOBAL = "https://api.minimax.io/v1/token_plan/remains"


def parse_minimax(data):
    base_resp = data.get("base_resp") or {}
    code = base_resp.get("status_code")
    if code not in (None, 0):
        msg = str(base_resp.get("status_msg") or "").strip()
        raise ValueError(f"MiniMax 接口错误 {code}：{msg}" if msg else f"MiniMax 接口错误 {code}")
    remains = [m for m in data.get("model_remains") or [] if isinstance(m, dict)]
    windows = []
    for item in remains:
        bucket = str(item.get("model_name") or "").strip()
        prefix = f"{bucket} · " if len(remains) > 1 and bucket else ""
        fields = (
            ("5 小时窗口", "current_interval_remaining_percent", "current_interval_usage_count", "current_interval_total_count", "end_time"),
            ("周额度", "current_weekly_remaining_percent", "current_weekly_usage_count", "current_weekly_total_count", "weekly_end_time"),
        )
        for label, pct_key, used_key, total_key, reset_key in fields:
            w = {"label": prefix + label, "used_ratio": None, "reset": item.get(reset_key)}
            pct, used, total = item.get(pct_key), item.get(used_key), item.get(total_key)
            try:
                # remaining_percent is authoritative; total_count can be pre-bonus.
                if pct is not None:
                    w["used_ratio"] = max(0.0, min(1.0, 1.0 - float(pct) / 100.0))
                elif total and float(total) > 0 and used is not None:
                    w["used_ratio"] = max(0.0, min(1.0, float(used) / float(total)))
                    w["used"], w["total"] = int(float(used)), int(float(total))
            except (TypeError, ValueError):
                pass
            if w["used_ratio"] is not None:
                windows.append(w)
    return {"kind": "quota", "windows": windows, "extras": [], "plan": None}


ADAPTERS = {
    "kimi-code": ("套餐额度", parse_kimi_code),
    "moonshot": ("开放平台余额", parse_moonshot_balance),
    "deepseek": ("余额", parse_deepseek),
    "zai": ("套餐额度", parse_zai),
    "minimax": ("套餐额度", parse_minimax),
}


# ---------- WorkBuddy (本机客户端登录态 + 积分接口) ----------

WORKBUDDY_RESOURCE_PATH = "/v2/billing/meter/get-user-resource"
WORKBUDDY_EXE_CANDIDATES = [
    "/Applications/WorkBuddy.app/Contents/MacOS/Electron",
    "/Applications/CodeBuddy.app/Contents/MacOS/Electron",
]

# 在 WorkBuddy 自带的 Electron 运行时里取 atRest 密钥并解开 $wbEncrypted 信封，
# 这样无需给本插件引入任何第三方解密依赖。算法与客户端一致：AES-256-GCM + AAD。
WORKBUDDY_DECRYPT_JS = r"""
const crypto = require('crypto');
const b = process._linkedBinding('electron_browser_workbuddy_storage');
const p = JSON.parse(b.loggerGet());
if (!p || typeof p.atRestSecretKey !== 'string') {
  process.stdout.write(JSON.stringify({ error: 'no atRestSecretKey' }));
  process.exit(0);
}
const key = crypto.createHash('sha256').update(p.atRestSecretKey, 'utf8').digest();
function aad(env) {
  const lp = (s) => {
    const buf = Buffer.from(s, 'utf8');
    const len = Buffer.alloc(4);
    len.writeUInt32BE(buf.length);
    return Buffer.concat([len, buf]);
  };
  const u32 = (n) => {
    const buf = Buffer.alloc(4);
    buf.writeUInt32BE(n);
    return buf;
  };
  return Buffer.concat([
    Buffer.from('WB-AAD\0', 'ascii'), Buffer.from([1]), lp('WBEV1'), lp('sym-v1'),
    u32(env.suite || 1), lp(env.keyId || ''), Buffer.from([2]), Buffer.from([0]), Buffer.from([0]),
  ]);
}
function open(encObj) {
  const env = JSON.parse(Buffer.from(encObj.envelope, 'base64').toString('utf8'));
  const d = crypto.createDecipheriv('aes-256-gcm', key, Buffer.from(env.nonce, 'base64'), { authTagLength: 16 });
  d.setAAD(aad(env));
  d.setAuthTag(Buffer.from(env.authTag, 'base64'));
  return Buffer.concat([d.update(Buffer.from(env.ciphertext, 'base64')), d.final()]).toString('utf8');
}
let input = '';
process.stdin.on('data', (c) => { input += c; });
process.stdin.on('end', () => {
  const payload = JSON.parse(input);
  const out = {};
  try { out.accessToken = open(payload.accessToken); } catch (e) { out.error = String(e); }
  process.stdout.write(JSON.stringify(out));
});
"""


def workbuddy_auth_file():
    override = os.environ.get("WORKBUDDY_AUTH_FILE")
    candidates = [override] if override else []
    home = Path.home()
    for name in ("workbuddy-desktop.info", "workbuddy-desktop-ai.info"):
        candidates.append(str(home / ".workbuddy" / "auth" / name))
        candidates.append(str(home / "Library" / "Application Support" / "CodeBuddyExtension" / "Data" / "Public" / "auth" / name))
    for cand in candidates:
        if cand and Path(cand).exists():
            return Path(cand)
    return None


def workbuddy_decrypt(envelope_obj):
    import subprocess
    exe = next((p for p in WORKBUDDY_EXE_CANDIDATES if Path(p).exists()), os.environ.get("WORKBUDDY_EXE"))
    if not exe:
        raise ValueError("本机 WorkBuddy 凭据已加密，且未找到 WorkBuddy 桌面端用于解密")
    env = {**os.environ, "ELECTRON_RUN_AS_NODE": "1"}
    proc = subprocess.run(
        [exe, "-e", WORKBUDDY_DECRYPT_JS],
        input=json.dumps({"accessToken": envelope_obj}),
        text=True, capture_output=True, env=env, timeout=20,
    )
    if proc.returncode != 0:
        raise ValueError("WorkBuddy 凭据解密进程执行失败")
    try:
        out = json.loads(proc.stdout)
    except ValueError:
        raise ValueError("WorkBuddy 凭据解密进程返回异常") from None
    token = out.get("accessToken")
    if not token:
        raise ValueError("WorkBuddy 凭据解密失败，请在桌面端重新登录后重试")
    return token


def workbuddy_credential(path):
    try:
        session = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        raise ValueError("无法读取 WorkBuddy 本机登录态文件") from None
    auth = session.get("auth") or session
    account = session.get("account") or {}
    token = auth.get("accessToken")
    if isinstance(token, dict) and token.get("$wbEncrypted") == 1:
        token = workbuddy_decrypt(token)
    if not isinstance(token, str) or not token:
        raise ValueError("WorkBuddy 本机登录态中没有可用凭据，请先登录桌面端")
    domain = auth.get("domain") or "www.workbuddy.cn"
    uid = account.get("uid") or account.get("uin") or ""
    expires_at = auth.get("expiresAt") or 0
    if expires_at and expires_at / 1000 <= datetime.now().timestamp() + REFRESH_MARGIN:
        raise ValueError("WorkBuddy 登录已过期，请打开 WorkBuddy 桌面端刷新登录后重试")
    return token, uid, domain


def parse_workbuddy(data):
    code = data.get("code")
    if code != 0:
        raise ValueError(f"WorkBuddy 接口错误 {code}：{data.get('msg') or ''}".rstrip("："))
    inner = ((data.get("data") or {}).get("Response") or {}).get("Data") or {}
    accounts = inner.get("Accounts") or []
    groups = {}
    total_remain = 0
    total_capacity = 0
    soonest = None
    for entry in accounts:
        if not isinstance(entry, dict):
            continue
        remain = entry.get("CycleCapacityRemain", entry.get("CapacityRemain")) or 0
        total = entry.get("CycleCapacitySize", entry.get("CapacitySize")) or 0
        try:
            remain, total = float(remain), float(total)
        except (TypeError, ValueError):
            continue
        total_remain += remain
        total_capacity += total
        raw_end = entry.get("DeductionEndTime") or entry.get("ExpiredTime") or entry.get("CycleEndTime")
        end = None
        if isinstance(raw_end, (int, float)) and raw_end > 0:
            end = raw_end * 1000 if raw_end < 1e12 else raw_end
        elif isinstance(raw_end, str) and raw_end.strip():
            try:
                end = datetime.fromisoformat(raw_end.strip().replace(" ", "T")).timestamp() * 1000
            except ValueError:
                end = None
        if remain > 0 and end and (soonest is None or end < soonest):
            soonest = end
        name = str(entry.get("PackageName") or entry.get("PackageCode") or "积分包")
        short = name.replace("Buddy AI", "").replace("个人", "").strip() or name
        g = groups.setdefault(short, {"remain": 0.0, "total": 0.0, "end": None})
        g["remain"] += remain
        g["total"] += total
        if remain > 0 and end and (g["end"] is None or end < g["end"]):
            g["end"] = end
    used = max(0.0, total_capacity - total_remain)
    used_ratio = (used / total_capacity) if total_capacity > 0 else None
    windows = [{
        "label": "剩余积分",
        "used_ratio": used_ratio,
        "used": int(used),
        "total": int(total_capacity),
        "reset": None,
    }] if total_capacity > 0 else []
    extras = []
    for name, g in sorted(groups.items(), key=lambda kv: -kv[1]["remain"]):
        if g["remain"] <= 0:
            continue
        line = f"{name} 剩余 {int(g['remain'])} / {int(g['total'])}"
        if g["end"]:
            line += f" · 最早 {fmt_time(g['end'])} 到期"
        extras.append(line)
    return {
        "kind": "quota",
        "windows": windows,
        "extras": extras,
        "plan": None,
        "credits_remain": int(total_remain),
        "credits_total": int(total_capacity),
    }


def query_workbuddy():
    result = {"name": "WorkBuddy", "display": "WorkBuddy", "adapter": "workbuddy", "ok": False, "error": None, "kind_label": "剩余积分"}
    path = workbuddy_auth_file()
    if not path:
        result["error"] = "未找到本机 WorkBuddy 登录态"
        return result
    try:
        token, uid, domain = workbuddy_credential(path)
        base = f"https://{domain}"
        headers = {
            "Accept": "application/json, text/plain, */*",
            "Content-Type": "application/json",
            "X-Requested-With": "XMLHttpRequest",
            "Origin": base,
            "Referer": f"{base}/",
            "Authorization": f"Bearer {token}",
            "X-Product": "SaaS",
            "X-Domain": domain,
        }
        headers["X-User-Id" if uid else "X-No-User-Id"] = uid or "1"
        headers["X-No-Enterprise-Id"] = "1"
        req = urllib.request.Request(
            f"{base}{WORKBUDDY_RESOURCE_PATH}",
            data=json.dumps({"PageNumber": 1, "PageSize": 100}).encode(),
            headers={**headers, "User-Agent": "llm-balance/0.1"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        result.update(parse_workbuddy(data))
        result["ok"] = True
    except urllib.error.HTTPError as e:
        result["error"] = f"HTTP {e.code}：请确认 WorkBuddy 桌面端登录有效"
    except (ConnectionError, ValueError, OSError, urllib.error.URLError) as e:
        result["error"] = str(e)
    return result


# ---------- Codex (ChatGPT 订阅额度) ----------

def codex_auth_file():
    home = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex")
    path = home / "auth.json"
    return path if path.exists() else None


def parse_codex(data):
    windows = []
    rate = data.get("rate_limit") or {}
    for key in ("primary_window", "secondary_window"):
        w = rate.get(key)
        if not isinstance(w, dict):
            continue
        seconds = w.get("limit_window_seconds") or 0
        if seconds >= 604800:
            label = "周额度"
        elif seconds >= 86400:
            label = f"{seconds // 86400} 天窗口"
        elif seconds >= 3600:
            label = f"{seconds // 3600} 小时窗口"
        else:
            label = f"{max(1, seconds // 60)} 分钟窗口"
        used = w.get("used_percent")
        reset_at = w.get("reset_at") or 0
        windows.append({
            "label": label,
            "used_ratio": (used / 100.0) if isinstance(used, (int, float)) else None,
            "reset": reset_at * 1000 if reset_at else None,
        })
    extras = []
    credits = data.get("credits") or {}
    if credits.get("has_credits") and credits.get("balance") not in (None, ""):
        extras.append(f"Credits {credits['balance']}")
    return {"kind": "quota", "windows": windows, "extras": extras, "plan": data.get("plan_type")}


def query_codex():
    result = {"name": "Codex", "display": "Codex", "adapter": "codex", "ok": False, "error": None, "kind_label": "套餐额度"}
    path = codex_auth_file()
    if not path:
        result["error"] = "未找到 Codex 登录态"
        return result
    try:
        auth = json.loads(path.read_text(encoding="utf-8"))
        tokens = auth.get("tokens") or {}
        token = tokens.get("access_token")
        if not token:
            result["error"] = "Codex 未使用 ChatGPT 账号登录"
            return result
        headers = {"Authorization": f"Bearer {token}", "Accept": "application/json", "User-Agent": "codex-cli/1.0"}
        if tokens.get("account_id"):
            headers["chatgpt-account-id"] = tokens["account_id"]
        data = http_get_json("https://chatgpt.com/backend-api/wham/usage", headers)
        result.update(parse_codex(data))
        result["ok"] = True
    except HttpError as e:
        result["error"] = "Codex 登录已过期，请在 Codex 中重新登录" if e.code == 401 else str(e)
    except (ConnectionError, ValueError, OSError) as e:
        result["error"] = str(e)
    return result


# ---------- Antigravity (反重力，本地 Language Server) ----------

def antigravity_listen_ports(pid):
    import subprocess
    try:
        out = subprocess.run(["lsof", "-iTCP", "-sTCP:LISTEN", "-P", "-a", "-p", str(pid)], capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    ports = []
    for m in re.finditer(r"(?:localhost|127\.0\.0\.1):(\d+)\s+\(LISTEN\)", out):
        port = int(m.group(1))
        if port not in ports:
            ports.append(port)
    return ports


def antigravity_csrf_tokens():
    # 新版 Antigravity 把 language server 的 CSRF token 写在客户端本地存储里。
    root = Path.home() / "Library" / "Application Support" / "Antigravity" / "Local Storage" / "leveldb"
    tokens = []
    try:
        files = sorted(root.glob("*.log"), key=lambda p: p.stat().st_mtime)
    except OSError:
        return tokens
    pattern = re.compile(rb"agy_session_csrf_token[\s\S]{0,12}?([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})")
    for path in files:
        try:
            raw = path.read_bytes()
        except OSError:
            continue
        for m in pattern.finditer(raw):
            token = m.group(1).decode()
            if token not in tokens:
                tokens.append(token)
    return list(reversed(tokens[-6:]))


def antigravity_server():
    import subprocess
    try:
        out = subprocess.run(["ps", "-ax", "-o", "pid,command"], capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    for line in out.splitlines():
        if "language_server" not in line or "antigravity" not in line.lower():
            continue
        try:
            pid = int(line.split(None, 1)[0])
        except (ValueError, IndexError):
            continue
        ports, tokens = [], []
        m = re.search(r"--extension_server_port[=\s]+(\d+)", line)
        c = re.search(r"--csrf_token[=\s]+([A-Za-z0-9_\-]+)", line)
        if m:
            base = int(m.group(1))
            ports = [base + 1, base]
        if c:
            tokens = [c.group(1)]
        if not ports:
            ports = antigravity_listen_ports(pid)
        if not tokens:
            tokens = antigravity_csrf_tokens()
        if ports and tokens:
            return ports, tokens
    return None


def antigravity_rpc(scheme, port, csrf):
    import ssl
    req = urllib.request.Request(
        f"{scheme}://127.0.0.1:{port}/exa.language_server_pb.LanguageServerService/GetUserStatus",
        data=b"{}",
        headers={
            "Content-Type": "application/json",
            "Accept": "application/json",
            "x-codeium-csrf-token": csrf,
            "User-Agent": "llm-balance/0.1",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=3, context=ssl._create_unverified_context()) as resp:
        return json.loads(resp.read().decode("utf-8"))


def parse_antigravity(data):
    us = data.get("userStatus") or data
    configs = (us.get("cascadeModelConfigData") or {}).get("clientModelConfigs") or []
    groups = {}
    for cfg in configs:
        if not isinstance(cfg, dict):
            continue
        quota = cfg.get("quotaInfo") or {}
        remaining = quota.get("remainingFraction")
        if remaining is None:
            continue
        label = str(cfg.get("label") or cfg.get("modelName") or cfg.get("model") or "模型")
        try:
            used_ratio = max(0.0, min(1.0, 1.0 - float(remaining)))
        except (TypeError, ValueError):
            continue
        reset = quota.get("resetTime")
        if isinstance(reset, (int, float)):
            reset = reset * 1000 if reset < 1e12 else reset
        # 同一模型系列的高/中/低档位共享额度，按系列聚合避免重复行。
        series = re.sub(r"\s*\((High|Medium|Low|XHigh|Max|Min)\)\s*$", "", label).strip() or label
        current = groups.get(series)
        if current is None or used_ratio > (current["used_ratio"] or 0):
            groups[series] = {"label": series, "used_ratio": used_ratio, "reset": reset}
    windows = sorted(groups.values(), key=lambda w: -(w["used_ratio"] or 0))
    extras = []
    status = us.get("planStatus") or {}
    for key, label in (("availablePromptCredits", "Prompt Credits"), ("availableFlowCredits", "Flow Credits")):
        if status.get(key) is not None:
            extras.append(f"{label} {status[key]}")
    plan = ((us.get("planStatus") or {}).get("planInfo") or {}).get("planName") or (us.get("planInfo") or {}).get("planName") or (us.get("plan") or {}).get("planName")
    return {"kind": "quota", "windows": windows, "extras": extras, "plan": plan}


def query_antigravity():
    result = {"name": "Antigravity", "display": "Antigravity", "adapter": "antigravity", "ok": False, "error": None, "kind_label": "套餐额度"}
    server = antigravity_server()
    if not server:
        result["error"] = "反重力未启动"
        return result
    ports, tokens = server
    for token in tokens[:4]:
        for port in ports[:3]:
            for scheme in ("http", "https"):
                try:
                    data = antigravity_rpc(scheme, port, token)
                    result.update(parse_antigravity(data))
                    result["ok"] = True
                    return result
                except Exception:
                    continue
    result["error"] = "无法连接反重力本地服务（认证或端口不匹配）"
    return result


def pick_adapter(provider):
    ptype = provider.get("type", "")
    host = urlparse(provider.get("base_url", "")).hostname or ""
    if ptype == "kimi":
        if not provider.get("oauth") and (host.endswith("moonshot.ai") or host.endswith("moonshot.cn")):
            return "moonshot"
        return "kimi-code"
    if host.endswith("deepseek.com"):
        return "deepseek"
    if host.endswith("z.ai") or host.endswith("bigmodel.cn"):
        return "zai"
    if host.endswith(("minimaxi.com", "minimax.io", "minimax.cn")) or provider.get("api_key", "").startswith("sk-cp-"):
        return "minimax"
    return None


def build_url(adapter, base_url):
    base = base_url.rstrip("/")
    if adapter == "kimi-code":
        return f"{base or 'https://api.kimi.com/coding/v1'}/usages"
    if adapter == "moonshot":
        return f"{base or 'https://api.moonshot.ai/v1'}/users/me/balance"
    if adapter == "deepseek":
        return f"{base[:-3] if base.endswith('/v1') else base or 'https://api.deepseek.com'}/user/balance"
    if adapter == "zai":
        host = urlparse(base).hostname or "api.z.ai"
        return f"https://{host}/api/monitor/usage/quota/limit"
    if adapter == "minimax":
        host = urlparse(base).hostname or ""
        if host.endswith("minimax.io"):
            return MINIMAX_URL_GLOBAL
        return MINIMAX_URL_CN
    return base


def fetch_minimax(base_url, headers):
    primary = build_url("minimax", base_url)
    fallback = MINIMAX_URL_GLOBAL if primary == MINIMAX_URL_CN else MINIMAX_URL_CN
    data = {}
    for url in (primary, fallback):
        data = http_get_json(url, headers)
        if (data.get("base_resp") or {}).get("status_code") not in (1004, 2049):
            break
    return data


def query_provider(home, provider):
    name = provider["name"]
    adapter = pick_adapter(provider)
    if provider.get("display_name"):
        display = provider["display_name"]
    elif name.startswith("managed:") and adapter == "kimi-code":
        display = "Kimi Code"
    else:
        display = name
    result = {"name": name, "display": display, "adapter": adapter, "ok": False, "error": None}
    if not adapter:
        host = urlparse(provider.get("base_url", "")).hostname or ""
        result["error"] = f"暂不支持该提供商（type={provider.get('type')}, host={host or '未设置'}）"
        return result
    kind_label, parser = ADAPTERS[adapter]
    api_key, oauth_meta, cred_path = resolve_credential(home, provider)
    if not api_key:
        if oauth_meta and oauth_meta.get("missing"):
            result["error"] = f"未找到 OAuth 凭据文件 credentials/{oauth_meta['missing']}.json，请先 /login"
        else:
            result["error"] = "未配置凭据（api_key / api_key_env / OAuth 均为空）"
        return result
    if cred_path and (oauth_meta.get("expires_at") or 0) <= datetime.now().timestamp() + REFRESH_MARGIN:
        renewed, detail = renew_oauth_via_local_server(home, cred_path)
        if not renewed:
            hint = "未找到运行中的 Kimi Code 桌面端" if detail.startswith("未找到") else f"本地服务未能续期（{detail}）"
            result["error"] = f"OAuth 登录已过期：{hint}，请确认桌面端网络正常或执行 /login"
            return result
        try:
            oauth_meta = json.loads(cred_path.read_text(encoding="utf-8"))
            api_key = oauth_meta.get("access_token")
        except (OSError, ValueError):
            api_key = None
        if not api_key:
            result["error"] = OAUTH_EXPIRED_HINT
            return result
    url = build_url(adapter, provider.get("base_url", ""))
    try:
        headers = {"Authorization": f"Bearer {api_key}"}
        data = fetch_minimax(provider.get("base_url", ""), headers) if adapter == "minimax" else http_get_json(url, headers)
        result.update(parser(data))
        result["ok"] = True
    except HttpError as e:
        result["error"] = OAUTH_EXPIRED_HINT if e.code == 401 else str(e)
    except (ConnectionError, ValueError) as e:
        result["error"] = str(e)
    result["kind_label"] = kind_label
    return result


def fetch_all(only=None):
    home = kimi_home()
    providers = parse_providers(home / "config.toml")
    if only:
        providers = {k: v for k, v in providers.items() if k in only or k.split("/")[-1] in only}
    include_workbuddy = not only or any(s.lower() == "workbuddy" for s in only)
    include_codex = not only or any(s.lower() == "codex" for s in only)
    include_ag = not only or any(s.lower() in ("antigravity", "ag") for s in only)
    with ThreadPoolExecutor(max_workers=6) as pool:
        futures = [pool.submit(query_provider, home, p) for p in providers.values()]
        if include_workbuddy and workbuddy_auth_file():
            futures.append(pool.submit(query_workbuddy))
        if include_codex and codex_auth_file():
            futures.append(pool.submit(query_codex))
        if include_ag and antigravity_server():
            futures.append(pool.submit(query_antigravity))
        return [f.result() for f in futures]


# ---------- rendering ----------

def fmt_time(value):
    if value is None:
        return ""
    try:
        if isinstance(value, (int, float)):
            dt = datetime.fromtimestamp(value / 1000 if value > 1e11 else value)
        else:
            dt = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
        if dt.tzinfo is not None:
            dt = dt.astimezone()
        return dt.strftime("%m-%d %H:%M")
    except (ValueError, OverflowError, OSError):
        return str(value)


def bar(ratio, width=BAR_WIDTH):
    if ratio is None:
        return ""
    filled = round(max(0.0, min(1.0, float(ratio))) * width)
    return "█" * filled + "░" * (width - filled)


def stacked_bar(segments, width):
    total = sum(s["ratio"] for s in segments)
    filled = round(max(0.0, min(1.0, total)) * width)
    marks = ["█", "▓", "▒"]
    out = ""
    for index, segment in enumerate(segments):
        share = round(filled * segment["ratio"] / total) if total else 0
        out += marks[index % len(marks)] * share
    return out + "░" * max(0, width - len(out))


def segment_caption(segments):
    return " · ".join(f"{s['label']} {s['ratio'] * 100:.2f}%" for s in segments)


def render_window(w, compact=False):
    ratio = w.get("used_ratio")
    segments = w.get("segments") or []
    if compact:
        parts = [w["label"], stacked_bar(segments, 10) if segments else bar(ratio, 10)]
        if segments:
            parts.append(segment_caption(segments))
        elif ratio is not None:
            parts.append(f"{ratio * 100:.1f}%")
        if w.get("used") is not None and w.get("total") is not None:
            parts.append(f"{w['used']}/{w['total']}")
        reset = fmt_time(w.get("reset"))
        if reset:
            parts.append(f"重置 {reset}")
        return "  ".join(parts)
    parts = [f"  {w['label']:<10}"]
    if segments:
        parts.append(f"{stacked_bar(segments, BAR_WIDTH)} 已用 {ratio * 100:.1f}%  {segment_caption(segments)}")
    else:
        b = bar(ratio)
        if b:
            parts.append(f"{b} 已用 {ratio * 100:5.1f}%")
    if w.get("used") is not None and w.get("total") is not None:
        parts.append(f"已用 {w['used']}/{w['total']}")
    reset = fmt_time(w.get("reset"))
    if reset:
        parts.append(f"重置 {reset}")
    return "  ".join(parts)


def render(results, compact=False):
    lines = []
    for r in results:
        title = f"{r['display']} ({r['name']})"
        if not r["ok"]:
            lines.append(f"✗ {title}")
            lines.append(f"  错误: {r['error']}")
            lines.append("")
            continue
        if compact:
            header = f"✓ {r['display']}  [{r['kind_label']}" + (f" · {r['plan']}]" if r.get("plan") else "]")
        else:
            header = f"✓ {title}  [{r['kind_label']}]"
            if r.get("plan"):
                header += f" 套餐: {r['plan']}"
        lines.append(header)
        for w in r.get("windows") or []:
            lines.append(render_window(w, compact))
        for b in r.get("balances") or []:
            amount = f"{b['currency']} {float(b['total']):.2f}" if b.get("total") is not None else "未知"
            detail = f"（充值 {b['topped_up']} / 赠送 {b['granted']}）" if b.get("granted") is not None else ""
            lines.append((f"{amount}{detail}" if compact else f"  可用余额 {amount} {detail}").rstrip())
        for extra in r.get("extras") or []:
            lines.append(extra if compact else f"  {extra}")
        if not r.get("windows") and not r.get("balances") and not r.get("extras"):
            lines.append("（接口未返回任何额度 / 余额字段）" if compact else "  （接口未返回任何额度 / 余额字段）")
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


SHORT_LABELS = {"kimi-code": "K", "deepseek": "D", "zai": "Z", "moonshot": "MS", "minimax": "M", "workbuddy": "WB", "codex": "C", "antigravity": "AG"}
LEVEL_RANK = {"ok": 0, "warn": 1, "err": 2, "crit": 3}


def summarize(results):
    """Compact menu-bar title split into per-provider segments, each with its own level.

    Returns (title, overall_level, segments). Segments let the menu bar colour each
    provider independently: "ok" follows the system colour, "warn" / "err" / "crit"
    escalate. Separators carry the level "sep".
    """
    parts, level = [], "ok"

    def bump(new):
        nonlocal level
        if LEVEL_RANK[new] > LEVEL_RANK[level]:
            level = new

    for r in results:
        short = SHORT_LABELS.get(r.get("adapter"), "?")
        if not r["ok"]:
            parts.append((f"{short} !", "err"))
            bump("err")
            continue
        if r.get("adapter") == "workbuddy":
            remain = r.get("credits_remain")
            total = r.get("credits_total") or 0
            if remain is None:
                parts.append((short, "ok"))
                continue
            ratio = (remain / total) if total else None
            seg_level = "ok" if ratio is None else ("crit" if ratio < 0.10 else "warn" if ratio < 0.30 else "ok")
            parts.append((f"{short} {remain}", seg_level))
            bump(seg_level)
            continue
        if r.get("windows"):
            ratios = [w.get("used_ratio") for w in r["windows"] if w.get("used_ratio") is not None]
            if not ratios:
                parts.append((short, "ok"))
                continue
            remaining = max(0.0, 1.0 - max(ratios))
            seg_level = "crit" if remaining < 0.10 else "warn" if remaining < 0.30 else "ok"
            parts.append((f"{short} {round(remaining * 100)}%", seg_level))
            bump(seg_level)
            continue
        amounts = [float(b["total"]) for b in r.get("balances") or [] if b.get("total") is not None]
        if not amounts:
            parts.append((short, "ok"))
            continue
        amount = sum(amounts)
        seg_level = "crit" if amount < 10 else "warn" if amount < 100 else "ok"
        prefix = f"{short} " if short else ""
        parts.append((f"{prefix}¥{amount:.0f}" if amount >= 100 else f"{prefix}¥{amount:.1f}", seg_level))
        bump(seg_level)

    segments = []
    for index, (text, seg_level) in enumerate(parts):
        if index:
            segments.append({"text": " · ", "level": "sep"})
        segments.append({"text": text, "level": seg_level})
    return "".join(s["text"] for s in segments), level, segments


def main():
    ap = argparse.ArgumentParser(description="查看 Kimi Code 已配置提供商的余额 / 套餐额度")
    ap.add_argument("--json", action="store_true", help="输出 JSON（含菜单栏用的 title / status / text）")
    ap.add_argument("--provider", action="append", default=[], help="只查询指定提供商（可重复）")
    args = ap.parse_args()
    results = fetch_all(args.provider or None)
    if args.json:
        title, status, segments = summarize(results)
        print(json.dumps({"title": title, "status": status, "segments": segments, "text": render(results, compact=True) if results else "", "results": results}, ensure_ascii=False, indent=2))
    elif not results:
        print("没有在 config.toml 里找到任何提供商")
        sys.exit(1)
    else:
        sys.stdout.write(render(results))


if __name__ == "__main__":
    main()
