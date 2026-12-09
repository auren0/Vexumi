import 'package:flutter/material.dart';

enum AppLanguage { ru, en }

class AppStrings {
  AppStrings(this.lang);

  final AppLanguage lang;

  bool get isRu => lang == AppLanguage.ru;

  String get appTitle => 'Vexumi Studio';
  String get newProject => isRu ? 'Новый проект' : 'New Project';
  String get openProject => isRu ? 'Открыть' : 'Open';
  String get openFromDisk => isRu ? 'Открыть файл...' : 'Open File...';
  String get saveProject => isRu ? 'Сохранить' : 'Save';
  String get saveAsProject => isRu ? 'Сохранить как...' : 'Save As...';
  String get autosave => isRu ? 'Автосохранение' : 'AutoSave';
  String get autosaveInterval => isRu ? 'Интервал' : 'Interval';
  String get autosaveBackups => isRu ? 'Резервные версии' : 'Backup versions';
  String get autosaveOff => isRu ? 'Автосохранение выключено' : 'AutoSave is off';
  String get autosaveWaiting => isRu ? 'Ожидание автосохранения' : 'AutoSave pending';
  String get autosaveWriting => isRu ? 'Автосохранение…' : 'AutoSaving…';
  String get autosaveSaved => isRu ? 'Проект автосохранён' : 'Project autosaved';
  String get autosaveDraft => isRu ? 'Черновик для восстановления сохранён'
      : 'Recovery draft saved';
  String get autosaveFailed => isRu
      ? 'Не удалось записать проект. Проверьте место на диске и доступ к файлу.'
      : 'Could not write the project. Check disk space and file permissions.';
  String get masterVolume => isRu ? 'Громкость проекта' : 'Master Project Volume';
  String get monitorVolume => isRu ? 'Громкость прослушивания' : 'Preview Monitor Volume';
  String get muteAudio => isRu ? 'Выключить звук' : 'Mute';
  String get unmuteAudio => isRu ? 'Включить звук' : 'Unmute';
  String get resetVolume => isRu ? 'Сбросить громкость' : 'Reset Volume';
  String get audio => isRu ? 'Аудио' : 'Audio';
  String get recentProjects => isRu ? 'Недавние проекты' : 'Recent Projects';
  String get projectSettings => isRu ? 'Параметры проекта' : 'Project Settings';
  String get appSettings => isRu ? 'Настройки' : 'Settings';
  String get exportVideo => isRu ? 'Экспорт' : 'Export';
  String get undo => isRu ? 'Отменить' : 'Undo';
  String get redo => isRu ? 'Повторить' : 'Redo';
  String get snap => isRu ? 'Прилипание' : 'Snap';
  String get mediaTab => isRu ? 'Медиа' : 'Media';
  String get textTab => isRu ? 'Текст' : 'Text';
  String get effectsTab => isRu ? 'Эффекты' : 'Effects';
  String get transitionsTab => isRu ? 'Переходы' : 'Transitions';
  String get importMedia => isRu ? 'Импорт медиа' : 'Import Media';
  String get dragToTimelineHint =>
      isRu ? 'Перетащите на таймлайн или нажмите +' : 'Drag to timeline or click +';
  String get addToTimeline => isRu ? 'Добавить на таймлайн' : 'Add to timeline';
  String get addTitleClip => isRu ? 'Добавить титр' : 'Add Title Clip';
  String get inspector => isRu ? 'Свойства' : 'Inspector';
  String get selectClipHint =>
      isRu ? 'Выберите клип на таймлайне' : 'Select a clip on the timeline';
  String get transform => isRu ? 'Трансформация' : 'Transform';
  String get positionX => isRu ? 'Положение X' : 'Position X';
  String get positionY => isRu ? 'Положение Y' : 'Position Y';
  String get scale => isRu ? 'Масштаб' : 'Scale';
  String get rotation => isRu ? 'Поворот' : 'Rotation';
  String get opacity => isRu ? 'Прозрачность' : 'Opacity';
  String get speed => isRu ? 'Скорость' : 'Speed';
  String get volume => isRu ? 'Громкость' : 'Volume';
  String get fadeIn => isRu ? 'Появление звука' : 'Audio Fade In';
  String get fadeOut => isRu ? 'Затухание звука' : 'Audio Fade Out';
  String get colorAndEffects => isRu ? 'Цвет и эффекты' : 'Color & Effects';
  String get brightness => isRu ? 'Яркость' : 'Brightness';
  String get contrast => isRu ? 'Контраст' : 'Contrast';
  String get saturation => isRu ? 'Насыщенность' : 'Saturation';
  String get blur => isRu ? 'Размытие' : 'Blur';
  String get grayscale => isRu ? 'Ч/Б фильтр' : 'Grayscale';
  String get crop => isRu ? 'Обрезка кадра' : 'Crop';
  String get textProperties => isRu ? 'Параметры текста' : 'Text Properties';
  String get textContent => isRu ? 'Текст' : 'Text';
  String get fontFamily => isRu ? 'Шрифт' : 'Font';
  String get fontSize => isRu ? 'Размер шрифта' : 'Font Size';
  String get textColor => isRu ? 'Цвет' : 'Color';
  String get alignment => isRu ? 'Выравнивание' : 'Alignment';
  String get shadow => isRu ? 'Тень' : 'Drop Shadow';
  String get transitions => isRu ? 'Переходы' : 'Transitions';
  String get transitionIn => isRu ? 'Вход' : 'Transition In';
  String get transitionOut => isRu ? 'Выход' : 'Transition Out';
  String get none => isRu ? 'Нет' : 'None';
  String get crossDissolve => isRu ? 'Плавное растворение' : 'Cross Dissolve';
  String get fadeBlack => isRu ? 'Через чёрный' : 'Fade Black';
  String get splitClip => isRu ? 'Разделить' : 'Split';
  String get duplicateClip => isRu ? 'Дублировать' : 'Duplicate';
  String get deleteClip => isRu ? 'Удалить' : 'Delete';
  String get addVideoTrack => isRu ? '+ Видео' : '+ Video';
  String get addAudioTrack => isRu ? '+ Аудио' : '+ Audio';
  String get previewQuality => isRu ? 'Качество' : 'Quality';
  String get fullscreen => isRu ? 'Полный экран' : 'Fullscreen';
  String get profiler => isRu ? 'Профилировщик' : 'Profiler';
  String get proxyMode => isRu ? 'Прокси' : 'Proxy';
  String get generateProxy => isRu ? 'Создать прокси' : 'Create Proxy';
  String get missingFile => isRu ? 'Файл не найден' : 'Missing File';
  String get relink => isRu ? 'Переподключить' : 'Relink';
  String get exportTitle => isRu ? 'Экспорт видео (MP4)' : 'Export Video (MP4)';
  String get resolution => isRu ? 'Разрешение' : 'Resolution';
  String get frameRate => isRu ? 'Частота кадров (FPS)' : 'Frame Rate (FPS)';
  String get aspectRatio => isRu ? 'Соотношение сторон' : 'Aspect Ratio';
  String get bitrate => isRu ? 'Битрейт видео (kbps)' : 'Video Bitrate (kbps)';
  String get outputPath => isRu ? 'Путь сохранения' : 'Output File';
  String get chooseFile => isRu ? 'Выбрать...' : 'Browse...';
  String get startExport => isRu ? 'Начать экспорт' : 'Start Export';
  String get cancel => isRu ? 'Отмена' : 'Cancel';
  String get close => isRu ? 'Закрыть' : 'Close';
  String get exportComplete => isRu ? 'Экспорт завершён!' : 'Export Completed!';
  String get exportCancelled => isRu ? 'Экспорт отменён' : 'Export Cancelled';
  String get exportFailed => isRu ? 'Ошибка экспорта' : 'Export Failed';
  String get recoveryPromptTitle =>
      isRu ? 'Восстановление после сбоя' : 'Recover Unsaved Session';
  String get recoveryPromptBody => isRu
      ? 'Найдено автосохранение предыдущего проекта. Восстановить его?'
      : 'An autosaved project from a previous session was found. Restore it?';
  String get restore => isRu ? 'Восстановить' : 'Restore';
  String get discard => isRu ? 'Игнорировать' : 'Discard';
  String get reset => isRu ? 'Сбросить' : 'Reset';
  String get hideTrack => isRu ? 'Скрыть дорожку' : 'Hide track';
  String get muteTrack => isRu ? 'Отключить звук' : 'Mute track';
  String get lockTrack => isRu ? 'Заблокировать' : 'Lock track';

