# Qaztribber Native (qaztribber_mac_ml2) — гид проекта

> Главный контекстный файл для AI-агентов. Читай перед работой.
> Граф кода: `graphify-out/` (локально, не в git). Обзор модулей: `graphify-out/GRAPH_REPORT.md`; вопрос по коду: `graphify query "..."`; после правок кода: `graphify update .` (без LLM, исключения в `.graphifyignore`). Сначала граф, сырые файлы — когда граф не отвечает.

## Что это

**Qaztribber MACOS Native** — нативное (Swift/SwiftUI) приложение для Mac на Apple Silicon: локальная расшифровка казахской, русской и смешанной речи моделью GigaAM `multilingual_v2_rnnt` через ONNX Runtime. Без Python и PyTorch, без облака для аудио.

Родственный продукт — **multiQaztribber** (оригинальный QazTriber: Tauri + Python sidecar, репо `nnurlan1991/QazTriber`, локальная копия `reference/QazTriber/`, его `AGENTS.md` описывает сервер, бота, админку). Пользователь называет оригинал именно multiQaztribber.

Язык общения и комментариев в коде: русский.

## Структура

| Путь | Что |
|---|---|
| `LiteApp/` | **Приложение, которое выпускается.** SwiftPM-пакет `QaztribberLite` → `Qaztribber Native.app` |
| `LiteApp/Sources/QaztribberLite/QaztribberLiteApp.swift` | окно, список файлов, плеер AVKit, тулбар, drag-and-drop |
| `LiteApp/Sources/QaztribberLite/LiteModel.swift` | список файлов, очередь (строго по одному), микрофон, экспорт TXT/SRT, выгрузка модели после 120 с простоя |
| `LiteApp/Sources/QaztribberLite/Auth.swift` | вход Firebase через REST (email/пароль, Google через VPS), одобрение `users/{uid}.approved` |
| `LiteApp/Sources/QaztribberLite/GateViews.swift` | экраны: вход → «ожидает одобрения» → скачивание модели → приложение |
| `LiteApp/Sources/QaztribberLite/Updater.swift` | автообновление: GitHub Releases (теги `vX.Y.Z` с DMG, `model-vN` пропускаются), кнопка «Обновить до X» в тулбаре, меню «Проверить обновления…»; DMG монтируется, .app проверяется (bundle id, версия, codesign), фоновый sh-скрипт после выхода меняет .app и запускает новую |
| `LiteApp/Sources/QaztribberLite/ModelDownloader.swift` | скачивание модели: зеркала, 5 попыток, докачка Range, sha256 |
| `LiteApp/build_app.sh`, `make_dmg.sh`, `VERSION` | сборка .app (ad-hoc подпись) и DMG; версия в `LiteApp/VERSION` |
| `LiteApp/Resources/AppIcon.icns` | иконка: иконка QazTriber, перекрашенная в жёлтый |
| `Packages/GigaKit/` | движок: мел-признаки (vDSP), обёртка ONNX Runtime C API, RNN-T декодер, VAD, longform, поток, микрофон. `gigakit-dev` — CLI для проверки |
| `Packages/GigaKit/Frameworks/onnxruntime.xcframework` | не в git, собирается `tools/fetch_onnxruntime.sh` (NuGet Microsoft.ML.OnnxRuntime 1.32.0) |
| `tools/` | Python: экспорт ckpt → ONNX, квантизация int8, упаковка дистрибутива модели, эталоны. venv `tools/.venv` |
| `WinApp/` | **QaztribberLight для Windows x64** (Tauri 2 + Rust). `engine/` — движок `giga_engine` (порт GigaKit на `ort` 2.0.0-rc.15: мел, VAD, сегментация, RNN-T, декодирование аудио symphonia, `giga-cli` для проверки); `src-tauri/` — приложение (вход Firebase, скачивание модели, очередь, запись cpal, автообновление); `ui/` — интерфейс на чистом JS |
| `.github/workflows/windows.yml` | сборка установщика NSIS на windows-latest: при пуше в WinApp (артефакт), при публикации релиза `vX.Y.Z` прикрепляет `QaztribberLight_Windows_x64_setup.exe` к релизу; заодно прогоняет `giga-cli` на модели `model-v1` |
| `App/` | недоделанное «полное» приложение по исходному ТЗ (история, диктовка). **Не коммитится, не выпускается** |
| `reference/` | клоны GigaAM и QazTriber для справки, в `.gitignore` |

