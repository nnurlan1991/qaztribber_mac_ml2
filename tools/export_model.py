"""Экспорт multilingual_v2_rnnt и VAD в ONNX и сборка manifest.json для Swift.

Запуск: tools/.venv/bin/python tools/export_model.py [--out tools/out/multilingual_v2_rnnt]

Что получается в папке модели:
  stream_frontend.onnx        потоковый фронтенд (subsampling) с кэшами
  encoder.fp32.onnx(+.data)   шаг энкодера Zapformer: и потоковый режим (context_frames = 16/8/4),
                              и полный контекст (context_frames = -1) в одном графе
  e2e_decoder.onnx, e2e_joint.onnx, raw_decoder.onnx, raw_joint.onnx   головы RNN-T
  vad.onnx                    VAD
  e2e_tokenizer.model, raw_tokenizer.model, multilingual_v2_rnnt.yaml, streaming.json  (для Python-эталонов)
  manifest.json               всё, что нужно Swift

Варианты точности fp16 и int8 добавляет tools/quantize.py.
Решения по экспорту описаны в DECISIONS.md.
"""

import argparse
import copy
import gc
import hashlib
import json
import shutil
from pathlib import Path

import onnx
import torch

import gigaam
import gigaam.utils as gutils

MODEL = "multilingual_v2_rnnt"
DEFAULT_CONTEXT_MS = 320
# Веса, уже скачанные приложением QazTriber. Берём их, чтобы не качать модель повторно.
QAZTRIBER_MODELS = Path.home() / "Library/Application Support/QazTriber/models"

# Подписи языков по-русски для интерфейса. Коды, которых здесь нет, показываются как есть.
LANGUAGE_NAMES_RU = {
    "kk": "Казахский", "ru": "Русский", "en": "Английский", "ky": "Киргизский", "uz": "Узбекский",
    "tg": "Таджикский", "tk": "Туркменский", "az": "Азербайджанский", "hy": "Армянский",
    "ka": "Грузинский", "be": "Белорусский", "uk": "Украинский", "tt": "Татарский", "ba": "Башкирский",
    "mn": "Монгольский", "de": "Немецкий", "fr": "Французский", "es": "Испанский", "it": "Итальянский",
    "pt": "Португальский", "pl": "Польский", "tr": "Турецкий", "zh": "Китайский", "ar": "Арабский",
    "fa": "Персидский", "he": "Иврит", "ro": "Румынский", "cs": "Чешский", "nl": "Нидерландский",
    "sah": "Якутский", "cv": "Чувашский", "ce": "Чеченский", "os": "Осетинский", "lt": "Литовский",
    "lv": "Латышский", "et": "Эстонский", "bg": "Болгарский", "sr": "Сербский", "hi": "Хинди",
}


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def describe(path: Path) -> dict:
    model = onnx.load(str(path), load_external_data=False)
    types = {v: k for k, v in onnx.TensorProto.DataType.items()}

    def io(values):
        out = []
        for v in values:
            t = v.type.tensor_type
            shape = [d.dim_value if d.HasField("dim_value") else (d.dim_param or -1) for d in t.shape.dim]
            out.append(dict(name=v.name, dtype=types[t.elem_type].lower(), shape=shape))
        return out

    inits = {i.name for i in model.graph.initializer}
    return dict(
        inputs=io([v for v in model.graph.input if v.name not in inits]),
        outputs=io(model.graph.output),
    )


