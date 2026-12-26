# План кроссплатформенности и мобильной архитектуры Vexumi Studio

Документ подготовлен по текущему состоянию репозитория (`stage-9.6.7`, коммит `3bcca0d`) без изменения исходного кода.
Цели: максимальная скорость (плавный UI без лагов, быстрый запуск, минимум ОЗУ, максимально быстрый аппаратный экспорт без потери качества), чистая кроссплатформенная архитектура (**Windows, Linux, macOS, Android, позже iOS**) без костылей, сохранение работающего движка, тестов паритета и формата проектов (`schemaVersion: 1`), а также полноценная сенсорная раскладка под телефон.

---

## 1. Аудит этапа 9.6.7.x и текущие замеры «до / после»

По `PROGRESS.md` и `docs/PLAN_9_6_7.md` (`docs/PLAN_9_6_9.md` отсутствует):

- **Выполнено:** только **9.6.7 — диагностика и план** (2026-12-13).
- **Не выполнено:** подэтапы **9.6.7.1 – 9.6.7.7** ещё не начаты.
- **Стенд замеров «до»:** i5-14400F, RTX 4060, 32 ГБ ОЗУ, монитор 1080p 300 Гц, Windows 11, Flutter 3.47.9 profile (AOT), синтетические ролики со штрихкодом кадра, захват `ddagrab`, `FrameTiming`.

| Сценарий / метрика | Замер «до» (`PLAN_9_6_7.md`) | Эксперимент «после» (временно, откатано) | Первопричина |
|---|---|---|---|
| 1080p60 H.264, 12 с (720 кадров) | 57,1 fps (p50 17,5 мс), 37–50 пропусков, 80,8–87,8 % в 16,7 ± 4 мс; `decode_frame_at` 8,5/16,5 мс | — | П2: относительный sleep вместо сетки кадров, синхронный декод без предвыборки |
| 4K60 H.264, 12 с | **13,6 fps** (75 мс), **558/720** пропусков, 20–32 тёмных вспышки (до 387 мс); `decode_frame_at` 71/78 мс (GPU→CPU 5,4 + `sws_scale` 16,3 + лишняя копия `rotate_bgra_frame` 10,3 + выгрузка 37 МБ 2,5 мс; 312 конверсий на 163 кадра) | Ожидание `D3D11_QUERY_EVENT`: **0 тёмных вспышек** (вместо 20 + 34) | П1 (нет GPU-синхронизации D3D11↔ANGLE) + П3 (CPU-конвейер полного разрешения) |
| Одиночный seek (GOP 600 / 4K / HEVC) | Чёрный экран **1,44–1,5 с** до следующей перерисовки UI | С GPU-ожиданием: 0 мс чёрного | П1: гонка публикации shared-текстуры и нулевой `active_readers` |
| Скраб (3 с, 250 seek/с) | 72–207 из 104–265 рендеров выброшены; 0–33 смены картинки (4K: 0–2); финальный кадр **510–1247 мс** | — | П4: отмена готового кадра вместо слияния «побеждает последний» |
| Перетаскивание текста на превью (200 клипов, 4 с) | 187 синхронизаций/с (JSON 169 КБ / 2,3 мс), **12 UI-кадров за 4 с**, build+raster p95 **602 мс** (max 980) | На 1 клипе с GPU-ожиданием raster p95 **15 → 8,2 мс** | П5: полная сериализация проекта на каждое событие указателя |
| Смена темы при открытых настройках | 509 кадров, build p95 16,9 мс (max 26,6), 28 кадров > 16,7 мс (Impeller); Skia raster вдвое дешевле (1,9/2,5 vs 3,6/5,6 мс) | `themeAnimationDuration: 0`: build p95 **13,6 → 7,1 мс**, 0 кадров > 16,7 мс | П6: `AnimatedTheme` пересобирает всё дерево + 18 полных `watch(settingsProvider)` |
| Кнопки транспорта / таймкод | Сдвиг до ~10 px (Google Sans пропорциональные цифры), UI-таймер 24 мс (41,7 Гц) | — | П7: нет `FontFeature.tabularFigures()` и привязки к `Ticker` (vsync) |
| Перетаскивание ключа (9.6.5, 202 клипа, 6×100) | `build` median 17,8–18,1 мс, p95 21–22 мс, 359–394 медленных кадра | `settledState` (в коммите 9.6.5): median **13,7–15,0 мс**, p95 **17,6–19,8 мс**, 39–108 медленных кадров | Требует доработки (перенесено в 9.6.7) |

**Вывод из аудита:** ни один из 7 измеренных узких мест не вызван языком реализации C++ — все 7 имеют архитектурные причины (GPU-синхронизация, zero-copy текстуры, планировщик кадров, слияние seek, дросселирование FFI/UI).

---

## 2. Сравнение путей развития движка: (A) C++17 + PAL против (B) Rust (`wgpu` + FRB)

### Текущий профиль движка в репозитории
- Весь нативный движок компактен: **~4 992 LOC C++17** (без тестов):
  - `src/core/` — **3 639 LOC** (уже почти платформонезависим; `#if defined(_WIN32)` локализован в `engine.cpp` и `media_decoder.cpp`).
  - `src/platform/windows/` — **1 173 LOC** (`gpu_compositor_d3d11` 654 LOC, `text_renderer_win` 340 LOC, `audio_sink_wasapi` 179 LOC).
  - `include/vexumi_engine.h` — **219 LOC**, чистый C ABI с уже предусмотренным `VexHostTextureCallbacks`.
  - `tests/` — **1 610 LOC** (`engine_tests.cpp` + `keyframe_curve_tests.cpp`: **9 468** проверок паритета Безье, `max |C++ − Dart| = 0`, уже собирался и проходил на Linux GCC/Clang в 9.6.1).