  // Main Menu & Project Management
  String get homeNav => isRu ? 'Главная' : 'Home';
  String get allProjectsNav => isRu ? 'Все проекты' : 'All Projects';
  String get settingsNav => isRu ? 'Настройки' : 'Settings';
  String get createProject => isRu ? 'Создать проект' : 'Create Project';
  String get createFirstProject =>
      isRu ? 'Создать первый проект' : 'Create First Project';
  String get searchProjectsHint =>
      isRu ? 'Поиск проектов по названию...' : 'Search projects by name...';
  String get sortBy => isRu ? 'Сортировка' : 'Sort by';
  String get sortByModified =>
      isRu ? 'По дате изменения' : 'Last modified';
  String get sortByCreated =>
      isRu ? 'По дате создания' : 'Date created';
  String get sortByName => isRu ? 'По названию' : 'Name';
  String get gridView => isRu ? 'Сетка' : 'Grid view';
  String get listView => isRu ? 'Список' : 'List view';
  String get emptyProjectsTitle =>
      isRu ? 'Проектов пока нет' : 'No projects yet';
  String get emptyProjectsSubtitle => isRu
      ? 'Создайте первый проект для начала видеомонтажа или откройте существующий файл проекта с диска.'
      : 'Create your first project to start editing or open an existing project file from disk.';
  String get noSearchResults =>
      isRu ? 'Проекты по запросу не найдены' : 'No matching projects found';
  String get renameProject => isRu ? 'Переименовать' : 'Rename';
  String get duplicateProject => isRu ? 'Дублировать проект' : 'Duplicate';
  String get deleteProject => isRu ? 'Удалить проект' : 'Delete';
  String get deleteProjectConfirmTitle =>
      isRu ? 'Удалить проект?' : 'Delete Project?';
  String get deleteProjectConfirmBody => isRu
      ? 'Проект будет удалён. Исходные видео и медиафайлы на диске удалены не будут.'
      : 'The project will be removed. Source video and media files on disk will not be deleted.';
  String get removeFromList =>
      isRu ? 'Убрать из списка' : 'Remove from list';
  String get locateFile => isRu ? 'Указать файл...' : 'Locate File...';
  String get fileMissingOrMoved =>
      isRu ? 'Файл перемещён или отсутствует' : 'File moved or missing';
  String get backToMainMenu =>
      isRu ? 'В главное меню' : 'Back to Main Menu';
  String get returnToEditor =>
      isRu ? 'Вернуться в редактор' : 'Return to Editor';
  String get modifiedLabel => isRu ? 'Изменён' : 'Modified';
  String get createdLabel => isRu ? 'Создан' : 'Created';
  String get projectNameLabel =>
      isRu ? 'Название проекта' : 'Project Name';
  String get create => isRu ? 'Создать' : 'Create';
  String get savedIndicator => isRu ? 'Сохранено' : 'Saved';
  String get unsavedIndicator => isRu ? 'Не сохранено' : 'Unsaved';

