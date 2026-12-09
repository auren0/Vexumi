# Этап 9.5 — Persistent Publish Queue & Scheduler (план 9.5.1)

Статус: архитектурный план, 2026-12-05. Исходники не менялись. Тесты и сборка на этом шаге не запускались.
Цифры прошлых отчётов (120/120, 23/23, analyze, Release, MSAA) **не перепроверены**.

## 0. Фактическое состояние (проверено по коду)

| Область | Где | Факт |
|---|---|---|
| Модели | `lib/integrations/publish_models.dart` | `PublishDraft` (schemaVersion 1, содержит `attempts`), `PublishAttempt` (+`history`, `blocksNewDelivery`, `advance`), `PublishMetadata` (common + overrides), `MetadataTemplate` |
| Состояния | `lib/integrations/publish_transfer.dart` | `PublishOperation` (youtubeVideo, tiktokDirectPost, tiktokInbox, instagramReels), `PublishOperationState` (16 значений), `publishRetryDelay(Retry-After)` |
| Адаптеры | `lib/integrations/publish_platform_adapter.dart` | `PublishPlatformAdapter` + YouTube/TikTok/Instagram, `publishAdapterFor()` |
| Исполнение | `lib/integrations/publish_operations.dart` | `executePublishOperation()` — единственная точка: дедупликация по sha256+account+destination, `prior` для resume, staging-копия, проверка mtime/size/SHA-256, токен, DPAPI-сессия, файл-лок Instagram |
| Глобальный гейт | `platform_integrations_service.dart` | `publicationState.isPublishing` — одна активная передача на процесс |
| SQLite | `lib/data/sqlite_cache_service.dart` | `publish_drafts`, `publish_attempts`, `publish_templates` (id, updated_at, document JSON). **Нет** `PRAGMA user_version`, транзакций, `busy_timeout`, WAL. Миграции ad hoc (`CREATE IF NOT EXISTS` + `PRAGMA table_info`) |
| Lifecycle | `lib/main.dart`, `windows/runner/flutter_window.cpp` | `AppLifecycleListener.onExitRequested` и канал `vexumi/window_lifecycle` → `prepareForShutdown()` (8 с). Публикации при выходе не учитываются. Single-instance guard нет. Обработки WM_POWERBROADCAST нет |
| UI вызова | `publish_studio_delivery.dart` | Диалог подтверждения (TikTok creator_info, consent, YouTube kids/synthetic, Instagram AI) → `_deliveryMetadata()` → `executePublishOperation(confirmed: true)` |
| Расписание | — | Нет ни кода, ни полей (`publishAt` и т.п. отсутствуют) |
| Retry-After | `PlatformUploadResult` | Поля `retryAfter` нет: значение теряется вне клиентов |
| Legacy | `confirmAndUploadVerifiedExport`, `publishProject`, `retryLastUpload` | Используется только тестами `platform_integrations_test.dart`. Не трогаем |

Расхождения с handoff: нет Git, нет ROADMAP.md; системный Flutter 3.50.1 несовместим, изолированный SDK 3.47.9 по известным путям не найден; черновик хранит копию attempts при отдельной таблице attempts (двойное хранение); `PublishDestination.isLocalOnly` включает `instagramReels` (legacy-семантика старого пути).

## 1. Что поддерживают платформы (официальные документы, проверено 2026-12-05)