- На стороне Dart обнаружено **10 точечных привязок к Windows**: DPAPI (`secure_credentials_service.dart`), CNG SHA-256 (`oauth_pkce_helper.dart` — на не-Windows сейчас заглушка `return input`!), `icu.dll` (`publish_time_zones.dart`), `GetDiskFreeSpaceExW` + lock-файл (`publish_scheduler.dart`), `MoveFileExW` (`project_repository.dart`), Win32 коды disk-full (`publish_operations.dart`), `where`/`which` (`speech_to_text_service.dart`), `vexumi_engine.dll` + `LoadLibraryExW` (`vexumi_ffi_bindings.dart`), `vexumi/window_lifecycle` (`main.dart`, `flutter_window.cpp`), `vexumi_texture_host.cpp`.

### Детальное сравнение вариантов

| Критерий | Вариант (A): C++17 ядро + интерфейсы PAL + нативные бэкенды | Вариант (B): Постепенная замена на Rust (`wgpu` + `flutter_rust_bridge`) |
|---|---|---|
| **Объём работ** | Ядро (~3 640 LOC) и C ABI сохраняются. Выделение 5 внутренних C++ интерфейсов PAL (~400–600 LOC рефакторинга) + по ~900–1 500 LOC на платформенный бэкенд (Linux, Apple macOS+iOS общий, Android). Единая сборка CMake. | Двойной стек на весь период миграции: CMake+C++ + Cargo+Rust + кодоген `flutter_rust_bridge` (FRB) + прослойка Rust↔C++↔FFmpeg. Переписывание композитора на `wgpu`/WGSL + OS-specific `unsafe wgpu-hal` interop для каждой ОС + перенос моделей/декодера/экспорта (~6 000–9 000 LOC Rust + клей). |
| **Риск** | **Низкий–средний.** Windows работает на каждом коммите. Прямой доступ к C/ObjC++ API кодеков (`D3D11VA`, `CVPixelBuffer`/Metal, `AMediaCodec`/`AHardwareBuffer`, `VAAPI`/DMA-BUF). Риск C++ безопасности памяти контролируется ASan/UBSan/TSan в CI Linux/macOS и малым размером платформенных классов. | **Высокий.** 1) `wgpu` не решает zero-copy с Flutter `Texture`: на каждой ОС всё равно нужен `unsafe wgpu-hal` (DXGI / `IOSurface` / `AHardwareBuffer` / DMA-BUF), ломающийся на минорных/мажорных версиях `wgpu`. 2) **Конфликт на Windows:** `wgpu` использует DX12/Vulkan, а Flutter Windows ANGLE — D3D11 (`FlutterDesktopGpuSurfaceDescriptor`); связка DX12↔D3D11 требует `D3D11On12` или NT shared handle + cross-API fence (сложнее и медленнее нативного D3D11). 3) Двойной аллокатор, двойной стек отладки, сложная кросс-компиляция Android/iOS с FFmpeg. |
| **Что ускорит (привязка к П1–П7)** | Напрямую закрывает **все 7 узких мест**: П1 (`ID3D11Fence`), П2 (сетка кадров + поток предвыборки), П3 (zero-copy `D3D11VA`/`VideoToolbox`/`AMediaCodec`/`VAAPI` → GPU YUV-шейдер без копии на CPU), П4 (слияние seek), П5 (лёгкий C FFI трансформ без JSON), П6–П7 (Dart UI). **Минимальный RSS ОЗУ и холодный старт** (тонкие нативные API ОС, без оверхеда `wgpu`/`naga`). | **Не ускоряет ни одно из измеренных узких мест** по сравнению с (A). По замерам `PLAN_9_6_7.md`, 95 % времени кадра 4K — копирование GPU↔CPU и `sws_scale`, а не оверхед C++. Более того: `wgpu` + `naga` + Rust runtime + FRB добавляют **+30–80 МБ ОЗУ**, **+100–300 мс** к старту и **+6–15 МБ** к размеру бинарника на ABI. FRB сериализует вызовы через Dart ports/codecs, тогда как прямой `dart:ffi` к C ABI уже работает за наносекунды. |
| **Сохранение тестов паритета и `schemaVersion: 1`** | **100 % без переписывания.** `timeline_model.{hpp,cpp}`, `keyframe_curve_tests.cpp` (9 468 значений, `max = 0`), `engine_tests.cpp` и `.vxproj` работают идентично на MSVC, GCC, Clang, NDK Clang. | На переходном этапе нужно поддерживать две реализации вычислителя кривых и сериализации или звать C++ из Rust. При переносе в Rust возможны микрорасхождения FMA/округления, требующие перепроверки всех 9 468 значений. |
| **Экспорт без потери качества** | Максимальная скорость: GPU-композитор отдаёт NV12/BGRA напрямую аппаратному энкодеру ОС (NVENC/QSV/AMF/MF/VideoToolbox/MediaCodec/VAAPI) в одном процессе без лишнего копирования. | Те же аппаратные ASIC ОС, но путь от `wgpu` текстуры к `ID3D11Texture2D` / `CVPixelBuffer` / `ANativeWindow` сложнее из-за абстракции `wgpu`. |
| **Порядок портов и защита Windows** | Windows (9.6.7.1–9.6.7.5) → PAL на Windows (0 регрессий) → Linux → macOS (общий Apple-бэкенд) → Android → iOS (80 % готово из macOS). Windows-код в `platform/windows/` остаётся рабочим эталоном. | При замене рендерера на `wgpu` придётся ломать уже работающий Windows D3D11-композитор и заново проходить все баги синхронизации с ANGLE (П1). |

