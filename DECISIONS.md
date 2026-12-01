# Решения

Решения, принятые без участия пользователя, с причинами.

## Общие

- **Корень проекта.** ТЗ описывает папку `Qaztribber-Mac-ML2/`, фактически работаем в `qaztribber_mac_ml2/` (папка, выданная пользователем). Структура внутри повторяет раздел 5 ТЗ.
- **Эталоны не в git.** `tools/fixtures/golden/` в `.gitignore`: там `.npy`-признаки и выходы энкодера (десятки мегабайт), они полностью воспроизводятся `tools/make_golden.py`. Тесты GigaKit ищут их по этому пути и пропускаются с понятным сообщением, если эталонов нет.
- **ONNX Runtime из NuGet, а не из SwiftPM-пакета.** Репозиторий `microsoft/onnxruntime-swift-package-manager` (как и `microsoft/onnxruntime`) на GitHub отдаёт 404. Сторонние «зеркала» как источник бинарника не берём. `tools/fetch_onnxruntime.sh` скачивает официальный NuGet-пакет `Microsoft.ML.OnnxRuntime` 1.32.0 (sha256 зафиксирован), берёт `runtimes/osx-arm64/native/libonnxruntime.dylib` (собран Microsoft, minos 14.0, с CoreML EP) и заголовки C API, и заворачивает их в `onnxruntime.xcframework` с динамическим фреймворком. GigaKit подключает его как `binaryTarget`. Swift-обёртка над C API своя (`OnnxSessions.swift`), около 300 строк. Сам `.xcframework` не коммитится, скрипт воспроизводит его.
- **Библиотека ORT ссылается на Network.framework/CFNetwork** (для Azure EP). Приложение их не вызывает; проверка «нет сетевого кода» в `build_release.sh` смотрит исходники `App/` и `Packages/`, а не сторонний бинарник.
- **Признаки.** STFT на `vDSP.DiscreteFourierTransform` (n_fft = 320 = 5·64 поддерживается напрямую, без дополнения до степени двойки). Мел-фильтры считаются в Swift по формуле `torchaudio.functional.melscale_fbanks`. Проверка на `example.wav` для VAD-признаков: максимальная абсолютная ошибка 4,7e-4 (порог ТЗ 1e-3), логиты VAD через ORT совпадают с Python до 7e-6.