def export_streaming(out: Path, context_ms: int):
    """Потоковый dynamic-экспорт без дублирующего «whole»-графа.

    gigaam._export_streaming кроме шага энкодера пишет ещё полный граф энкодера (whole) и граф
    жадного декодера (advance). Это ещё 3 ГБ на диске и в памяти. Шаг энкодера с context_frames = -1
    считает полный контекст, поэтому whole и advance пропускаем, а copy.deepcopy модели
    отключаем, чтобы экспорт помещался в 8 ГБ памяти.
    """
    stream = gigaam.load_model(MODEL, streaming=True, future_context_ms=context_ms, device="cpu")
    original_converter = gutils.onnx_converter
    skipped = []

    def converter(name, module, out_dir, *args, **kwargs):
        if name.endswith("_encoder") or name.endswith("_advance"):
            skipped.append(name)
            return
        return original_converter(name, module, out_dir, *args, **kwargs)

    gutils.onnx_converter = converter
    gutils._export_advance = lambda *a, **k: None
    original_deepcopy = gutils.copy.deepcopy
    gutils.copy = type("copy_shim", (), {"deepcopy": staticmethod(lambda x: x)})
    try:
        prefix = stream.to_onnx(str(out), dynamic_context=True)
    finally:
        gutils.onnx_converter = original_converter
        gutils.copy = copy
    del original_deepcopy
    print("Пропущены графы:", skipped)
    for name in (f"{prefix}.streaming.json", "streaming.json"):
        path = out / name
        manifest = json.loads(path.read_text())
        manifest.pop("whole", None)
        manifest.pop("advance", None)
        path.write_text(json.dumps(manifest, indent=2) + "\n")
    cfg = stream.model.cfg
    del stream
    gc.collect()
    return prefix, cfg


def consolidate(src: Path, dst: Path):
    """Переименовывает граф и сливает внешние веса в один файл `<dst>.data`.

    torch.onnx пишет веса больших моделей сотнями отдельных файлов. Сливаем их по одному
    тензору, сразу удаляя исходник, чтобы не удваивать место на диске.
    """
    from onnx.external_data_helper import _get_all_tensors

    model = onnx.load(str(src), load_external_data=False)
    data_name = dst.name + ".data"
    data_path = dst.parent / data_name
    used = set()
    offset = 0
    with open(data_path, "wb") as sink:
        for tensor in _get_all_tensors(model):
            if tensor.data_location != onnx.TensorProto.EXTERNAL:
                continue
            info = {e.key: e.value for e in tensor.external_data}
            location = src.parent / info["location"]
            start = int(info.get("offset", 0))
            with open(location, "rb") as f:
                f.seek(start)
                blob = f.read(int(info["length"])) if "length" in info else f.read()
            pad = (-offset) % 64
            sink.write(b"\0" * pad)
            offset += pad
            sink.write(blob)
            del tensor.external_data[:]
            for key, value in (("location", data_name), ("offset", str(offset)), ("length", str(len(blob)))):
                entry = tensor.external_data.add()
                entry.key, entry.value = key, value
            offset += len(blob)
            used.add(location)
            if "offset" not in info:
                location.unlink()
    for location in used:
        if location.exists():
            location.unlink()
    if offset == 0:
        data_path.unlink()
    onnx.save(model, str(dst))
    if src != dst:
        src.unlink()


def rename_outputs(out: Path, prefix: str):
    mapping = {
        f"{prefix}_stream_frontend.onnx": "stream_frontend.onnx",
        f"{prefix}_stream_step.onnx": "encoder.fp32.onnx",
    }
    for head in ("e2e", "raw"):
        for part in ("decoder", "joint"):
            mapping[f"{prefix}_{head}_{part}.onnx"] = f"{head}_{part}.onnx"
    for old, new in mapping.items():
        consolidate(out / old, out / new)
        gc.collect()
    return mapping


def tokenizer_vocab(cfg, head: str, out: Path):
    decoding = cfg.decodings[head]
    path = decoding.get("model_path")
    if path:
        from sentencepiece import SentencePieceProcessor

        sp = SentencePieceProcessor()
        sp.load(str(out / Path(path).name))
        vocab = [sp.IdToPiece(i) for i in range(sp.GetPieceSize())]
        return vocab, True
    return list(decoding.vocabulary), False