### Рекомендация

**Рекомендуется Вариант (A): оставить C++17-ядро + чистый C ABI (`vexumi_engine.h`), выделить платформенный слой PAL (в C++ и в Dart) и реализовать нативные бэкенды по платформам.**

**Обоснование:**
1. **Факты из замеров:** все реальные проблемы производительности (П1–П7) решаются алгоритмами и zero-copy GPU-конвейером, а не сменой языка. C++17 уже обеспечивает нативную скорость, минимальную память и мгновенный старт.
2. **Нулевая потеря наработок:** ~5 000 LOC рабочего движка, 1 610 LOC C++ тестов и 9 468 проверок паритета Безье сохраняются без риска регрессий на Windows.
3. **Лучшая интеграция с аппаратными кодеками и Flutter Texture:** на всех 5 ОС внешние текстуры Flutter (`FlutterDesktopGpuSurfaceDescriptor`, `FlTextureGL`, `FlutterTexture`/`IOSurface`, Android `SurfaceProducer`/`AHardwareBuffer`) и аппаратные кодеки (`D3D11VA`, `VAAPI`, `VideoToolbox`, `AMediaCodec`) имеют нативные C/C++/ObjC++ интерфейсы. Без слоя `wgpu` zero-copy цепочка `HW Decode → GPU Composite (YUV→RGB + эффекты) → Flutter Texture / HW Encode` короче, надёжнее и экономичнее по ОЗУ.
4. **Единственный плюс `wgpu` — единые шейдеры — легко покрыть в (A):** у композитора Vexumi 2–3 компактных шейдера (NV12→RGBA, transform/crop/opacity/fade, blur). При росте числа эффектов их можно писать один раз на HLSL/GLSL и компилировать на этапе сборки через `SPIRV-Cross` в HLSL/MSL/GLES3/SPIR-V — без рантайм-оверхеда `wgpu`.
5. **Оговорка:** если в будущем появится изолированный CPU-модуль (например, парсер субтитров/эффектов сторонних форматов), его всегда можно подключить как библиотеку Rust с C ABI, не ломая рендер и кодеки.

---

## 3. Архитектура платформенного слоя (PAL)

### 3.1 C++ Engine PAL (`native/vexumi_engine/src/platform/`)

Существующий `include/vexumi_engine.h` расширяется минимально (добавляются лёгкий трансформ клипа из 9.6.7.4 и дескриптор платформенной текстуры / Android `fd`-URI при необходимости; существующие символы не ломаются).

| Интерфейс PAL | Назначение | Windows | Linux | macOS / iOS | Android |
|---|---|---|---|---|---|
| `IGpuCompositor` | GPU-композиция слоёв, YUV→RGB шейдер, синхронизация fence, выдача поверхности во Flutter | `D3D11` (`ID3D11Fence` + DXGI shared handle → ANGLE) | `OpenGL 3.3 / EGL` (или Vulkan) + `FlTextureGL` (`GLuint` / DMA-BUF) | **Metal** (`MTLTexture` поверх `CVPixelBuffer` / `IOSurface` → `FlutterTexture`) | **GLES 3.0 / Vulkan** поверх `ANativeWindow` (`SurfaceProducer`) + `AHardwareBuffer` |
| `IHwDecodeContext` | Zero-copy привязка аппаратного декодера к GPU-композитору + программный fallback | `D3D11VA` (общее `ID3D11Device`) | `VAAPI` (DMA-BUF→EGL) / `NVDEC` | **VideoToolbox** (`CVPixelBuffer` → Metal texture cache) | **NDK `AMediaCodec`** (`Surface` / `AImageReader` → `AHardwareBuffer`) |
| `IHwEncoderPolicy` | Выбор аппаратного энкодера, параметры пресета/цвета, fallback | NVENC → QSV → AMF → MF → fallback | VAAPI → NVENC → QSV → fallback | VideoToolbox (H.264/HEVC) → fallback | NDK `AMediaCodec` (Surface input) → fallback |
| `IAudioSink` | Вывод 48 кГц stereo float32 + аудиочасы | `WASAPI` (готово) | `PipeWire` / `PulseAudio` (или `miniaudio` MIT как единый POSIX-бэкенд) | `CoreAudio` (`AudioUnit` / `AVAudioEngine`) | **Oboe** (AAudio / OpenSL ES, Apache 2.0) |
| `ITextRenderer` | Растеризация текстовых клипов с системными/проектных шрифтами и кэшем | `Direct2D / DirectWrite` (готово) | `Pango + Cairo` или `FreeType + HarfBuzz` | `CoreText + CoreGraphics` | `FreeType + HarfBuzz` (или Android Canvas через JNI при редком кэше) |
| `IMediaIoSource` | Чтение локальных файлов и Android `content://` дескрипторов | POSIX/UTF-8 путь (FFmpeg `file:`) | POSIX путь | POSIX путь (+ security-scoped bookmark на macOS/iOS) | Custom `AVIOContext` поверх `dup(fd)` (`pread`/`lseek`) + путь для app-private |

### 3.2 Dart Platform Services PAL (`lib/platform/`)

Все 10 Windows-зависимостей из `lib/` выносятся за чистые интерфейсы с регистрацией через Riverpod (`platformServicesProvider`):