  // Settings & Personalization
  String get appearanceTitle =>
      isRu ? 'Внешний вид и тема' : 'Appearance & Theme';
  String get themeTitle => isRu ? 'Тема оформления' : 'Color Theme';
  String get themeDarkName => isRu ? 'Dark (Тёмная)' : 'Dark';
  String get themeDarkDesc => isRu
      ? 'Тёмно-серые оттенки с умеренным контрастом (по умолчанию)'
      : 'Dark gray tones with balanced contrast (default)';
  String get themeLightName => isRu ? 'Light (Светлая)' : 'Light';
  String get themeLightDesc => isRu
      ? 'Светлый фон и тёмный текст для работы при ярком освещении'
      : 'Light background and dark text for bright environments';
  String get themeOledName => isRu ? 'OLED (Чёрная)' : 'OLED (Pure Black)';
  String get themeOledDesc => isRu
      ? 'Полностью чёрный фон #000000 и максимальная контрастность'
      : 'Pure #000000 black background with high contrast';
  String get themeMidnightBlueName =>
      isRu ? 'Midnight Blue' : 'Midnight Blue';
  String get themeMidnightBlueDesc => isRu
      ? 'Глубокая тёмно-синяя палитра с небесным акцентом'
      : 'Deep navy palette with crisp sky-blue accents';
  String get themeGraphiteName => isRu ? 'Graphite (Графит)' : 'Graphite';
  String get themeGraphiteDesc => isRu
      ? 'Нейтральная графитовая палитра без цветового оттенка'
      : 'Neutral studio graphite for distraction-free grading';
  String get themeNordName => isRu ? 'Nord' : 'Nord';
  String get themeNordDesc => isRu
      ? 'Холодная приглушённая арктическая палитра'
      : 'Cool muted arctic palette with frost highlights';
  String get themeVioletName => isRu ? 'Violet' : 'Violet';
  String get themeVioletDesc => isRu
      ? 'Тёмная студийная палитра с фиолетовым акцентом'
      : 'Dark studio palette with violet accent highlights';
  String get themeEmeraldName => isRu ? 'Emerald' : 'Emerald';
  String get themeEmeraldDesc => isRu
      ? 'Тёмная палитра с изумрудно-зелёным акцентом'
      : 'Dark palette with emerald-green accent highlights';
  String get typographyTitle =>
      isRu ? 'Шрифт интерфейса' : 'Interface Typography';
  String get fontFamilySetting =>
      isRu ? 'Семейство шрифтов' : 'Font Family';
  String get fontSystemName => isRu ? 'System (Системный)' : 'System Default';
  String get fontSystemDesc => isRu
      ? 'Стандартный системный шрифт платформы (по умолчанию)'
      : 'Standard platform system font (default)';
  String get fontGoogleSansName => 'Google Sans';
  String get fontGoogleSansDesc => isRu
      ? 'Современный геометрический гротеск с отличной читаемостью'
      : 'Modern geometric sans-serif with clean legibility';
  String get fontJetBrainsMonoName => 'JetBrains Mono';
  String get fontJetBrainsMonoDesc => isRu
      ? 'Моноширинный технический шрифт для точного таймкода и параметров'
      : 'Technical monospace font for precise timecodes and controls';
  String get languageSetting =>
      isRu ? 'Язык интерфейса' : 'Interface Language';
  String get workspaceLayoutTitle =>
      isRu ? 'Компоновка рабочего пространства' : 'Workspace Layout';
  String get resetLayoutButton =>
      isRu ? 'Сбросить компоновку панелей' : 'Reset Panel Layout';
  String get resetLayoutDesc => isRu
      ? 'Восстановить стандартные размеры медиатеки, инспектора и таймлайна'
      : 'Restore default dimensions for media browser, inspector, and timeline';
  String get leftPanelLabel =>
      isRu ? 'Левая панель (медиатека)' : 'Left Panel (Media Browser)';
  String get rightPanelLabel =>
      isRu ? 'Правая панель (свойства)' : 'Right Panel (Inspector)';
  String get timelinePanelLabel =>
      isRu ? 'Нижняя панель (таймлайн)' : 'Bottom Panel (Timeline)';

