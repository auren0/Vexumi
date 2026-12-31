@AGENTS.md

# Vexumi Studio — заметки для Claude

Windows-видеоредактор. Flutter/Dart + Riverpod, SQLite (`sqlite3`), C++ движок (FFmpeg, Direct3D 11) через FFI.

## Где что
- Состояние и история этапов: `PROGRESS.md` (читать частями, сначала последние разделы).
- План текущего этапа 9.5 (очередь и планировщик публикаций): `docs/PLAN_9_5.md`.
- Публикации: `lib/integrations/publish_*.dart`, клиенты `*_publish_client.dart`, точка исполнения `executePublishOperation()` в `publish_operations.dart`.
- SQLite: `lib/data/sqlite_cache_service.dart`. Lifecycle/выход: `lib/main.dart`, `windows/runner/flutter_window.cpp`.
- ROADMAP.md отсутствует; дорожная карта — в `docs/PLAN_9_5.md` и `PROGRESS.md`.

## Постоянные правила
- Не переписывать архитектуру; не создавать второй механизм публикации — только существующие адаптеры.
- Не менять форматы сериализации (`schemaVersion: 1`) и публичные интерфейсы без необходимости.
- Проект в git, он служит резервной копией (копии файлов вне проекта не нужны); работать в ветке этапа, пушить только после подтверждения.
- Не удалять пользовательские проекты, видео, черновики, шаблоны, SQLite.
- Не вызывать `ensureSemantics()` раньше подключения Windows Accessibility Bridge; не отключать доступность.
- Без Windows Service, скрытых процессов, wake timers без отдельного согласования.
- Реальные внешние публикации — только с явного разрешения пользователя.
- Заглушки только в изолированных тестах; тесты не ослаблять.
- ИИ по умолчанию выключен (`ai_disabled`). Новая ИИ-функция скрывается в UI и проверяет настройку в точке запуска (`vexumi_ai_service.dart`).

## Правила UI
- Только два шрифта во всём приложении: **Google Sans** (по умолчанию) и **JetBrains Mono** (моноширинный текст, таймкоды, код); другие шрифты не добавлять.
- Все `Switch` должны быть маленькими и одинакового размера (`36×20`) во всём приложении: использовать только `VexumiSwitch` (`lib/ui/widgets/common/vexumi_switch.dart`) или `CompactSwitchTile` (`lib/ui/widgets/common/compact_switch_tile.dart`); прямые `Switch`, `SwitchListTile`, `CupertinoSwitch` вне `vexumi_switch.dart` запрещены (защита: `test/stage9_6_8_switch_guard_test.dart`).
- Везде использовать `FluentIcons` (`fluentui_system_icons`); у каждого пункта выпадающего списка и меню должна быть своя `FluentIcon` (существующие иконки не переделывать без отдельной задачи).
- Не использовать `contentPadding: EdgeInsets.zero` (и другие нулевые отступы) в `ListTile`, `SwitchListTile`, `CheckboxListTile`, `RadioListTile`, `ExpansionTile` (защита: `test/stage9_6_6_listtile_guard_test.dart`), и всегда скруглять углы `ListTile` (`RoundedRectangleBorder`).
- Подсветка состояний (selected, hover, pressed, focus) всегда повторяет форму и скругление элемента и целиком помещается внутри него; внутренние отступы задаются внутри `InkWell`/`DropdownButton`, а не снаружи. Для выпадающих списков, сегментных переключателей и кастомных пилюль/чипов использовать общие виджеты `VexumiDropdown`, `VexumiSegmentedToggle`, `VexumiSelectablePill` (`lib/ui/widgets/common/vexumi_controls.dart`) и единые темы кнопок/чипов/меню в `vexumi_theme.dart`.

## Проверки
Системный Flutter 3.50.1 несовместим с проектом. Проверки — только на `C:\Users\auren\Documents\Dev\flutter-3.47.9\bin\flutter` (локальный клон тега 3.47.9, Engine 89c39edfdf).
- Новая машина: включить режим разработчика Windows (без симлинков плагины не собираются) и запустить `scripts/fetch_deps.ps1` (FFmpeg, nlohmann/json).
- Перед `flutter test` собрать движок в `native/vexumi_engine/build` (тесты грузят DLL оттуда):
  `cmake -S native/vexumi_engine -B native/vexumi_engine/build`, затем `cmake --build native/vexumi_engine/build --config Release`.
```
flutter analyze
flutter test
flutter build windows --release
```
- C++: `build/windows/x64/vexumi_engine_build/Release/vexumi_engine_tests.exe` (цель из `native/vexumi_engine/CMakeLists.txt`, подключена через `windows/CMakeLists.txt`; сверять SHA-256 нативной DLL с Release).
- Release: `build/windows/x64/runner/Release/vexumi.exe`.
- GUI/MSAA — в изолированном QA-профиле с синтетическими аккаунтами и loopback-endpoints.

## Экономия токенов
- Сначала Grep/Glob по именам, потом читать только нужные фрагменты. Не читать `build/`, `.dart_tool/`, `native/third_party/`, сгенерированные файлы.
- Вывод тестов/сборки фильтровать до ошибок и итоговой сводки.
- Не повторять завершённые исследования; опираться на `docs/PLAN_9_5.md` и `PROGRESS.md`.
- Субагентов — только при явной необходимости. Документация платформ — только официальная.
- Перед подэтапом указывать рекомендуемую модель (Sonnet 5.5 / Opus 5.5) и effort.
- При прерывании: обновить `PROGRESS.md` (изменённые файлы, тесты, незавершённое, следующее действие).