1. **`SecureVault`** (замена прямых вызовов `WindowsDpapi`): Windows — текущий `DPAPIv1:` (100 % обратная совместимость); Linux — Secret Service (`libsecret` / D-Bus); macOS/iOS — Keychain; Android — Android Keystore (`AES-256-GCM` + Tink/DataStore).
2. **`PkceCrypto`**: заменить `bcrypt.dll` в `oauth_pkce_helper.dart` на уже подключённый `package:crypto` (`sha256.convert`) — работает одинаково и безопасно на всех 5 платформах.
3. **`TimeZoneService`** (замена `icu.dll`): Windows — системный `icu.dll` (или общий IANA); Linux — системный `libicuuc`/`tzdata`; macOS/iOS — `NSTimeZone`/`CFTimeZone`; Android — `java.time.ZoneId`/`ZoneRules` (API 26+) или компактный bundled IANA `tzdb` (единый код без платформенных расхождений!).
4. **`PlatformFileOps`**: атомарная запись (`MoveFileExW` на Windows, POSIX `rename()` на остальных), свободное место (`GetDiskFreeSpaceExW` vs `statvfs`/`StatFs`), детекция `ENOSPC` (`ERROR_DISK_FULL`/`ERROR_HANDLE_DISK_FULL` vs POSIX `ENOSPC = 28`), медиа-пикер / MediaStore экспорт.
5. **`OAuthSessionLauncher`**: desktop — локальный loopback + системный браузер; Android — Custom Tabs / Auth Tab + App Links; iOS — `ASWebAuthenticationSession`.
6. **`NativeLibraryLoader`**: `vexumi_engine.dll` (Windows), `libvexumi_engine.so` (Linux/Android), `vexumi_engine.framework` / `libvexumi_engine.dylib` (macOS/iOS).
7. **`BackgroundJobHost` & `AppLifecycleBridge`**: desktop — `vexumi/window_lifecycle` (suspend/resume/timeChanged/close/flashTaskbar) + in-process scheduler; мобильные — Foreground Service + WorkManager / `BGProcessingTask` + системные уведомления.

---

## 4. Аппаратные кодеки по платформам, требования, лицензии (LGPL) и патенты

### 4.1 Матрица кодеков и запасных путей

| Платформа | Приоритет аппаратного декодирования | Приоритет аппаратного кодирования (экспорт) | Запасной путь (FFmpeg / OS SW) | Официальные требования и ограничения |
|---|---|---|---|---|
| **Windows** | `D3D11VA` (NVDEC / Intel / AMD через один API) | `h264_nvenc` / `hevc_nvenc` → `h264_qsv` / `hevc_qsv` → `h264_amf` / `hevc_amf` → `h264_mf` / `hevc_mf` | FFmpeg LGPL SW decode (`h264`, `hevc`, `dav1d`); encode: `h264_mf` (OS SW MFT) → `libopenh264`* / VP9 / AV1 | Windows 10/11. **NVENC:** динамическая загрузка через MIT `ffnvcodec`; лимит одновременных сессий на потребительских GeForce — 8–12 (RTX 30/40/50 по официальной матрице NVIDIA), на Workstation — без лимита. **QSV:** Intel oneVPL (Media SDK устарел). **AMF:** драйвер Adrenalin (VCN). **MF:** встроен в ОС. |
| **Linux** | `VAAPI` (Intel/AMD) → `NVDEC` (NVIDIA) → `Vulkan Video` | `h264_vaapi` / `hevc_vaapi` → `h264_nvenc` / `hevc_nvenc` → `h264_qsv` | FFmpeg LGPL SW decode; encode: `libvpx` / `libsvtav1` / `libopenh264`* | `libva` + драйверы: Intel `intel-media-driver` (`iHD`, Broadwell+/Arc), AMD `mesa` (`libva-mesa-driver` / `radeonsi`), NVIDIA проприетарный драйвер. Нет единого системного SW H.264, как Media Foundation. |
| **macOS** | **VideoToolbox** (H.264, HEVC, ProRes на Apple Silicon) | `h264_videotoolbox` / `hevc_videotoolbox` (+ ProRes) | FFmpeg LGPL SW decode (MKV/VP9/AV1) | macOS 11+. Системный фреймворк Apple, zero-copy `CVPixelBuffer`/`IOSurface` → Metal. |
| **Android** | **NDK `AMediaCodec`** (`Surface` / `AHardwareBuffer`, API 29+) | **NDK `AMediaCodec`** (`COLOR_FormatSurface` — H.264/HEVC) | OS SW `c2.android.*` через `AMediaCodec`; FFmpeg LGPL SW decode для нестандартных форматов | Android 10+ (API 29) рекомендуется для zero-copy `HardwareBuffer` + `SurfaceProducer`. Жёсткие лимиты на число одновременных декодеров (часто 2–6 для 1080p, 1–2 для 4K) → пул декодеров должен ограничиваться динамически. |
| **iOS** | **VideoToolbox** (`VTDecompressionSession`) | **VideoToolbox** (`VTCompressionSession`) | FFmpeg LGPL SW decode (опционально; см. §4.2 про App Store) | iOS 14+. При уходе в фон сессия VideoToolbox инвалидируется (`kVTInvalidSessionErr`) — требуется пересоздание при возврате. |

