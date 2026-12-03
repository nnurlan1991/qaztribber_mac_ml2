"""Готовит дистрибутив модели для Qaztribber Native: только файлы, нужные Swift, и энкодер int8.

Запуск: python3 tools/package_model.py [--src tools/out/multilingual_v2_rnnt] [--out tools/out/dist/multilingual_v2_rnnt]
Файлы кладутся плоско (их имена = имена ассетов в GitHub Release и файлов на сервере).
Хэши sha256 берутся из исходного manifest.json, который пишут export_model.py и quantize.py.
"""

import argparse
import json
import os
import shutil
from pathlib import Path

HERE = Path(__file__).parent


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--src", default=str(HERE / "out" / "multilingual_v2_rnnt"))
    parser.add_argument("--out", default=str(HERE / "out" / "dist" / "multilingual_v2_rnnt"))
    parser.add_argument("--variant", default="int8")
    args = parser.parse_args()
    src, out = Path(args.src), Path(args.out)
    manifest = json.loads((src / "manifest.json").read_text())

    variant = manifest["encoder"]["variants"][args.variant]
    manifest["encoder"]["variants"] = {args.variant: variant}
    needed = [manifest["frontend"]["file"], variant["file"], manifest["vad"]["file"]]
    for head in manifest["heads"].values():
        needed += [head["decoder"]["file"], head["joint"]["file"]]
    manifest["files"] = {name: manifest["files"][name] for name in needed}
    manifest.pop("python_reference", None)

    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)
    for name in needed:
        try:
            os.link(src / name, out / name)  # жёсткая ссылка: место не удваивается
        except OSError:
            shutil.copy2(src / name, out / name)
    # Размеры нужны приложению для общего прогресса скачивания.
    manifest["sizes"] = {name: (out / name).stat().st_size for name in needed}
    (out / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=1) + "\n")
    total = sum((out / n).stat().st_size for n in needed)
    print(f"Готово: {out} ({len(needed)} файлов, {total / 1e6:.0f} МБ)")


if __name__ == "__main__":
    main()