## Сборка (на маке пользователя НЕТ Xcode, только Command Line Tools)

```bash
LiteApp/build_app.sh      # → LiteApp/build/Qaztribber Native.app
LiteApp/make_dmg.sh       # → LiteApp/build/QaztribberNative_macOS_arm64.dmg
cd Packages/GigaKit && swift build -c release --product gigakit-dev
.build/release/gigakit-dev transcribe "<папка модели>" file.wav --lang kk
```

QaztribberLight (на Маке только для проверки, данные в `~/Library/Application Support/QaztribberLight`):

```bash
cd WinApp && npm ci
MACOSX_DEPLOYMENT_TARGET=14.0 RUSTFLAGS="-C link-arg=$(clang --print-resource-dir)/lib/darwin/libclang_rt.osx.a" npx tauri build --bundles app
cargo run --release -p giga_engine --bin giga-cli -- "<папка модели>" file.wav
```

- В `ort` по умолчанию включён автоматический выбор устройства (CoreML/DirectML): на Маке это давало RTF 5,7 и мусор в raw. Сессии создаются с `AutoDevicePolicy::PreferCPU` (`engine/src/onnx.rs`), не убирать.
- Windows: НЕ использовать готовую статическую сборку ort (download-binaries) — она требует AVX2/BMI2 и падает на старых процессорах с 0xc000001d. Там `ort` с `load-dynamic`, официальный `onnxruntime.dll` 1.32.0 из NuGet и msvcp140/vcruntime140 кладутся рядом с exe (`src-tauri/tauri.windows.conf.json`, шаг CI).
- Версия Windows-сборки берётся из тега релиза (или `LiteApp/VERSION`), релиз общий с Mac: DMG + setup.exe. Программа на Windows ставится в `%LOCALAPPDATA%\QaztribberLight`, данные (модель, сессия, записи) в `%LOCALAPPDATA%\kz.aidilab.qaztribberlight`.

- Запись: микрофон, системный звук, «система + микрофон». Mac — Core Audio process tap (`GigaKit/Audio/SystemAudioStream.swift`, macOS 14.2+, разрешение NSAudioCaptureUsageDescription; без разрешения тап отдаёт тишину). Windows — WASAPI loopback через cpal (`src-tauri/src/recorder.rs`, пропуски в тишине заполняются нулями по часам). Две дорожки сводятся в одну.

- Журнал: список файлов с результатами хранится между запусками — Mac `~/Library/Application Support/Qaztribber-Mac-ML2/journal.json`, Windows `journal.json` в папке данных. Записи приложения (файлы в папке `recordings`) при удалении из списка удаляются и с диска в Корзину после подтверждения; чужие файлы на диске не трогаются.

`swift test` без Xcode не работает (нет XCTest). Машина: M2, 8 ГБ RAM.

## Модель

- Исходные веса `.ckpt` у пользователя уже есть в `~/Library/Application Support/QazTriber/models` (скачал multiQaztribber). **Не скачивать заново.**
- Конвейер: `tools/.venv/bin/python tools/export_model.py` (берёт ckpt из папки QazTriber, флаг `--weights`, ~45 с) → `tools/quantize.py --variants int8` → `python3 tools/package_model.py` → `tools/out/dist/multilingual_v2_rnnt/` (7 файлов + `manifest.json`, 823 МБ) → `tools/install_model.sh tools/out/dist/multilingual_v2_rnnt`.
- Приложение читает модель из `~/Library/Application Support/Qaztribber-Mac-ML2/models/multilingual_v2_rnnt` (есть `manifest.json` = установлена).
- int8 выбирается автоматически: текст совпадает с fp32 на тестах kk/ru, в 3 раза быстрее (RTF ~0,05), пик RAM 1,2–1,8 ГБ.
- Скачивание у пользователей: зеркало 1 — GitHub Release `model-v1` этого репо (CDN), зеркало 2 — `https://qaztribber.aidi-lab.kz/models/macos-native/v1/`. Канал VPS ~10–15 Мбит, не для массовой отдачи. Новая версия модели → новый тег `model-vN` и папка `vN`, поменять `ModelDownloader.modelVersion`.
- **Windows использует модель `model-v2-win`** (папка `multilingual_v2_rnnt_u8`): тот же int8-энкодер, но веса MatMulInteger переведены из int8 в uint8 (+128, нулевые точки +128) — `tools/out/dist_win_v2/`. На x86 без VNNI (например, AMD Zen 3, старые Intel) ONNX Runtime считает U8S8 через vpmaddubsw с насыщением, и e2e теряет запятые; U8U8 — без насыщения, текст совпадает с Маком. Второе зеркало для Windows: `https://qaztribber.aidi-lab.kz/models/windows/v2/`.
- CDN GigaAM (`cdn.chatwm.opensmodel.sberdevices.ru/GigaAM`) отдаёт только `.ckpt` для PyTorch, нативному приложению не подходит.

