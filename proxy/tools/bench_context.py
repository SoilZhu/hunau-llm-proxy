#!/usr/bin/env python3
"""Benchmark HUNAU LLM context window (Needle-in-a-Haystack) and streaming
output speed vs. context length through the local hunau_llm_proxy.

Usage:
  python3 tools/bench_context.py --api-key sk-hunau-local
  python3 tools/bench_context.py --api-key sk-hunau-local --chunk-chars 10000 --max-rounds 30 --lang en
"""

from __future__ import annotations

import argparse
import csv
import json
import random
import sys
import time
import urllib.error
import urllib.request
from dataclasses import asdict, dataclass
from pathlib import Path


@dataclass
class RoundResult:
    round_idx: int
    context_chars: int
    context_est_tokens: int
    ttft_s: float
    gen_s: float
    total_s: float
    output_chars: int
    output_est_tokens: int
    chars_per_s: float
    tok_per_s: float
    needle_ok: bool
    error: str = ""
    reply_preview: str = ""


def is_cjk(ch: str) -> bool:
    code = ord(ch)
    return (
        0x4E00 <= code <= 0x9FFF
        or 0x3400 <= code <= 0x4DBF
        or 0x3000 <= code <= 0x303F
        or 0xFF00 <= code <= 0xFFEF
    )


def estimate_tokens(text: str) -> int:
    if not text:
        return 0
    cjk = sum(1 for c in text if is_cjk(c))
    other = len(text) - cjk
    return max(1, int((cjk * 1.3 + other / 3.8) + 0.999))


def make_filler(lang: str, target_chars: int) -> str:
    if lang == "zh":
        unit = "这是一段用于测试长上下文窗口与输出速度的中文填充文本，不包含任何有用信息。"
    elif lang == "code":
        unit = (
            "def compute_item(x: int, y: int) -> int:\n"
            "    total = (x * 3 + y * 7) % 1000\n"
            "    return total if total > 0 else -total\n\n"
        )
    else:
        unit = (
            "The quick brown fox jumps over the lazy dog while sensors log "
            "ambient temperature and pressure readings across sector seven. "
        )
    repeats = target_chars // len(unit) + 1
    return (unit * repeats)[:target_chars]


