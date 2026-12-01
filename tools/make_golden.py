"""Эталоны для тестов GigaKit, посчитанные эталонным Python-кодом GigaAM через тот же ONNX-граф.

Для каждой записи в tools/fixtures/golden/<id>/:
  wave.npy                 аудио float32 16 кГц (ffmpeg, как gigaam.load_audio)
  features.npy             лог-мел признаки модели [n_mels, frames]
  encoder_first_chunk.npy  выход энкодера на первом чанке потокового режима 320 мс [dim, frames]
  result.json              тексты обеих голов для auto/kk/ru/kk-ru (полный контекст),
                           частичные результаты потока 320 мс, longform с сегментами, эталонный текст

Записи: example.wav, long_example.wav, 10 kk + 10 ru клипов FLEURS (dev), смешанный клип
(казахский клип + русский клип подряд) и файлы из tools/fixtures/user/.
"""

import argparse
import json
from pathlib import Path

import numpy as np
import torch

from common import AUDIO, FIXTURES, GOLDEN, OUT, fleurs, load_sessions, load_vad, read_wave

MODES = ("auto", "kk", "ru", "kk-ru")
PACKET = 1600  # 100 мс


def full_context(sessions, cfg, wave, language):
    from gigaam.onnx_utils import OnnxGigaAMStreaming

    runner = OnnxGigaAMStreaming(cfg, sessions, language=language, streaming=False)
    runner.transcribe_partial(torch.from_numpy(wave))
    tail = runner.flush()
    states = runner.decoder_states
    return {
        head: dict(text=runner.decoder_states[head].published, tokens=list(map(int, states[head].tokens)),
                   frames=list(map(int, states[head].frames)))
        for head in tail
    }


def streaming(sessions, cfg, wave, language, context_ms=320):
    from gigaam.onnx_utils import OnnxGigaAMStreaming

    runner = OnnxGigaAMStreaming(cfg, sessions, language=language, future_context_ms=context_ms)
    partials = []
    for start in range(0, len(wave), PACKET):
        out = runner.transcribe_partial(torch.from_numpy(wave[start:start + PACKET]))
        partials.append({head: runner.decoder_states[head].published for head in out})
    runner.flush()
    final = {head: state.published for head, state in runner.decoder_states.items()}
    return dict(context_ms=context_ms, packet_samples=PACKET, partials=partials, final=final)


def first_chunk_encoder(sessions, cfg, manifest, wave, language="auto"):
    """Выход энкодера на первом чанке потока 320 мс (вход: признаки первого чанка)."""
    from gigaam.onnx_utils import OnnxGigaAMStreaming

    runner = OnnxGigaAMStreaming(cfg, sessions, language=language, future_context_ms=320)
    captured = []
    model = runner.model
    original = model.encoder.forward_many

    def spy(packets):
        encoded, lengths = original(packets)
        captured.append(encoded[0, :, : int(lengths[0])].numpy().copy())
        return encoded, lengths

    model.encoder.forward_many = spy
    for start in range(0, len(wave), PACKET):
        runner.transcribe_partial(torch.from_numpy(wave[start:start + PACKET]))
        if any(c.shape[-1] for c in captured):
            break
    return next(c for c in captured if c.shape[-1])


def longform(sessions, cfg, vad, wave_path, language="auto"):
    """Порт transcribe_longform на ONNX: VAD-сегменты, каждый распознаётся с полным контекстом."""
    from gigaam.vad_utils import segment_audio_file
    from gigaam.onnx_utils import infer_onnx

    segments, boundaries = segment_audio_file(
        str(wave_path), 16000, vad=lambda audio: infer_onnx([audio], vad[1], vad[0], progress=False)[0])
    result = {}
    for segment, (start, end) in zip(segments, boundaries):
        texts = full_context(sessions, cfg, segment.numpy().astype(np.float32), language)
        for head, value in texts.items():
            result.setdefault(head, []).append(dict(start=start, end=end, text=value["text"]))
    return dict(segments=result, boundaries=boundaries)


def records(fleurs_count):
    items = [("example", AUDIO / "example.wav", None), ("long_example", AUDIO / "long_example.wav", None)]
    kk = fleurs("kk_kz", fleurs_count)
    ru = fleurs("ru_ru", fleurs_count)
    items += kk + ru
    # Смешанный клип: первый казахский и первый русский клип подряд с паузой 0,3 с.
    mixed = AUDIO / "mixed_kk_ru.wav"
    if not mixed.exists():
        import soundfile as sf

        a, b = read_wave(kk[0][1]), read_wave(ru[0][1])
        sf.write(mixed, np.concatenate([a, np.zeros(4800, np.float32), b]), 16000, subtype="FLOAT")
    items.append(("mixed_kk_ru", mixed, kk[0][2] + " " + ru[0][2]))
    user = FIXTURES / "user"
    if user.exists():
        for path in sorted(user.iterdir()):
            if path.suffix.lower() in {".wav", ".mp3", ".m4a", ".flac", ".ogg", ".aac", ".aiff"}:
                items.append((f"user_{path.stem}", path, None))
    return items


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", default=str(OUT))
    parser.add_argument("--precision", default="fp32")
    parser.add_argument("--fleurs", type=int, default=10)
    parser.add_argument("--only", nargs="*")
    args = parser.parse_args()
    torch.set_grad_enabled(False)
    sessions, cfg, manifest = load_sessions(Path(args.model), args.precision)
    vad = load_vad(Path(args.model))
    from gigaam.preprocess import FeatureExtractor

    pre = cfg.preprocessor
    extractor = FeatureExtractor(**{k: v for k, v in pre.items() if k != "_target_"})
    GOLDEN.mkdir(parents=True, exist_ok=True)
    index = []
    for rid, path, reference in records(args.fleurs):
        if args.only and rid not in args.only:
            continue
        out = GOLDEN / rid
        out.mkdir(exist_ok=True)
        wave = read_wave(path)
        np.save(out / "wave.npy", wave)
        feats, _ = extractor(torch.from_numpy(wave)[None], torch.tensor([len(wave)]))
        np.save(out / "features.npy", np.ascontiguousarray(feats[0].numpy()))
        np.save(out / "encoder_first_chunk.npy", np.ascontiguousarray(first_chunk_encoder(sessions, cfg, manifest, wave)))
        duration = len(wave) / 16000
        result = dict(id=rid, source=str(path.relative_to(FIXTURES.parent)), duration=duration, reference=reference)
        if duration <= 30:
            result["full"] = {mode: full_context(sessions, cfg, wave, mode) for mode in MODES}
        result["streaming"] = streaming(sessions, cfg, wave, "auto")
        result["longform"] = longform(sessions, cfg, vad, path)
        (out / "result.json").write_text(json.dumps(result, ensure_ascii=False, indent=1))
        index.append(rid)
        e2e = result.get("full", {}).get("auto", {}).get("e2e", {}).get("text") or \
            " ".join(s["text"] for s in result["longform"]["segments"].get("e2e", []))
        print(f"{rid}: {e2e[:100]}")
    (GOLDEN / "index.json").write_text(json.dumps(index, indent=1))


if __name__ == "__main__":
    main()