  // Project Folders
  String get foldersSectionTitle => isRu ? 'Папки' : 'Folders';
  String get createFolder => isRu ? 'Создать папку' : 'Create Folder';
  String get renameFolder => isRu ? 'Переименовать папку' : 'Rename Folder';
  String get deleteFolder => isRu ? 'Удалить папку' : 'Delete Folder';
  String get folderNameLabel => isRu ? 'Название папки' : 'Folder Name';
  String get deleteFolderConfirmBody => isRu
      ? 'Папка будет удалена. Все проекты внутри неё останутся в целости и вернутся в общий список проектов.'
      : 'This folder will be removed. All projects inside it will remain safe and return to the general project list.';
  String get moveToFolder => isRu ? 'Переместить в папку' : 'Move to Folder';
  String get returnToGeneralList =>
      isRu ? 'Вернуть в общий список' : 'Return to General List';
  String get uncategorizedProjects =>
      isRu ? 'Без папки (общий список)' : 'Uncategorized (General List)';

  // AI & Integrations
  String get vexumiAiTitle => 'Vexumi AI';
  String get twitchClipsButton =>
      isRu ? 'Twitch → ИИ Клипы' : 'Twitch → AI Clips';
  String get publishButton => isRu ? 'Публикация' : 'Publish';

  static AppStrings of(BuildContext context, AppLanguage lang) => AppStrings(lang);
}