def stream_chat(
    url: str,
    api_key: str,
    model: str,
    messages: list[dict[str, str]],
    timeout_s: float,
) -> tuple[str, float, float, float]:
    """Returns (full_text, ttft_s, gen_s, total_s)."""
    payload = json.dumps(
        {
            "model": model,
            "stream": True,
            "messages": messages,
        }
    ).encode("utf-8")

    headers = {"Content-Type": "application/json"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"

    req = urllib.request.Request(url, data=payload, headers=headers, method="POST")
    t_start = time.perf_counter()
    t_first: float | None = None
    parts: list[str] = []

    with urllib.request.urlopen(req, timeout=timeout_s) as resp:
        for raw_line in resp:
            line = raw_line.decode("utf-8", errors="replace").strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if not data or data == "[DONE]":
                break
            try:
                obj = json.loads(data)
            except json.JSONDecodeError:
                continue
            if "error" in obj:
                raise RuntimeError(str(obj["error"]))
            choices = obj.get("choices") or []
            if not choices:
                continue
            delta = choices[0].get("delta") or {}
            piece = (delta.get("reasoning_content") or "") + (delta.get("content") or "")
            if piece:
                if t_first is None:
                    t_first = time.perf_counter()
                parts.append(piece)

    t_end = time.perf_counter()
    total_s = t_end - t_start
    ttft_s = (t_first - t_start) if t_first is not None else total_s
    gen_s = (t_end - t_first) if t_first is not None else 0.0
    return "".join(parts), ttft_s, gen_s, total_s


def print_ascii_chart(results: list[RoundResult]) -> None:
    valid = [r for r in results if not r.error and r.gen_s > 0]
    if not valid:
        return
    max_speed = max(r.tok_per_s for r in valid) or 1.0
    print("\n=== Output Speed (est. tok/s) vs Context (est. tokens) ===")
    for r in valid:
        bar_len = int((r.tok_per_s / max_speed) * 36)
        status = "OK " if r.needle_ok else "MISS"
        print(
            f"R{r.round_idx:02d} {r.context_est_tokens:6d} tok | "
            f"{'#' * bar_len:<36} {r.tok_per_s:5.1f} tok/s  TTFT={r.ttft_s:4.2f}s  [{status}]"
        )


def save_plot(results: list[RoundResult], output_png: Path) -> bool:
    try:
        import matplotlib.pyplot as plt
    except ImportError:
        print(
            "\n[INFO] matplotlib not installed; skipped PNG plot "
            "(install with `pip install matplotlib` to generate charts)."
        )
        return False

    valid = [r for r in results if not r.error]
    if not valid:
        return False

    xs = [r.context_est_tokens / 1000.0 for r in valid]  # K tokens
    speeds = [r.tok_per_s for r in valid]
    ttfts = [r.ttft_s for r in valid]
    ok_x = [x for x, r in zip(xs, valid) if r.needle_ok]
    ok_y = [y for y, r in zip(speeds, valid) if r.needle_ok]
    miss_x = [x for x, r in zip(xs, valid) if not r.needle_ok]
    miss_y = [y for y, r in zip(speeds, valid) if not r.needle_ok]

    fig, (ax1, ax2) = plt.subplots(2, 1, figsize=(9, 7), sharex=True)

    ax1.plot(xs, speeds, color="#2563eb", linewidth=1.8, alpha=0.8, label="est. tok/s")
    if ok_x:
        ax1.scatter(ok_x, ok_y, color="#16a34a", s=42, zorder=4, label="Needle OK")
    if miss_x:
        ax1.scatter(miss_x, miss_y, color="#dc2626", marker="x", s=64, zorder=5, label="Needle LOST")
    ax1.set_ylabel("Output Speed (est. tok/s)")
    ax1.set_title("HUNAU LLM: Output Speed & TTFT vs. Context Length")
    ax1.grid(True, linestyle="--", alpha=0.35)
    ax1.legend(loc="best")

    ax2.plot(xs, ttfts, color="#ea580c", linewidth=1.8, marker="o", markersize=4, label="TTFT (s)")
    ax2.set_xlabel("Cumulative Context Length (K est. tokens)")
    ax2.set_ylabel("TTFT (seconds)")
    ax2.grid(True, linestyle="--", alpha=0.35)
    ax2.legend(loc="best")

    plt.tight_layout()
    plt.savefig(output_png, dpi=150)
    plt.close(fig)
    print(f"\n[OK] Saved chart to {output_png}")
    return True


def main() -> int:
    parser = argparse.ArgumentParser(description="Benchmark context window & output speed.")
    parser.add_argument("--url", default="http://127.0.0.1:8787/v1/chat/completions")
    parser.add_argument("--api-key", default="sk-hunau-local")
    parser.add_argument("--model", default="hunau-llm")
    parser.add_argument("--chunk-chars", type=int, default=8000)
    parser.add_argument("--max-rounds", type=int, default=40)
    parser.add_argument("--lang", choices=["en", "zh", "code"], default="en")
    parser.add_argument("--timeout", type=float, default=120.0)
    parser.add_argument("--stop-on-miss", type=int, default=2, help="Stop after N consecutive needle misses.")
    parser.add_argument("--out-dir", default="bench_out")
    args = parser.parse_args()

    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    needle = f"NEEDLE-{random.randint(100000, 999999)}"
    print(f"Starting benchmark: needle={needle}, lang={args.lang}, chunk={args.chunk_chars} chars, max_rounds={args.max_rounds}")
    print(f"Target: {args.url} (model={args.model})\n")

    results: list[RoundResult] = []
    messages: list[dict[str, str]] = [
        {
            "role": "user",
            "content": f"请记住这个暗号：{needle}。现在先回复“已记住 {needle}”。",
        }
    ]

    try:
        reply, ttft_s, gen_s, total_s = stream_chat(
            args.url, args.api_key, args.model, messages, args.timeout
        )
    except Exception as exc:
        print(f"Round 0 failed: {exc}", file=sys.stderr)
        return 1

    messages.append({"role": "assistant", "content": reply})
    ctx_chars = sum(len(m["content"]) for m in messages)
    print(f"R00: ctx={ctx_chars:6d} chars (~{estimate_tokens(messages[0]['content']):5d} tok) seed reply={reply.strip()!r}")

    consecutive_misses = 0
    for r in range(1, args.max_rounds + 1):
        pad = make_filler(args.lang, args.chunk_chars)
        prompt = (
            f"{pad}\n\n"
            "忽略上面填充文本。请完成两件事：\n"
            "1) 第一行写：暗号=你第1轮记住的暗号；\n"
            "2) 接着用中文写一段约180到220字的计算机网络简短科普（用于测输出速度）。"
        )
        messages.append({"role": "user", "content": prompt})
        ctx_chars = sum(len(m["content"]) for m in messages)
        ctx_est_tokens = sum(estimate_tokens(m["content"]) for m in messages)

        try:
            reply, ttft_s, gen_s, total_s = stream_chat(
                args.url, args.api_key, args.model, messages, args.timeout
            )
            out_chars = len(reply)
            out_est_tokens = estimate_tokens(reply)
            chars_per_s = out_chars / gen_s if gen_s > 0 else 0.0
            tok_per_s = out_est_tokens / gen_s if gen_s > 0 else 0.0
            needle_ok = needle in reply
            res = RoundResult(
                round_idx=r,
                context_chars=ctx_chars,
                context_est_tokens=ctx_est_tokens,
                ttft_s=round(ttft_s, 3),
                gen_s=round(gen_s, 3),
                total_s=round(total_s, 3),
                output_chars=out_chars,
                output_est_tokens=out_est_tokens,
                chars_per_s=round(chars_per_s, 2),
                tok_per_s=round(tok_per_s, 2),
                needle_ok=needle_ok,
                reply_preview=reply.replace("\n", " ")[:60],
            )
            messages.append({"role": "assistant", "content": reply})
            results.append(res)
            tag = "OK  " if needle_ok else "MISS"
            print(
                f"R{r:02d}: ctx={ctx_chars:6d} chars (~{ctx_est_tokens:6d} tok) | "
                f"TTFT={ttft_s:4.2f}s speed={tok_per_s:5.1f} tok/s ({chars_per_s:5.1f} ch/s) | "
                f"[{tag}] {res.reply_preview!r}"
            )
            if needle_ok:
                consecutive_misses = 0
            else:
                consecutive_misses += 1
                if consecutive_misses >= args.stop_on_miss:
                    print(f"\nStopped after {consecutive_misses} consecutive needle misses.")
                    break
        except (urllib.error.URLError, TimeoutError, RuntimeError, Exception) as exc:
            res = RoundResult(
                round_idx=r,
                context_chars=ctx_chars,
                context_est_tokens=ctx_est_tokens,
                ttft_s=0.0,
                gen_s=0.0,
                total_s=0.0,
                output_chars=0,
                output_est_tokens=0,
                chars_per_s=0.0,
                tok_per_s=0.0,
                needle_ok=False,
                error=str(exc),
            )
            results.append(res)
            print(f"R{r:02d}: ctx={ctx_chars:6d} chars (~{ctx_est_tokens:6d} tok) | ERROR: {exc}")
            break

    json_path = out_dir / "bench_results.json"
    csv_path = out_dir / "bench_results.csv"
    png_path = out_dir / "bench_context_speed.png"

    json_path.write_text(json.dumps([asdict(r) for r in results], ensure_ascii=False, indent=2), encoding="utf-8")
    with csv_path.open("w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=list(RoundResult.__dataclass_fields__.keys()))
        writer.writeheader()
        for r in results:
            writer.writerow(asdict(r))

    ok_rounds = [r for r in results if r.needle_ok]
    if ok_rounds:
        best = max(ok_rounds, key=lambda r: r.context_est_tokens)
        print(
            f"\nMax verified context (needle OK): {best.context_chars} chars "
            f"(~{best.context_est_tokens} est. tokens) at round {best.round_idx}"
        )

    print_ascii_chart(results)
    save_plot(results, png_path)
    print(f"[OK] Saved data to {json_path} and {csv_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