## Авторизация (как в multiQaztribber)

- Firebase-проект `qaztribber`, публичный apiKey в `Auth.swift`. SDK нет, только REST: identitytoolkit (signUp, signInWithPassword, signInWithCustomToken), securetoken (refresh), Firestore REST.
- При входе клиент создаёт `users/{uid}` с `approved=false` (поля как в оригинале: uid, email, displayName, provider, approved, createdAt). Правила Firestore запрещают клиенту менять approved.
- Одобрение: бот `@qaztriberbot` и админка `https://qaztribber.aidi-lab.kz/admin/` (общие с multiQaztribber, одобренный там пользователь сразу входит и сюда — решение пользователя).
- Google: `POST /admin/api/auth/google/start` → браузер `google.html` → опрос `/admin/api/auth/google/poll` → customToken.
- Сессия в `~/Library/Application Support/Qaztribber-Mac-ML2/session.json` (0600; Keychain не используем из-за ad-hoc подписи). Одобренный ранее пользователь работает офлайн; при связи статус перепроверяется, отзыв доступа блокирует.
- Тестовый аккаунт: `qaztribber-native-test@aidi-lab.kz` (создан 2026-12-03 для проверки, можно удалить в админке).

## Релизы и сайт

- Репозиторий `https://github.com/nnurlan1991/qaztribber_mac_ml2` (main). Релиз: поднять `LiteApp/VERSION` → `LiteApp/make_dmg.sh` → тег `vX.Y.Z` → `gh release create --latest=false` с ассетом `QaztribberNative_macOS_arm64.dmg` (последним релиз делает CI, когда прикрепит установщик Windows; иначе кнопка Windows на сайте ~10 минут ведёт на 404) (имя без версии, ссылка `releases/latest/download/...` стабильна). Приложения от 1.0.2 сами находят релиз и предлагают обновиться, поэтому релиз должен быть не draft/prerelease и иметь DMG с этим именем.
- Сайт `https://qaztribber.aidi-lab.kz`, страница продукта `/macos/`. Сервер `ssh -i ~/.ssh/ai_project1 ai@46.224.176.8`, webroot `/var/www/qaztribber/` (две «b»), nginx `/etc/nginx/sites-enabled/qaztribber.aidi-lab.kz`. Исходник страницы: `site/macos/index.html`.
- Windows: после публикации релиза GitHub Actions сам прикрепляет `QaztribberLight_Windows_x64_setup.exe`; приложения Windows обновляются по нему (релиз без exe пропускают), Mac — по DMG. Страница `/windows/` (исходник `site/windows/index.html`).
- Приложение не подписано Apple Developer ID. После установки: `xattr -cr "/Applications/Qaztribber Native.app"`.

## Решения пользователя (не переспрашивать)

- Облегчённая версия: только транскрибация, без истории и диктовки.
- Файлы (drag-and-drop, открытие, запись с микрофона) сначала попадают в список с плеером; распознавание по кнопке, очередь строго по одному, без параллельной обработки.
- Модель выгружается из памяти после простоя.
- Иконка — иконка QazTriber в жёлтом цвете.
- Авторизация обязательна, одобрение общее с multiQaztribber.
- В видимых пользователю текстах (сайт, интерфейс приложений, описания релизов) не упоминать GigaAM/Giga/Сбер: только нейтрально, «нейросетевая модель распознавания». Внутренние имена в коде (GigaKit, giga_engine) остаются.
