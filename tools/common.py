"""Общий код инструментов: загрузка ONNX-сессий модели и тестовых записей FLEURS."""

import csv
import io
import json
import re
import tarfile
import urllib.request
from pathlib import Path

import numpy as np
import onnxruntime as rt
import soundfile as sf

TOOLS = Path(__file__).resolve().parent
OUT = TOOLS / "out" / "multilingual_v2_rnnt"
FIXTURES = TOOLS / "fixtures"
AUDIO = FIXTURES / "audio"
GOLDEN = FIXTURES / "golden"
FLEURS_URL = "https://huggingface.co/datasets/google/fleurs/resolve/main/data/{lang}/{name}"


def load_sessions(model_dir: Path = OUT, precision: str = "fp32", threads: int = 4):
    """Загружает модель через эталонный gigaam.onnx_utils.load_onnx, подменяя имена файлов на наши."""
    from gigaam.onnx_utils import load_onnx

    manifest = json.loads((model_dir / "manifest.json").read_text())
    prefix = manifest["python_reference"]["prefix"]
    mapping = {
        f"{prefix}_stream_frontend.onnx": manifest["frontend"]["file"],
        f"{prefix}_stream_step.onnx": manifest["encoder"]["variants"][precision]["file"],
    }
    for head, spec in manifest["heads"].items():
        mapping[f"{prefix}_{head}_decoder.onnx"] = spec["decoder"]["file"]
        mapping[f"{prefix}_{head}_joint.onnx"] = spec["joint"]["file"]

    options = rt.SessionOptions()
    options.graph_optimization_level = rt.GraphOptimizationLevel.ORT_ENABLE_ALL
    options.intra_op_num_threads = threads
    options.inter_op_num_threads = 1
    options.log_severity_level = 3

    def factory(path):
        path = Path(path)
        return rt.InferenceSession(str(path.parent / mapping.get(path.name, path.name)),
                                   sess_options=options, providers=["CPUExecutionProvider"])

    sessions, cfg = load_onnx(str(model_dir), prefix, session_factory=factory)
    return sessions, cfg, manifest


def load_vad(model_dir: Path = OUT):
    from gigaam.onnx_utils import load_onnx

    return load_onnx(str(model_dir), "vad", provider="CPUExecutionProvider")


def fleurs(lang: str, count: int, split: str = "dev"):
    """Первые `count` записей FLEURS (16 кГц wav) без скачивания всего архива.

    Архив читается потоково и закрывается, как только нужные файлы получены.
    Возвращает список (id, путь к wav, эталонный текст).
    """
    folder = AUDIO / f"fleurs_{lang}"
    folder.mkdir(parents=True, exist_ok=True)
    index_path = folder / f"{split}.tsv"
    if not index_path.exists():
        with urllib.request.urlopen(FLEURS_URL.format(lang=lang, name=f"{split}.tsv")) as r:
            index_path.write_bytes(r.read())
    rows = list(csv.reader(index_path.open(encoding="utf-8"), delimiter="\t", quoting=csv.QUOTE_NONE))
    texts = {row[1]: row[2] for row in rows}
    have = sorted(p.name for p in folder.glob("*.wav"))
    if len(have) < count:
        url = FLEURS_URL.format(lang=lang, name=f"audio/{split}.tar.gz")
        with urllib.request.urlopen(url) as r, tarfile.open(fileobj=r, mode="r|gz") as tar:
            for member in tar:
                name = Path(member.name).name
                if not name.endswith(".wav") or name not in texts:
                    continue
                if not (folder / name).exists():
                    data = tar.extractfile(member).read()
                    (folder / name).write_bytes(data)
                    have.append(name)
                if len(set(have)) >= count:
                    break
    names = sorted(set(have))[:count]
    return [(f"fleurs_{lang}_{Path(n).stem}", folder / n, texts[n]) for n in names]


def read_wave(path: Path) -> np.ndarray:
    """Аудио так же, как в эталоне GigaAM (ffmpeg, 16 кГц, моно, float32)."""
    import gigaam

    return gigaam.load_audio(str(path)).numpy().astype(np.float32)


_PUNCT = re.compile(r"[^\w\s']|_", re.UNICODE)


def normalize(text: str) -> str:
    text = text.lower().replace("ё", "е")
    text = _PUNCT.sub(" ", text)
    return " ".join(text.split())


def edit_distance(a, b) -> int:
    prev = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        cur = [i] + [0] * len(b)
        for j, y in enumerate(b, 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x != y))
        prev = cur
    return prev[-1]


def wer_cer(refs, hyps):
    we = wn = ce = cn = 0
    for r, h in zip(refs, hyps):
        r, h = normalize(r), normalize(h)
        we += edit_distance(r.split(), h.split())
        wn += max(1, len(r.split()))
        ce += edit_distance(list(r.replace(" ", "")), list(h.replace(" ", "")))
        cn += max(1, len(r.replace(" ", "")))
    return 100 * we / wn, 100 * ce / cn
