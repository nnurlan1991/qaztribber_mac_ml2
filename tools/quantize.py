"""Варианты точности энкодера: fp16 и int8 (динамическая квантизация через onnxruntime.quantization).

Входы и выходы графа (включая кэши потокового состояния) остаются float32, поэтому Swift
работает со всеми вариантами одинаково. Головы, фронтенд и VAD не трогаем: они маленькие.

Запуск: tools/.venv/bin/python tools/quantize.py [--variants fp16 int8]
"""

import argparse
import gc
import json
from pathlib import Path

import onnx

from common import OUT
from export_model import describe, finalize_manifest


def to_fp16(src: Path, dst: Path):
    from onnxruntime.transformers.float16 import convert_float_to_float16

    model = onnx.load(str(src), load_external_data=True)
    # LayerNorm/Softmax/Pow в fp16 теряют точность, оставляем их во float32.
    model = convert_float_to_float16(
        model, keep_io_types=True, disable_shape_infer=True,
        op_block_list=["LayerNormalization", "SimplifiedLayerNormalization", "Pow", "ReduceMean", "Softmax",
                       "Exp", "Log", "Sqrt", "Reciprocal", "Div", "Range", "CumSum"],
    )
    onnx.save_model(model, str(dst), save_as_external_data=True, all_tensors_to_one_file=True,
                    location=dst.name + ".data", size_threshold=1024)
    del model
    gc.collect()


def to_int8(src: Path, dst: Path):
    from onnxruntime.quantization import QuantType, quantize_dynamic

    quantize_dynamic(
        str(src), str(dst), weight_type=QuantType.QInt8, per_channel=True,
        op_types_to_quantize=["MatMul", "Gemm"], use_external_data_format=False,
        extra_options={"MatMulConstBOnly": True},
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", default=str(OUT))
    parser.add_argument("--variants", nargs="*", default=["fp16", "int8"])
    args = parser.parse_args()
    out = Path(args.model)
    manifest = json.loads((out / "manifest.json").read_text())
    src = out / manifest["encoder"]["variants"]["fp32"]["file"]
    for variant in args.variants:
        dst = out / f"encoder.{variant}.onnx"
        print(f"{variant}: {dst.name}")
        (to_fp16 if variant == "fp16" else to_int8)(src, dst)
        manifest["encoder"]["variants"][variant] = dict(file=dst.name, **describe(dst))
    finalize_manifest(out, manifest)
    print("manifest.json обновлён")


if __name__ == "__main__":
    main()