### 4.2 Требования лицензии LGPL v2.1+ (обязательно для всех платформ)
1. **Сборка FFmpeg строго без `--enable-gpl` и без `--enable-nonfree`:** запрещены `libx264`, `libx265`, `libfdk_aac` и GPL-фильтры. Все перечисленные аппаратные кодеки (NVENC через `ffnvcodec`, QSV/oneVPL, AMF, MF, VAAPI, VideoToolbox, MediaCodec) **совместимы с чистым LGPL**.
2. **Только динамическая линковка** (возможность пользователю заменить библиотеки FFmpeg):
   - Windows: `.dll` (уже соблюдается).
   - Linux: `.so` (рядом с бинарником или системные в Flatpak/AppImage).
   - macOS: `.dylib` / dynamic `.framework` в `Contents/Frameworks`.
   - Android: `.so` в `lib/<abi>/` (раздельные ABI: `arm64-v8a`, опционально `x86_64` для эмулятора).
   - **Особое внимание на iOS (App Store):** динамические `.framework` поддерживаются iOS, но подпись/DRM App Store юридически спорен с пунктом LGPL v2.1 §6 о праве пользователя пересобрать/заменить библиотеку. **Безопасная стратегия для iOS:** для основных форматов (MP4/MOV, H.264/HEVC/AAC) использовать чисто системные **AVFoundation + VideoToolbox + AudioToolbox** (без FFmpeg в критическом пути), либо при включении FFmpeg динамического `.framework` заранее проконсультироваться по условиям распространения и приложить объектные файлы/relink-инструкцию.
3. **Дистрибуция исходников и уведомлений:** публиковать точный архив исходников FFmpeg использованной версии, точные флаги `./configure`, патчи (если есть), текст `COPYING.LGPLv2.1` и атрибуцию в экране «О программе» и `THIRD_PARTY_NOTICES.md`.

### 4.3 Патентные ограничения (H.264 / HEVC / AAC)
- **Аппаратные и системные кодеки ОС** (`h264_mf`, VideoToolbox, MediaCodec, драйверы NVENC/QSV/AMF/VAAPI): патентная лицензия покрывается производителем ОС/GPU — приложение лишь вызывает системный API.
- **Ловушка с Cisco OpenH264 (`libopenh264`*):** сам код под BSD-2, но **Cisco оплачивает роялти MPEG LA / Via LA ТОЛЬКО за официальные предкомпилированные бинарники Cisco, загружаемые на устройство пользователя напрямую у Cisco**. Самостоятельно скомпилированный и вшитый в FFmpeg/инсталлятор `libopenh264` **НЕ покрывается** патентным соглашением Cisco!
- **Программные декодеры FFmpeg H.264/HEVC и кодировщик AAC:** программные реализации патентованных кодеков в коммерческом/массовом продукте (свыше бесплатного порога Via LA — исторически 100 000 установок/год для AVC; для HEVC отдельные пулы Via LA / Access Advance) требуют юридической оценки.
- **Практическая политика Vexumi:**
  1. На всех платформах **приоритет №1 — системные/аппаратные кодеки ОС** (и видео, и AAC: `aac_mf`, `aac_at`, Android `AMediaCodec` AAC).
  2. Не полагаться на самособранный `libopenh264` как на «бесплатный» патентный щит — для SW-fallback использовать либо royalty-free кодеки (VP9/AV1 + Opus), либо опциональную загрузку официального бинарника Cisco по запросу.
  3. Перед коммерческим релизом (>100k установок) — отдельная юридическая проверка патентного покрытия по целевым регионам и платформам.

---

## 5. Android: ограничения платформы и мобильный интерфейс таймлайна

### 5.1 Что сложно или невозможно на Android

| Область | Проблема на Android | Архитектурное решение |
|---|---|---|
| **Доступ к файлам (Scoped Storage, API 30+)** | Нельзя читать произвольные пути; галерея/пикер отдаёт `content://` URI, который C++ FFmpeg по пути не откроет. | Выбор через Android Photo Picker / SAF с `takePersistableUriPermission()`. Для C++ движка: нативный `AVIOContext` поверх `ParcelFileDescriptor` (`dup(fd)` + `pread`/`lseek`) без копирования исходников. `.vxproj`, SQLite, прокси и кэш — в `getExternalFilesDir()` (обычные POSIX-пути). Готовый экспорт сохраняется через `MediaStore.Video.Media` (сразу виден в галерее). |
| **Фоновые задачи и экспорт** | Doze / App Standby / OEM-убийцы останавливают фоновые потоки и `Timer`. Android 14+ требует `foregroundServiceType`; **Android 15 (API 35) ограничивает `mediaProcessing` и `dataSync` 6 часами за 24 ч** с жёстким `onTimeout()` (иначе ANR). | Активный экспорт — в `ForegroundService` типа `mediaProcessing` с уведомлением прогресса и кнопкой отмены, обязательной обработкой `onTimeout()` и немедленным `stopSelf()`. Активная выгрузка — `dataSync` FGS или API 34+ `UserInitiatedDataTransferJob` через `WorkManager`. |
| **Планировщик публикаций (этап 9.5)** | **Невозможно 1-в-1:** вечный фоновый `Timer` 60 с, lock-файл и тихий старт `dataSync` FGS из фона запрещены (Android 12+). | 1) **YouTube `platformScheduled` (`publishAt`):** работает идеально — загрузка сразу через FGS/WorkManager, публикация на стороне YouTube, сверка статуса периодическим `WorkManager`. 2) **TikTok / Instagram локальное расписание:** вместо ненадёжной скрытой отправки — точное системное уведомление-напоминание (`WorkManager` / `AlarmManager`) с кнопкой «Опубликовать сейчас», запускающей FGS при нажатии пользователем (плюс опционально `ExpeditedWork` для быстрой сверки). |
| **OAuth (YouTube, TikTok, Instagram)** | Локальный HTTP-сервер `127.0.0.1` ненадёжен (ОС усыпляет приложение, пока открыт браузер) и не рекомендован Google на мобильных. | **Chrome Custom Tabs / Auth Tab** (`androidx.browser`) + **Android App Links (HTTPS)** (или custom scheme для YouTube Android OAuth) + PKCE через `package:crypto` (исправляет заглушку `bcrypt.dll`). Существующие OAuth-брокеры TikTok/Instagram адаптируются добавлением мобильного redirect URI. |
| **DPAPI → безопасное хранилище** | `crypt32.dll` отсутствует. | `SecureVault` поверх **Android Keystore** (`AES-256-GCM`, аппаратный ключ / StrongBox) + зашифрованное хранилище в app-private файле / Jetpack DataStore (без проблемного `EncryptedSharedPreferences`). |
| **ОЗУ, нагрев и пул декодеров** | Бюджет ОЗУ 400–800 МБ (против 32 ГБ на ПК); на многих SoC лимит 2–6 одновременных HW-декодеров. | Адаптивный `cache_budget_mb` (64–128 МБ на телефоне), `kMaxDecodersPerPath = 1–2` на Android, превью 540p/720p по умолчанию, автопредложение прокси для 4K/60fps, мониторинг `PowerManager.ThermalStatus`. |
| **Локальный ИИ / Whisper** | Запуск внешних бинарников из data-каталога запрещён (W^X, Android 10+). | ИИ по умолчанию выключен (`ai_disabled`); облачные провайдеры работают по HTTPS; локальный Whisper на Android (NDK `.so`) — вне первого этапа. |

