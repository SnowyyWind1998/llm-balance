import json

payload = {
    "title": "K 75% · D ¥88 · C 50%",
    "status": "ok",
    "segments": [
        {"text": "K 75%", "level": "ok"},
        {"text": " · ", "level": "sep"},
        {"text": "D ¥88", "level": "ok"},
        {"text": " · ", "level": "sep"},
        {"text": "C 50%", "level": "ok"},
    ],
    "text": "Kimi Code 75%\nDeepSeek ¥88\nCodex 50%\n",
    "results": [
        {
            "name": "kimi-code",
            "display": "Kimi Code",
            "adapter": "kimi",
            "ok": True,
            "error": None,
            "kind_label": "套餐额度",
            "plan": "Pro",
            "windows": [{"label": "5 小时窗口", "used_ratio": 0.25, "used": 25, "total": 100, "reset": None, "segments": None}],
            "balances": None,
            "extras": None,
        },
        {
            "name": "deepseek",
            "display": "DeepSeek",
            "adapter": "deepseek",
            "ok": True,
            "error": None,
            "kind_label": "账户余额",
            "plan": None,
            "windows": None,
            "balances": [{"currency": "CNY", "total": "88.0", "granted": "8.0", "topped_up": "80.0"}],
            "extras": None,
        },
        {
            "name": "codex",
            "display": "Codex",
            "adapter": "codex",
            "ok": True,
            "error": None,
            "kind_label": "套餐额度",
            "plan": "Plus",
            "windows": [{"label": "周额度", "used_ratio": 0.5, "used": 50, "total": 100, "reset": None, "segments": None}],
            "balances": None,
            "extras": None,
        },
    ],
}
print(json.dumps(payload, ensure_ascii=False))