| Платформа | Серверное расписание | Ограничения, важные для очереди |
|---|---|---|
| YouTube | **Да**: `status.publishAt` (ISO 8601), только при `privacyStatus=private` и если видео ни разу не публиковалось; время в прошлом → публикация сразу. Изменение через `videos.update` (50 units, обязательно повторить `privacyStatus=private`) | `videos.insert` — отдельный bucket, по умолчанию 100 загрузок/сутки и 100/мин на проект; прочее 10 000 units/сутки, сброс в полночь PT. [videos](https://developers.google.com/youtube/v3/docs/videos), [insert](https://developers.google.com/youtube/v3/docs/videos/insert), [quota](https://developers.google.com/youtube/v3/determine_quota_cost) |
| TikTok | **Нет** параметра расписания ни в Direct Post, ни в Upload (Inbox) | 6 запросов/мин на токен для init; ~15 постов/сутки на креатора (общий для всех клиентов); Inbox — ≤5 pending за 24 ч; `upload_url` живёт 1 час; неаудированный клиент — только SELF_ONLY и приватные аккаунты; свежий creator_info, явное согласие, без privacy по умолчанию. [direct post](https://developers.tiktok.com/doc/content-posting-api-reference-direct-post), [upload](https://developers.tiktok.com/doc/content-posting-api-reference-upload-video), [guidelines](https://developers.tiktok.com/doc/content-sharing-guidelines), [get started](https://developers.tiktok.com/doc/content-posting-api-get-started) |
| Instagram | **Нет** параметра расписания; Meta прямо рекомендует приложениям с отложенными постами самим соблюдать лимит | 100 API-публикаций за скользящие 24 ч (`GET /<IG_ID>/content_publishing_limit`); контейнер истекает через 24 ч (EXPIRED); статусы IN_PROGRESS/FINISHED/ERROR/EXPIRED/PUBLISHED, опрос ≤1/мин до 5 мин. [content publishing](https://developers.facebook.com/docs/instagram-platform/content-publishing) |

Следствие — три режима задания (`PublishJobMode`):
1. `platformScheduled` — только YouTube: загрузка сейчас (или в выбранное время) как private + `publishAt`. Публикация произойдёт при выключенном ПК.
2. `localScheduled` — Vexumi сам выполняет операцию в назначенное время, **только пока приложение запущено и ПК не спит**. TikTok Direct Post/Inbox, Instagram Reels, YouTube без publishAt.
3. `reminder` — напоминание: в назначенное время Vexumi показывает готовый MP4 и эффективные метаданные для ручной публикации (или для ручного запуска того же адаптера).

## 2. Модели (новый файл `lib/integrations/publish_queue_models.dart`)

- `PublishJob`: `id`, `draftId`, `destination`, `operation`, `accountId`, `mode`, `schedule` (`PublishSchedule`), `state` (`PublishJobState`), `attemptId` (стабильный, создаётся при постановке), `filePath`, `fingerprint` (`PublishFileFingerprint`), `metadataSnapshot` (тот же формат, что `PublishAttempt.confirmedMetadata`), `options` (TikTok privacy/toggles/consent, Instagram cover/AI, YouTube kids/synthetic), `consentAt`, `retryCount`, `maxRetries`, `nextRunUtc`, `missedPolicy`, `lastError`, `createdAt`, `updatedAt`, `revision` (оптимистичная блокировка), `schemaVersion: 1`.
- `PublishSchedule`: `instantUtc` (истина), `timeZoneId` (IANA), `wallTime` (локальное время, как ввёл пользователь), `offsetMinutes` на момент постановки, `dstResolution` (`earlier|later|shiftedForward`).
- `PublishJobEvent`: `jobId`, `at`, `from`, `to`, `reason`, `attemptState`, `httpStatus`, `retryAfterUtc` — append-only история.
- `MissedPolicy`: `ask` (по умолчанию), `runIfWithin(Duration)`, `skip`.
- Используются существующие `PublishAttempt`/`PublishTransition` без изменения формата: задание ссылается на attempt, не дублирует его.

## 3. SQLite schema и миграции

Новый механизм версий только для publish-части: `PRAGMA user_version` (сейчас 0 у всех баз).

- v0 → v1: «зафиксировать» текущую схему (no-op, существующие таблицы уже созданы `CREATE IF NOT EXISTS`).
- v1 → v2 (в одной транзакции `BEGIN IMMEDIATE`):
  - `publish_jobs(id TEXT PK, draft_id TEXT NOT NULL, attempt_id TEXT NOT NULL UNIQUE, destination TEXT, account_id TEXT, mode TEXT, dedupe_key TEXT NOT NULL, state TEXT NOT NULL, run_at_us INTEGER NOT NULL, revision INTEGER NOT NULL, lease_owner TEXT, lease_until_us INTEGER, updated_at TEXT NOT NULL, document TEXT NOT NULL)`.
  - Время сортировки и lease — целые UTC-микросекунды (ISO-строки Dart разной длины нельзя сравнивать лексикографически). `nextRunUtc` хранится в документе, `run_at_us` = nextRunUtc ?? instantUtc.
  - Индексы: `(state, run_at_us)`, `(draft_id)`, частичный уникальный индекс против дублей: `UNIQUE(dedupe_key) WHERE state NOT IN ('cancelled','failed','skipped')`, где `dedupe_key = destinationGroup|accountId|sha256` (YouTube Video/Shorts — одна группа, как в текущей дедупликации).
  - `publish_job_events(id INTEGER PK AUTOINCREMENT, job_id TEXT NOT NULL, at TEXT NOT NULL, document TEXT NOT NULL)` + индекс `(job_id, id)`.
  - `app_settings`: ключ `publish.queue.paused` (`true/false`).
- `PRAGMA busy_timeout = 5000` при открытии (несколько экземпляров приложения). WAL не включаем без отдельного решения (меняет файлы рядом с БД).
- `user_version` выше известного → очередь работает только на чтение, показывается ошибка (защита от даунгрейда).
- Запись состояния задания + события + attempt — одна транзакция.
- Миграционные тесты: БД-фикстура v0 с реальными publish-документами → v2; повторный запуск; прерванная миграция откатывается.

## 4. Машина состояний задания

`scheduled` ⇄ `paused` (пауза задания или глобальная) → `due` → `running` → итог:
- Успех: `published`, `deliveredToInbox` (TikTok Inbox — «доведите в TikTok»), `platformScheduled` (YouTube принял publishAt; финальная сверка статуса после времени публикации).
- `waitingRetry` → `due` (только безопасные ошибки, см. §6).
- `needsAttention(reason)`: `reconciliation`, `authorization`, `validation`, `configuration`, `fileChanged`, `fileMissing`, `insufficientSpace`, `quota`, `missed`, `clockChanged`, `creatorInfoChanged`.
- Терминальные: `failed` (безопасно, повтор вручную создаёт новый attempt), `cancelled`, `skipped`.
- `cancelRequested` — пока идёт передача; итог определяется существующей логикой attempt (`cancelled` или `reconciliationRequired`).

Таблица переходов — чистая функция `PublishJobTransitions.next(job, event)`, тестируется табличными тестами. Маппинг `PublishOperationState` → `PublishJobState` — одна функция.

Редактирование (время, метаданные, файл) разрешено только в `scheduled/paused/needsAttention` без удалённого состояния (`attempt.blocksNewDelivery == false`). Удаление черновика с активными заданиями блокируется.

## 5. Scheduler Engine (`lib/integrations/publish_scheduler.dart`, Riverpod Notifier)

- Работает в процессе приложения. **Никаких** Windows Service, Task Scheduler, скрытых процессов, wake timers и запрета сна без отдельного согласования.
- Один исполнитель на машину: OS-лок `vexumi_data/publish-scheduler.lock` (как существующий `instagram-publish.lock`; ОС снимает его при крахе). Второй экземпляр показывает очередь только на чтение. Дополнительно — lease в строке задания (`lease_owner` = instanceId, `lease_until` = now+2 мин, heartbeat 30 с), захват через `UPDATE … WHERE revision = ?` в транзакции.
- Тик: таймер до ближайшего `next_run_utc`, но не реже 60 с; плюс внеочередной пересчёт при старте, resume, смене времени.
- Обнаружение сна и смены часов: пара `Stopwatch` (монотонно) + `DateTime.now().toUtc()`; расхождение > 2 мин → событие `clockJump`/`resumed`. Опционально (решение) — пересылка `WM_POWERBROADCAST`/`WM_TIMECHANGE` из `flutter_window.cpp` в существующий канал `vexumi/window_lifecycle`.
- Опоздание: если задание стало due с задержкой > grace (по умолчанию 10 мин) или после `clockJump` — применяется `MissedPolicy` (по умолчанию `ask` → `needsAttention(missed)`). Так перевод часов вперёд не публикует ничего без подтверждения.
- Выполнение: если `isPublishing` — ждать. Иначе preflight (§7) → вызов **существующего** `executePublishOperation()` с метаданными из снимка задания. Второго механизма публикации нет.
- Необходимые изменения существующего кода (минимальные):
  1. Вынести построение `PublishMetadataDraft` из `_deliveryMetadata()` UI в общую чистую функцию; UI и планировщик используют её.
  2. Защита в `executePublishOperation`: если attempt с этим `attemptId` уже есть в SQLite, а `prior == null` — отказ (сейчас так только для Instagram).
  3. `PlatformUploadResult.retryAfter` — пробросить уже читаемый заголовок.
  4. YouTube: поле `publishAt` в `PublishMetadataDraft` → `status.publishAt` + принудительно `private`; проверка в статусе после загрузки.
  5. Instagram: `content_publishing_limit` перед `media_publish`.
- Выход из приложения: если есть `running` — подтверждение; при выходе — отмена через существующий токен, задание остаётся с attempt для сверки. Если в ближайшие N часов есть `localScheduled` — предупреждение «не выполнится, пока Vexumi закрыт».
- Восстановление при старте: `running` с истёкшим lease → смотрим attempt: `blocksNewDelivery` → `needsAttention(reconciliation)` + разрешена авто-проверка статуса (`prior`, как «Check status / resume»); иначе → `due`/`waitingRetry`.

## 6. Retry, идемпотентность, защита от дублей

- Идемпотентности на стороне API нет ни у одной платформы (нет idempotency key). Защита — локальная: стабильный `attemptId`, существующий `blocksNewDelivery`, уникальный индекс заданий, глобальный гейт, OS-лок.
- Автоповтор разрешён только если attempt в `failed` и `blocksNewDelivery == false` (запросы не создали удалённого состояния), либо результат `canSafeRetry`. Новый attempt id создаётся только в этом случае.
- `reconciliationRequired` никогда не приводит к повторной отправке. Разрешена только сверка/resume существующей сессии (YouTube Range, TikTok publish_id status, Instagram container status), не более 3 раз с интервалом ≥ 1 мин.
- Backoff: `max(publishRetryDelay(attempt), Retry-After)`, лимит `maxRetries = 3`; TikTok 429 — не раньше 60 с; YouTube `quotaExceeded` — `needsAttention(quota)` с подсказкой времени сброса (полночь PT).
- Upload URL TikTok (1 ч) и контейнер Instagram (24 ч) никогда не создаются заранее — только в момент выполнения.

## 7. Файлы, токены, preflight

- При постановке: `PublishFileFingerprint.read()` (SHA-256, size, mtime) — как сейчас.
- Preflight (T-24 ч, T-1 ч, перед запуском): существование файла, size+mtime (быстро), при несовпадении → полный SHA-256; совпал → обновить mtime в снимке, нет → `fileChanged`. Файл пропал → `fileMissing` + «Указать файл», принимается только при совпадении SHA-256.
- Свободное место ≥ size × 1.1 + 256 МБ в `vexumi_data` (staging-копия существующей логики) через `GetDiskFreeSpaceExW` (пакет `ffi` уже подключён) → иначе `insufficientSpace`.
- OAuth: на T-24 ч/T-1 ч проверка подключения, scopes (`adapter.authorized`), обновление токена (`refreshPlatformToken`); Instagram — `expiresAt`. Ошибка → `needsAttention(authorization)` заранее, с уведомлением.
- TikTok при запуске: свежий `creator_info`; если сохранённая privacy недоступна или длительность > max → `creatorInfoChanged`, публикация не выполняется.
- Опция (решение): «хранить копию MP4 в данных Vexumi» на случай перемещения исходника.

## 8. Время, часовые пояса, DST

- Истина — `instantUtc`. `timeZoneId` и `wallTime` хранятся для отображения и переноса.
- Несуществующее время (переход вперёд) — UI не даёт сохранить, предлагает ближайшее допустимое. Неоднозначное (переход назад) — пользователь выбирает «раннее/позднее», по умолчанию раннее.
- Изменение правил tz после постановки: при старте пересчитываем `wallTime → UTC`; если UTC изменился — `needsAttention` с выбором «сохранить локальное время / сохранить UTC».
- Источник tz-данных (решение, §12-1).
- YouTube `publishAt` передаётся в UTC (`Z`).

## 9. UI архитектура

- Publish Studio получает вкладку «Очередь»: список заданий (фильтры по состоянию/платформе), глобальная пауза/возобновление, действия: перенести, отменить, повторить (только безопасно), проверить статус, открыть историю (`publish_job_events` + `PublishAttempt.history`).
- «Запланировать» в существующем диалоге подтверждения: тот же сбор согласий TikTok (без значений по умолчанию), YouTube kids/synthetic, Instagram AI; добавляются режим, дата/время, часовой пояс, MissedPolicy. Для TikTok creator_info запрашивается при открытии диалога и повторно при запуске.
- 9.5.4: календарь (месяц/неделя/день) по `instantUtc` в выбранной tz, перенос drag-and-drop с клавиатурной альтернативой; Semantics-метки; 8 тем через существующие `VexumiColors`.
- Уведомления: in-app баннер + `FlashWindowEx` (решение по Windows toast, §12-4).
- Riverpod: `publishQueueProvider` (репозиторий + состояние), `publishSchedulerProvider` (запуск в `AppRootShell` после `initializeApp`, остановка в `prepareForShutdown`).

## 10. Подэтапы

| Подэтап | Содержание | Приёмка |
|---|---|---|
| 9.5.2 Persistent Queue (**выполнен 2026-12-05**) | Миграционный механизм `user_version`, таблицы, модели, репозиторий, машина состояний, enqueue/edit/cancel/pause API, общая функция метаданных, guard attemptId. `retryAfter` перенесён в 9.5.3, где он используется | Табличные тесты переходов, миграции v0→v2 на фикстуре, повторное открытие БД, уникальный индекс против дублей, все прежние тесты PASS |
| 9.5.3 Scheduler Engine (**выполнен 2026-12-05**; ICU вызывается напрямую из Dart FFI, без C++; creator_info TikTok перепроверяет существующий клиент → `validation`) | Тик, OS-лок + lease, preflight, missed/clock/sleep, retry/reconciliation, YouTube publishAt, Instagram limit, TikTok creator_info, восстановление после краха, поведение при выходе | Fake clock + fake adapters; loopback HTTP; два экземпляра на одной БД → одна отправка; kill во время передачи → сверка без дубля; DST-тесты в фиксированных зонах |
| 9.5.4 Queue & Calendar UI (**выполнен 2026-12-06**; очередь — отдельный диалог из Publish Studio; YouTube `platformScheduled` требует видимость Public) | Вкладка очереди, диалог расписания, календарь, история, уведомления | Widget-тесты, 8 тем, Semantics, узкое окно |
| 9.5.5 Финальная приёмка (**выполнен 2026-12-06**; найдена и исправлена гонка загрузки аккаунтов при старте планировщика) | analyze, полный test, Release, engine tests, GUI+MSAA, перезапуск, сон/часы (ручной сценарий), логи | Отчёт с разделением «реализовано / автотест / GUI / реальный API / не проверено» |

## 11. Тестовая стратегия

- Чистые функции: переходы, маппинг состояний, retry/backoff/Retry-After, DST-резолвер, missed-policy.
- Абстракция `PublishClock` (now UTC + monotonic) — внедряется в планировщик; без новых пакетов.
- SQLite: временный каталог `init(overrideDirectory:)` (как в существующих тестах), повторное открытие, конкурентный захват lease двумя соединениями.
- Интеграция: существующие loopback-серверы и `publish_mp4_fixture.dart`; сценарии отмены, потерянного ответа, 401/403/429/503, смены файла, нехватки места (инъекция), истечения токена.
- Регресс: все тесты Publish Studio и адаптеров без ослабления.
- GUI/MSAA: изолированный профиль QA, синтетические аккаунты, loopback-endpoints. Реальные публикации — только с явного разрешения и реальными тестовыми аккаунтами.

## 12. Решения, требующие подтверждения

1. Источник tz-данных: (a) Windows ICU (`icu.dll`, Windows 10 1903+) через существующий C++/FFI — данные обновляются Windows Update, новых Dart-пакетов нет (рекомендуется); (b) пакет `timezone` (новая зависимость, база устаревает между релизами); (c) только системная зона без выбора.
2. YouTube по умолчанию: `platformScheduled` (рекомендуется — работает при выключенном ПК) или локальная загрузка в назначенное время.
3. TikTok Direct Post в `localScheduled`: документы не запрещают и не описывают отложенную отправку после согласия. Рекомендуется: разрешить с согласием на конкретное задание и повторной проверкой creator_info; альтернатива — для TikTok только `reminder`.
4. Уведомления: только in-app + мигание панели задач, или Windows toast (нужен AUMID/ярлык, изменение установки).
5. Перехват `WM_POWERBROADCAST`/`WM_TIMECHANGE` в `flutter_window.cpp` (малое нативное изменение) или только эвристика по монотонным часам.
6. Хранение копии MP4 при постановке (место на диске) — опция, по умолчанию выключена?
7. Flutter SDK 3.47.9 для проверок: путь к изолированному SDK не найден — указать или разрешить подготовить заново.

**Утверждено пользователем 2026-12-05** (план и рекомендованные варианты): 1 — Windows ICU через C++/FFI; 2 — YouTube по умолчанию `platformScheduled`; 3 — TikTok `localScheduled` с согласием на задание и повторной проверкой creator_info; 4 — in-app + мигание панели задач. 7 решён: SDK `C:\Users\auren\Documents\Dev\flutter-3.47.9`. 5 решён: перехват WM_POWERBROADCAST/WM_TIMECHANGE. 6 решён 2026-12-06: копия MP4 в данных Vexumi — опция задания, по умолчанию выключена (реализуется в 9.5.4 вместе с переключателем в диалоге расписания; планировщик использует копию, если она есть).

## 13. Риски и внешние зависимости

- Приложение закрыто/ПК спит → `localScheduled` не выполнится; честно показывается в UI.
- Реальные API не проверялись: нужны зарегистрированные приложения, аудит TikTok (иначе SELF_ONLY), HTTPS-брокер и разрешения Meta для Instagram, квоты Google.
- Документы YouTube сейчас утверждают, что видео неверифицированных проектов не ограничиваются private — перепроверить при реализации.
- Противоречие Meta: 100 публикаций/24 ч в общем разделе и 50 в разделе каруселей — опираться на `content_publishing_limit`.
- Нет Git: откат только через резервные копии вне проекта (SHA-256 манифест перед каждым подэтапом).
- Несовместимость системного Flutter 3.50.1 блокирует проверки до подготовки 3.47.9.
