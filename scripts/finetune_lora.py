#!/usr/bin/env python3
"""
Local Apple Silicon MLX LoRA fine-tuning helper for Parrot personal voice adaptation.

Reads `~/.config/parrot/samples/manifest.jsonl` (collected locally when
"Save audio + transcripts locally for LoRA fine-tuning" is enabled in Parrot Settings),
prepares a Qwen3-ASR training dataset (with optional vocabulary context biasing augmentation),
and runs MLX LoRA fine-tuning + weight fusion into a local model folder that can be
loaded directly in Parrot -> Settings -> Models -> Custom Local Qwen3-ASR Model.

Usage:
  python3 scripts/finetune_lora.py \
    --manifest ~/.config/parrot/samples/manifest.jsonl \
    --base-model mlx-community/Qwen3-ASR-1.7B-bf16 \
    --output ~/.config/parrot/models/qwen3-asr-personal

Dry-run dataset inspection (no MLX dependencies required):
  python3 scripts/finetune_lora.py --manifest ~/.config/parrot/samples/manifest.jsonl --dry-run
"""

from __future__ import annotations

import argparse
import json
import os
import random
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any


def load_records(manifest_path: Path, verified_only: bool, min_sec: float, max_sec: float) -> list[dict[str, Any]]:
    if not manifest_path.exists():
        raise FileNotFoundError(f"Manifest not found: {manifest_path}")
    base_dir = manifest_path.parent
    records: list[dict[str, Any]] = []
    for line_no, raw_line in enumerate(manifest_path.read_text(encoding="utf-8").splitlines(), start=1):
        raw_line = raw_line.strip()
        if not raw_line:
            continue
        try:
            rec = json.loads(raw_line)
        except json.JSONDecodeError as exc:
            print(f"[warn] Skipping malformed line {line_no}: {exc}", file=sys.stderr)
            continue
        if verified_only and not rec.get("verified", False):
            continue
        audio_rel = rec.get("audio", "")
        audio_path = (base_dir / audio_rel).resolve()
        text = (rec.get("text") or "").strip()
        duration = float(rec.get("durationSeconds") or 0.0)
        if not audio_path.exists() or not text:
            continue
        if duration and (duration < min_sec or duration > max_sec):
            continue
        rec["audio_path"] = str(audio_path)
        rec["text"] = text
        records.append(rec)
    return records


def build_context_prompt(record: dict[str, Any], vocab_pool: list[str], rng: random.Random) -> str:
    """
    Constructs a realistic context prompt mixing terms that appear in the target transcript
    with random distractor terms from the user's vocabulary so LoRA improves context-following
    without causing false positives.
    """
    text_lower = record["text"].lower()
    rec_vocab = list(record.get("vocabulary") or [])
    pool = list(dict.fromkeys(rec_vocab + vocab_pool))
    hits = [w for w in pool if len(w) >= 3 and w.lower() in text_lower]
    distractors = [w for w in pool if w not in hits]
    rng.shuffle(distractors)
    chosen = hits[:12] + distractors[: max(4, 16 - len(hits[:12]))]
    rng.shuffle(chosen)
    return ", ".join(chosen)


def write_prepared_dataset(
    records: list[dict[str, Any]],
    work_dir: Path,
    include_context: bool,
    val_ratio: float,
    seed: int,
) -> tuple[Path, Path]:
    rng = random.Random(seed)
    shuffled = list(records)
    rng.shuffle(shuffled)

    vocab_pool: list[str] = []
    for r in records:
        for w in r.get("vocabulary") or []:
            if w not in vocab_pool:
                vocab_pool.append(w)

    val_count = max(1, int(len(shuffled) * val_ratio)) if len(shuffled) >= 10 else 0
    val_records = shuffled[:val_count]
    train_records = shuffled[val_count:]

    work_dir.mkdir(parents=True, exist_ok=True)
    train_file = work_dir / "train.jsonl"
    val_file = work_dir / "valid.jsonl"

    def emit(items: list[dict[str, Any]], path: Path) -> None:
        with path.open("w", encoding="utf-8") as fh:
            for rec in items:
                entry = {
                    "audio": rec["audio_path"],
                    "text": rec["text"],
                    "language": rec.get("language") or "",
                    "context": build_context_prompt(rec, vocab_pool, rng) if include_context else "",
                }
                fh.write(json.dumps(entry, ensure_ascii=False) + "\n")

    emit(train_records, train_file)
    emit(val_records, val_file)
    return train_file, val_file