### 5.2 Первый набросок мобильного интерфейса таймлайна

Существующий `_buildMobileTouchLayout` в `editor_workspace.dart` имеет жёсткий превью 230 px, десктопный таймлайн с прокруткой колесом и нижние вкладки, которые полностью скрывают таймлайн при открытии инспектора.

Новая мобильная раскладка (Edge-to-Edge с `SafeArea`, **без пустого места**, все цели нажатия **≥ 48×48 dp**, шрифты только **Google Sans** и **JetBrains Mono**, везде **FluentIcons**):

```text
┌─────────────────────────────────────────────┐
│ [←]  Мой проект       [↶] [↷]  [Экспорт ▲]  │  ← 48 dp: компактная верхняя панель
├─────────────────────────────────────────────┤
│                                             │
│                                             │
│         КРУПНОЕ ПРЕДПРОСМОТР-ОКНО           │  ← 40–44 % высоты экрана
│     (жесты: перетаскивание, щипок,          │    (под 9:16 и 16:9 без мёртвых полей;
│      поворот клипа/текста, снап к центру)   │     остаётся видимым при открытии шторки!)
│                                             │
├─────────────────────────────────────────────┤
│ [▶]  00:12.04 / 01:05.00   [1/2] [⛶]       │  ← 48 dp: транспорт (tnum / JetBrains Mono)
├─────────────────────────────────────────────┤
│     00:05       00:10   ▼   00:15           │  ← 32 dp линейка + ручка плейхеда ≥ 48 dp
│  ┌──────────────────────┼────────────────┐  │
│V │[  Клип 1 (кадры)   ]│[ Клип 2  ] [+] │  │  ← 68 dp видеодорожка (ручки trim 48 dp)
│T │        [ Текст ]     │                │  │  ← 48 dp текстовая дорожка
│A │ ▁▃▇▅▂▁▃▅▆▇▅▃▁        │ ▂▄▆▅▃▂▁        │  │  ← 48 dp аудиодорожка (волна)
│  └──────────────────────┼────────────────┘  │  ← 36–40 % высоты: просторный таймлайн
│  (щипок = масштаб времени, 1 палец = скролл)│    без левой десктопной колонки!
├─────────────────────────────────────────────┤
│ [Медиа] [Разрез] [Текст] [Звук] [Ключи] ... │  ← 60 dp: контекстная нижняя панель (≥48dp)
└─────────────────────────────────────────────┘
```

**Ключевые UX-принципы мобильной раскладки:**
1. **Нет пустых боковых панелей:** левая колонка заголовков дорожек (`Mute/Lock/Hide`) убирается с экрана — компактный значок дорожки (32 dp визуально, 48 dp зона нажатия) выезжает только по тапу/свайпу слева.
2. **Контекстная нижняя панель инструментов (≥ 48×48 dp каждая кнопка, горизонтальный скролл):**
   - *Ничего не выбрано:* Добавить медиа, Текст, Аудио, Холст/Формат, График ключей, Очередь публикаций, Настройки.
   - *Выбран клип:* **Разрезать** (1 тап по плейхеду!), Обрезка, Скорость, Трансформ/Кроп, Ключи, Громкость, Дублировать, Удалить.
3. **Шторка параметров не перекрывает превью:** выбор инструмента (например, «Цвет», «Скорость», «Текст») заменяет **только нижнюю зону таймлайна** компактной панелью с крупными слайдерами (48 dp высота трека) и кнопкой «Готово» — пользователь в реальном времени видит результат на крупном превью сверху.
4. **Жесты таймлайна:**
   - **Щипок двумя пальцами (pinch-to-zoom):** масштабирование `zoomPxPerSec` с якорем в точке между пальцами (как `ScaleGestureRecognizer` по горизонтали, без конфликта с вертикальной прокруткой).
   - **Скраб по линейке или центральной ручке плейхеда (≥ 48 dp):** плавный скраб с тактильным откликом (`HapticFeedback.selectionClick`) на границах клипов и маркерах.
   - **Выделение клипа:** жирные крайние ручки trim (зона захвата 48 dp с выносом наружу, чтобы палец не перекрывал кадр среза).
   - **Долгое нажатие на клип:** перенос по времени и между дорожками с автопрокруткой у краёв экрана.
