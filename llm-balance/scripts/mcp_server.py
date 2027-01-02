#!/usr/bin/env python3
"""Minimal MCP stdio server exposing get_balances. Stdlib only."""
import json
import sys
import traceback
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import balance  # noqa: E402

SERVER_NAME = "llm-balance"
SERVER_VERSION = "0.6.0"

TOOLS = [{
    "name": "get_balances",
    "description": (
        "查询 Kimi Code 中所有已配置提供商的余额与套餐额度：Kimi Code 订阅的 5 小时 / 7 天窗口用量、重置时间和加油包余额，"
        "DeepSeek 账户余额，Z.AI Coding Plan 的 5 小时 / 月度额度，Moonshot 开放平台余额，MiniMax Token Plan 的 5 小时 / 周窗口剩余额度，"
        "以及本机 WorkBuddy 客户端的剩余积分、Codex（ChatGPT 订阅）的 5 小时 / 周窗口额度和 Antigravity（反重力）各模型系列的剩余额度。"
        "用户问「余额」「额度还剩多少」「套餐用了多少」「quota」「积分」时调用。只读，不会暴露任何密钥。"
    ),
    "inputSchema": {
        "type": "object",
        "properties": {
            "providers": {
                "type": "array",
                "items": {"type": "string"},
                "description": "可选，只查询这些提供商（config.toml 中 [providers.<name>] 的 name，可省略）",
            }
        },
    },
}]


def send(msg):
    sys.stdout.write(json.dumps(msg, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def handle(name, args):
    if name == "get_balances":
        only = args.get("providers") or None
        results = balance.fetch_all(only)
        if not results:
            return {"content": [{"type": "text", "text": "没有在 config.toml 里找到任何提供商"}], "isError": True}
        failed = [r for r in results if not r["ok"]]
        text = balance.render(results)
        if failed:
            text += "\nJSON:\n" + json.dumps(results, ensure_ascii=False)
        return {"content": [{"type": "text", "text": text}], "isError": bool(failed) and all(not r["ok"] for r in results)}
    raise ValueError(f"unknown tool: {name}")


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        method = msg.get("method")
        msg_id = msg.get("id")
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": msg_id, "result": {
                "protocolVersion": (msg.get("params") or {}).get("protocolVersion", "2024-11-05"),
                "capabilities": {"tools": {}},
                "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
            }})
        elif method == "ping":
            send({"jsonrpc": "2.0", "id": msg_id, "result": {}})
        elif method == "tools/list":
            send({"jsonrpc": "2.0", "id": msg_id, "result": {"tools": TOOLS}})
        elif method == "tools/call":
            params = msg.get("params") or {}
            try:
                result = handle(params.get("name"), params.get("arguments") or {})
            except Exception as e:  # noqa: BLE001
                traceback.print_exc(file=sys.stderr)
                result = {"content": [{"type": "text", "text": f"工具执行失败: {e}"}], "isError": True}
            send({"jsonrpc": "2.0", "id": msg_id, "result": result})
        elif msg_id is not None:
            send({"jsonrpc": "2.0", "id": msg_id, "error": {"code": -32601, "message": f"method not found: {method}"}})


if __name__ == "__main__":
    main()