def main() -> int:
    parser = argparse.ArgumentParser(description="Fine-tune Qwen3-ASR locally with MLX LoRA for Parrot.")
    parser.add_argument(
        "--manifest",
        default="~/.config/parrot/samples/manifest.jsonl",
        help="Path to Parrot local sample manifest.jsonl",
    )
    parser.add_argument(
        "--base-model",
        default="mlx-community/Qwen3-ASR-1.7B-bf16",
        help="Base Qwen3-ASR MLX HuggingFace repo ID or local path",
    )
    parser.add_argument(
        "--output",
        default="~/.config/parrot/models/qwen3-asr-personal",
        help="Output directory for fused MLX model weights",
    )
    parser.add_argument("--verified-only", action="store_true", help="Use only user-corrected/verified samples")
    parser.add_argument("--no-context", action="store_true", help="Disable vocabulary context prompt augmentation")
    parser.add_argument("--min-sec", type=float, default=0.5, help="Minimum audio clip duration in seconds")
    parser.add_argument("--max-sec", type=float, default=30.0, help="Maximum audio clip duration in seconds")
    parser.add_argument("--val-ratio", type=float, default=0.1, help="Validation split fraction")
    parser.add_argument("--iters", type=int, default=200, help="LoRA training iterations")
    parser.add_argument("--rank", type=int, default=16, help="LoRA rank")
    parser.add_argument("--lr", type=float, default=1e-4, help="Learning rate")
    parser.add_argument("--seed", type=int, default=42, help="Random seed")
    parser.add_argument("--dry-run", action="store_true", help="Validate & prepare dataset without launching training")
    args = parser.parse_args()

    manifest_path = Path(os.path.expanduser(args.manifest)).resolve()
    output_dir = Path(os.path.expanduser(args.output)).resolve()
    work_dir = output_dir.parent / f".{output_dir.name}-work"

    records = load_records(manifest_path, args.verified_only, args.min_sec, args.max_sec)
    verified_count = sum(1 for r in records if r.get("verified"))
    total_sec = sum(float(r.get("durationSeconds") or 0.0) for r in records)
    print(f"Loaded {len(records)} samples ({verified_count} verified, {total_sec / 60.0:.1f} min total) from {manifest_path}")

    if len(records) < 10:
        print(
            "Recommended minimum is 30-50+ samples (~10-30 min of speech) for noticeable accent/domain gains.",
            file=sys.stderr,
        )
    if not records:
        print("No valid samples available. Enable local sample collection in Parrot -> Settings -> Models first.", file=sys.stderr)
        return 1

    train_file, val_file = write_prepared_dataset(
        records=records,
        work_dir=work_dir,
        include_context=not args.no_context,
        val_ratio=args.val_ratio,
        seed=args.seed,
    )
    print(f"Prepared dataset:\n  train: {train_file}\n  valid: {val_file}")

    if args.dry_run:
        print("Dry-run complete. Inspect the prepared JSONL files above before training.")
        return 0

    # Check for mlx_audio / mlx_tune CLI availability.
    trainer = shutil.which("mlx_audio.stt.lora") or shutil.which("mlx-tune")
    if not trainer:
        print(
            "\nLocal MLX ASR LoRA trainer not found in PATH.\n"
            "Install an Apple Silicon MLX Qwen3-ASR LoRA runner in a virtualenv, e.g.:\n"
            "  pip install -U mlx mlx-audio mlx-lm\n"
            "Then run LoRA training on the prepared dataset:\n"
            f"  train={train_file}\n"
            f"  valid={val_file}\n"
            f"  base={args.base_model}\n"
            f"  out={output_dir}\n"
            "Once fused weights (config.json + *.safetensors) are in the output directory,\n"
            "select it in Parrot -> Settings -> Models -> Custom Local Qwen3-ASR Model.",
            file=sys.stderr,
        )
        return 2

    adapter_dir = work_dir / "adapters"
    cmd = [
        trainer,
        "--model", args.base_model,
        "--train-data", str(train_file),
        "--val-data", str(val_file),
        "--adapter-path", str(adapter_dir),
        "--iters", str(args.iters),
        "--lora-rank", str(args.rank),
        "--learning-rate", str(args.lr),
        "--fuse-output", str(output_dir),
    ]
    print("Running:", " ".join(cmd))
    return subprocess.call(cmd)


if __name__ == "__main__":
    raise SystemExit(main())