5. **Альбомная ориентация (телефон горизонтально / планшет):** превью слева (~55 % ширины) + компактные свойства справа, таймлайн на всю ширину снизу — плавный переход по брейкпоинту без отдельного приложения.

---

## 6. Этапы, порядок работ, критерии приёмки и оценка трудозатрат

> **Принцип порядка работ:** сначала закрываем измеренные проблемы предпросмотра на Windows (9.6.7.1–9.6.7.5), чтобы не тиражировать баги на 4 ОС. Затем выделяем PAL без поломки Windows, проверяем на Linux, строим общий Apple-бэкенд (macOS), выходим на Android (+ мобильный UI) и завершаем iOS. *(Примечание: мобильный UI на Flutter можно вести параллельно с Linux/macOS.)*

| Этап | Содержание | Критерии приёмки | Рекомендуемая модель / effort | Оценка (порядок величины) |
|---|---|---|---|---|
| **P0** (9.6.7.1–9.6.7.5) | Завершение плана `PLAN_9_6_7.md` на Windows: GPU-fence (П1), сетка кадров + предвыборка (П2), слияние seek (П4), лёгкий FFI трансформ (П5), `tnum` + `Ticker` + `select` UI (П6–П7). *(9.6.7.6 zero-copy D3D11VA можно делать здесь или в P1.)* | Все критерии `PLAN_9_6_7.md` §5: 0 тёмных кадров, 1080p60 ≤ 1 пропуска / 12 с, seek ≤ 150 мс (GOP 120), 200 клипов p95 < 16,7 мс, 0 px дёрганья транспорта, 259+ тестов PASS. | Opus 5.5 high (9.6.7.1–3), Sonnet 5.5 high (9.6.7.4–5) | **1–2 недели** |
| **P1** — Выделение PAL (Windows зелёный) | Извлечь C++ интерфейсы (`IGpuCompositor`, `IHwDecodeContext`, `IHwEncoderPolicy`, `IAudioSink`, `ITextRenderer`, `IMediaIoSource`) и Dart PAL (`SecureVault`, `PkceCrypto` на `crypto`, `TimeZoneService`, `PlatformFileOps`, `OAuthSessionLauncher`, `NativeLibraryLoader`, `BackgroundJobHost`). Обернуть существующий Windows-код без смены поведения. | На Windows: `flutter analyze` чисто, все тесты PASS, `vexumi_engine_tests` (9 468 паритет max=0) PASS, Windows Release без регрессий; ноль прямых импортов `crypt32`/`bcrypt`/`icu`/`kernel32` вне `platform/windows/`. | Opus 5.5 high (C++ PAL), Sonnet 5.5 high (Dart PAL) | **1–1,5 недели** |
| **P2** — Порт на Linux | CMake + системный/bundled FFmpeg LGPL; `GpuCompositorGl` + `FlTextureGL`; `VAAPI` + `NVENC` encode/decode; `PipeWire/PulseAudio` sink; `FreeType+HarfBuzz` (или Pango) text; `libsecret` SecureVault; системный ICU/tzdb; CI-сборка с ASan/UBSan. | `flutter build linux --release` PASS; `vexumi_engine_tests` (9 468 паритет) PASS под ASan/UBSan; 1080p60 превью без мерцания, аппаратный экспорт VAAPI/NVENC + SW fallback; открытие `.vxproj` с Windows без отличий. | Opus 5.5 high | **2–3 недели** |
| **P3** — Порт на macOS (общий Apple-бэкенд) | Общий `src/platform/apple/`: Metal-композитор + `FlutterTexture`/`CVPixelBuffer` zero-copy; `VideoToolbox` HW decode/encode; `CoreAudio` sink; `CoreText` text; Keychain SecureVault; `NSTimeZone`. | `flutter build macos --release` PASS (arm64 + x64); zero-copy 4K60 превью через VideoToolbox→Metal; экспорт H.264/HEVC VideoToolbox; все unit/parity тесты PASS; LGPL `.dylib` проверены. | Opus 5.5 high | **2–3 недели** |
| **P4** — Мобильный UI таймлайна (Flutter) | Новая адаптивная мобильная раскладка `EditorWorkspace` + сенсорный `TimelinePanel`: крупное превью сверху, pinch-to-zoom, 48 dp цели нажатия, ручки trim 48 dp, контекстная нижняя панель, шторки параметров поверх таймлайна (превью видно всегда), портрет + альбом. | Widget-тесты: все интерактивные элементы ≥ 48×48 dp, pinch-to-zoom меняет масштаб без скачка, 8 тем × RU/EN × узкие экраны (360×640, 390×844, 412×915) без RenderFlex overflow, правила UI из `CLAUDE.md` соблюдены, десктопная раскладка не затронута. | Sonnet 5.5 high | **1,5–2 недели** |
| **P5** — Порт на Android | NDK CMake + FFmpeg LGPL `.so` (`arm64-v8a`); GLES3/Vulkan композитор поверх `SurfaceProducer`/`AHardwareBuffer`; NDK `AMediaCodec` HW decode/encode (`Surface`); `Oboe` audio; `FreeType+HarfBuzz` text; `AVIOContext` для SAF `fd`; `MediaStore` экспорт; Android Keystore; Custom Tabs OAuth; Foreground Service (`mediaProcessing`/`dataSync`, Android 15 `onTimeout`) + WorkManager напоминания для 9.5. | Сборка release APK/AAB; тестирование на реальном Android-устройстве (API 29–35): импорт из галереи без копирования, плавное превью 1080p, аппаратный экспорт `AMediaCodec` в галерею с уведомлением, OAuth + Keystore, расход ОЗУ ≤ 400 МБ на 1080p, `vexumi_engine_tests` на устройстве PASS. | Opus 5.5 max (NDK/MediaCodec/Surface), Sonnet 5.5 high (Android Kotlin/Dart glue) | **4–6 недель** |
| **P6** — Порт на iOS | Переиспользование `src/platform/apple/` (Metal, VideoToolbox, CoreAudio, CoreText, Keychain) + мобильный UI из P4; iOS PhotosPicker + security-scoped URLs; `ASWebAuthenticationSession`; `BGProcessingTask` + обработка `kVTInvalidSessionErr` при сворачивании; аудит LGPL/AVFoundation для App Store. | Release IPA на физическом iPhone (iOS 15+); стабильное сворачивание/разворачивание во время редактирования и экспорта; паритет проектов `.vxproj` с Windows/Android; прохождение App Store линтов и LGPL-чеклиста. | Opus 5.5 high | **2–3 недели** |

