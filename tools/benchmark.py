"""WER и CER на FLEURS (dev, kk_kz и ru_ru) для каждого варианта точности энкодера.

Распознавание: эталонный Python-код GigaAM через ONNX (полный контекст, язык передаётся явно и `auto`).
Сравнение по голове raw после нормализации (нижний регистр, без пунктуации, ё→е).
Результат дописывается в REPORT.md (раздел «Качество») и печатается.

Запуск: tools/.venv/bin/python tools/benchmark.py [--count 50] [--variants fp32 fp16 int8]
"""

import argparse
import json
import platform
import subprocess
import time
from pathlib import Path

import torch

from common import OUT, TOOLS, fleurs, load_sessions, read_wave, wer_cer
from make_golden import full_context

REPORT = TOOLS.parent / "REPORT.md"
MARK_BEGIN = "<!-- benchmark:begin -->"
MARK_END = "<!-- benchmark:end -->"


def machine():
    chip = subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"], capture_output=True, text=True).stdout.strip()
    mem = int(subprocess.run(["sysctl", "-n", "hw.memsize"], capture_output=True, text=True).stdout) / 2**30
    return f"{chip}, {mem:.0f} ГБ, macOS {platform.mac_ver()[0]}"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", default=str(OUT))
    parser.add_argument("--count", type=int, default=50)
    parser.add_argument("--variants", nargs="*")
    args = parser.parse_args()
    torch.set_grad_enabled(False)
    manifest = json.loads((Path(args.model) / "manifest.json").read_text())
    variants = args.variants or [v for v in ("fp32", "fp16", "int8") if v in manifest["encoder"]["variants"]]
    data = {"kk": fleurs("kk_kz", args.count), "ru": fleurs("ru_ru", args.count)}
    waves = {lang: [read_wave(p) for _, p, _ in items] for lang, items in data.items()}
    rows = []
    for variant in variants:
        sessions, cfg, _ = load_sessions(Path(args.model), variant)
        for lang, items in data.items():
            for mode in (lang, "auto"):
                hyps, started = [], time.time()
                audio = sum(len(w) for w in waves[lang]) / 16000
                for wave in waves[lang]:
                    hyps.append(full_context(sessions, cfg, wave, mode)["raw"]["text"])
                elapsed = time.time() - started
                wer, cer = wer_cer([t for _, _, t in items], hyps)
                rows.append((variant, lang, mode, len(items), wer, cer, elapsed / audio))
                print(f"{variant} {lang} lang={mode}: WER {wer:.2f} CER {cer:.2f} RTF {elapsed / audio:.3f}")
        del sessions
    lines = [MARK_BEGIN, "", f"FLEURS dev, по {args.count} клипов на язык, голова raw, Python ORT CPU. Машина: {machine()}.", "",
             "| Точность | Язык | Подсказка языка | Клипов | WER, % | CER, % | RTF (Python) |", "|---|---|---|---|---|---|---|"]
    for variant, lang, mode, n, wer, cer, rtf in rows:
        lines.append(f"| {variant} | {lang} | {mode} | {n} | {wer:.2f} | {cer:.2f} | {rtf:.3f} |")
    lines += ["", MARK_END]
    block = "\n".join(lines)
    text = REPORT.read_text() if REPORT.exists() else "# Отчёт\n\n## Качество\n\n"
    if MARK_BEGIN in text:
        text = text[: text.index(MARK_BEGIN)] + block + text[text.index(MARK_END) + len(MARK_END):]
    else:
        text += "\n" + block + "\n"
    REPORT.write_text(text)


if __name__ == "__main__":
    main()