def build_manifest(out: Path, cfg, prefix: str):
    stream_manifest = json.loads((out / "streaming.json").read_text())
    pre = cfg.preprocessor
    features = dict(
        sample_rate=int(pre.sample_rate), n_mels=int(pre.features),
        hop_length=int(pre.get("hop_length", pre.sample_rate // 100)),
        win_length=int(pre.get("win_length", pre.sample_rate // 40)),
        n_fft=int(pre.get("n_fft", pre.sample_rate // 40)),
        center=bool(pre.get("center", True)), mel_scale=str(pre.get("mel_scale", "htk")),
        mel_norm=pre.get("mel_norm", None), window="hann", power=2.0,
        f_min=float(pre.get("lowfreq", 0)), f_max=pre.get("highfreq", None),
        clamp_min=1e-9, clamp_max=1e9,
    )
    lang = cfg.language_conditioning
    languages = [str(x) for x in lang.languages]
    heads = {}
    for head in ("e2e", "raw"):
        vocab, sp = tokenizer_vocab(cfg, head, out)
        hc = cfg.heads[head]
        heads[head] = dict(
            vocab=vocab, sentencepiece=sp, blank_id=len(vocab),
            pred_hidden=int(hc.decoder.pred_hidden), pred_rnn_layers=int(hc.decoder.pred_rnn_layers),
            max_symbols=int(cfg.decodings[head].get("max_symbols_per_step", 10)),
            decoder=dict(file=f"{head}_decoder.onnx", **describe(out / f"{head}_decoder.onnx")),
            joint=dict(file=f"{head}_joint.onnx", **describe(out / f"{head}_joint.onnx")),
        )
    vad_cfg = gigaam.load_model("vad", device="cpu").cfg
    vp = vad_cfg.preprocessor
    manifest = dict(
        format=1,
        model_name=MODEL,
        gigaam_commit=None,
        features=features,
        languages=languages,
        language_names_ru={c: LANGUAGE_NAMES_RU.get(c, c) for c in languages},
        language_slots=int(lang.num_slots),
        default_language=cfg.get("onnx_default_language") or "auto",
        encoder=dict(
            variants={"fp32": dict(file="encoder.fp32.onnx", **describe(out / "encoder.fp32.onnx"))},
            subsampling_factor=int(stream_manifest["subsampling_factor"]),
            frame_shift_ms=float(stream_manifest["frame_shift_ms"]),
            encoder_dim=int(stream_manifest["encoder_dim"]),
            states=stream_manifest["states"],
        ),
        frontend=dict(file="stream_frontend.onnx", states=stream_manifest["frontend"]["states"],
                      **describe(out / "stream_frontend.onnx")),
        streaming=dict(
            contexts=[dict(future_context_ms=int(c.future_context_ms), left_context=int(c.left_context))
                      for c in cfg.streaming.contexts],
            default_future_context_ms=DEFAULT_CONTEXT_MS,
        ),
        heads=heads,
        vad=dict(
            file="vad.onnx",
            features=dict(
                sample_rate=int(vp.sample_rate), n_mels=int(vp.features), hop_length=int(vp.hop_length),
                win_length=int(vp.win_length), n_fft=int(vp.n_fft), center=bool(vp.center),
                mel_scale=str(vp.get("mel_scale", "htk")), mel_norm=vp.get("mel_norm", None), window="hann",
                power=2.0, f_min=0.0, f_max=None, clamp_min=1e-9, clamp_max=1e9,
            ),
            subsampling_factor=int(vad_cfg.encoder.subsampling_factor),
            window_sec=float(vad_cfg.vad.window_sec),
            **describe(out / "vad.onnx"),
        ),
        python_reference=dict(prefix=prefix, yaml=f"{prefix}.yaml", streaming_json="streaming.json"),
    )
    return manifest


def finalize_manifest(out: Path, manifest: dict):
    """Пересчитывает sha256 всех файлов модели и пишет manifest.json."""
    files = {}
    for path in sorted(out.iterdir()):
        if path.is_file() and path.name != "manifest.json" and not path.name.startswith("."):
            files[path.name] = sha256(path)
    manifest["files"] = files
    (out / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=1) + "\n")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", default=str(Path(__file__).parent / "out" / MODEL))
    parser.add_argument("--context-ms", type=int, default=DEFAULT_CONTEXT_MS)
    parser.add_argument("--weights", default=str(QAZTRIBER_MODELS),
                        help="папка с .ckpt и токенизаторами; если файлы там есть, ничего не скачивается")
    args = parser.parse_args()
    gigaam._CACHE_DIR = str(Path(args.weights).expanduser())
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    torch.set_grad_enabled(False)
    prefix, cfg = export_streaming(out, args.context_ms)
    rename_outputs(out, prefix)
    gigaam.load_model("vad", device="cpu").to_onnx(str(out))
    manifest = build_manifest(out, cfg, prefix)
    finalize_manifest(out, manifest)
    print("Готово:", out)


if __name__ == "__main__":
    main()