**Суммарный порядок величины:** **~3–4,5 месяца** последовательной разработки одного инженера (или ~2–3 месяца при параллельной разработке P4 мобильного UI и P2/P3).

---

## 7. Основные риски и меры снижения

1. **Фрагментация Android `AMediaCodec` и лимиты декодеров:** разные чипсеты (Snapdragon, Dimensity, Exynos, Tensor) имеют несовместимые YUV-форматы буферов и лимит 2–6 одновременных декодеров. *Мера:* работать через `COLOR_FormatSurface` + `AHardwareBuffer` (обходит YUV-padding баги), динамически ограничивать `MediaDecoderPool` на Android (1–2 слота) и тестировать минимум на 2–3 разных SoC.
2. **Несовместимость системного Flutter (3.50.1 vs 3.47.9):** проект сейчас привязан к локальному Flutter 3.47.9; для Android/iOS/macOS в 2026+ потребуются актуальные NDK/Xcode/AGP совместимости. *Мера:* выделить короткий аудит совместимости Flutter SDK перед P5/P6, не смешивать обновление Flutter с переносом движка.
3. **LGPL на iOS и патенты H.264/HEVC:** App Store DRM + самособранный `libopenh264` создают юридические риски. *Мера:* системные кодеки ОС по умолчанию на всех платформах; на iOS предпочесть AVFoundation/VideoToolbox вместо FFmpeg для стандартных MP4/MOV; зафиксировать политику SW-кодеков до публичного релиза.
4. **Дублирование шейдеров между D3D11 / GL / Metal / Vulkan:** 4 графических API. *Мера:* композитор Vexumi имеет минимальный набор проходов (YUV→RGB, quad transform/crop/alpha/fade, blur) — держать его компактным, а при появлении > 5 фильтров внедрить build-time кросс-компиляцию через `SPIRV-Cross`.
5. **Потеря стабильности Windows во время рефакторинга PAL:** *Мера:* на каждом подэтапе P1–P6 обязательный прогон Windows CI (`flutter analyze`, `flutter test`, `vexumi_engine_tests`, `flutter build windows --release`).

---

## 8. Вопросы к пользователю перед стартом

1. **Порядок портов и доступное железо:** есть ли у вас сейчас доступ к macOS (Mac для сборки/тестирования P3/P6) и реальному Android-устройству? Если Android важнее macOS (или Mac нет под рукой), порядок легко поменять на **P0 → P1 → Linux → Android (+ мобильный UI) → macOS → iOS** без изменения архитектуры.
2. **Приоритет этапа P0 (9.6.7.1–9.6.7.5):** подтверждаете ли, что сначала закрываем плавность предпросмотра на Windows (9.6.7.1–9.6.7.5), и только потом начинаем выделение PAL (P1)? И нужен ли сразу 9.6.7.6 (zero-copy 4K60 D3D11VA) в P0 или после P1?
3. **Политика публикации на Android (этап 9.5):** устраивает ли для TikTok/Instagram на Android модель «YouTube по серверному `publishAt` + напоминание с запуском отправки в 1 тап для TikTok/Instagram» (вместо ненадёжной скрытой фоновой отправки)?
4. **Минимальные версии ОС:** ориентируемся на **Windows 10+, Ubuntu 22.04+ / современный Linux (Wayland/X11), macOS 12+, Android 10 (API 29)+, iOS 15+**? (API 29 сильно упрощает и ускоряет zero-copy `HardwareBuffer` + `SurfaceProducer` на Android.)
5. **FFmpeg на iOS и SW-кодеки:** согласны ли сделать упор на системные кодеки ОС везде, а для программного fallback использовать royalty-free (VP9/AV1) вместо вшитого самособранного `libopenh264`, и на iOS минимизировать зависимость от FFmpeg?

### Решения пользователя

1. **Порядок портов:** `Linux → Android (+ мобильный UI) → macOS → iOS`; macOS и iOS — только при наличии Mac.
2. **Приоритет P0 и 9.6.7.6:** сначала P0 (`9.6.7.1–9.6.7.5`), а `9.6.7.6` (zero-copy 4K60) делается после PAL как часть `IHwDecodeContext`.
3. **Схема 9.5 на Android:** подходит (YouTube `publishAt` + напоминание в один тап для TikTok и Instagram); актуальные ограничения API перепроверить перед реализацией.
4. **Минимальные версии ОС:** Windows 10+, Linux (Wayland/X11), Android 10 (API 29)+; цель на будущее — macOS 12+ и iOS 15+.
5. **Кодеки:** системные кодеки ОС + запасной вариант на свободных кодеках, без вшитого `libopenh264`.
