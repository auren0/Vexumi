part of 'publishing_center_dialog.dart';

typedef _LibraryEntry = ({String id, String name, DateTime updated});
typedef _LibraryAction = ({String id, String action});

extension _PublishStudioLibrary on _PublishingCenterDialogState {
  Future<String?> _name(String title, String initial) {
    String name = initial;
    final key = GlobalKey<FormState>();
    return showDialog<String>(
      context: context,
      builder: (context) {
        void submit() {
          if (key.currentState?.validate() ?? false) {
            Navigator.pop(context, name.trim());
          }
        }

        return AlertDialog(
          title: Text(title),
          content: Form(
            key: key,
            child: TextFormField(
              initialValue: initial,
              autofocus: true,
              decoration: InputDecoration(labelText: _tr('Name', 'Имя')),
              onChanged: (value) => name = value,
              onFieldSubmitted: (_) => submit(),
              validator: (value) => value == null || value.trim().isEmpty
                  ? _tr('Enter a name.', 'Введите имя.')
                  : null,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(_tr('Cancel', 'Отмена')),
            ),
            FilledButton(
              onPressed: submit,
              child: Text(_tr('Save', 'Сохранить')),
            ),
          ],
        );
      },
    );
  }

  Future<void> _manageLibrary({required bool templates}) async {
    final title = templates
        ? _tr('Metadata templates', 'Шаблоны метаданных')
        : _tr('Publish drafts', 'Черновики публикации');
    final List<_LibraryEntry> items = templates
        ? [
            for (final e in _cache.getPublishTemplates())
              (id: e.id, name: e.name, updated: e.updatedAt),
          ]
        : [
            for (final e in _cache.getPublishDrafts())
              (id: e.id, name: e.name, updated: e.updatedAt),
          ];
    final selection = await showDialog<_LibraryAction>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 500,
          child: items.isEmpty
              ? Text(_tr('No saved items.', 'Сохранённых записей пока нет.'))
              : ListView(
                  shrinkWrap: true,
                  children: [
                    for (final item in items)
                      ListTile(
                        title: Text(item.name),
                        subtitle: Text(
                          MaterialLocalizations.of(context)
                              .formatShortDate(item.updated.toLocal()),
                        ),
                        onTap: () => Navigator.pop(context, (
                          id: item.id,
                          action: 'open',
                        )),
                        trailing: PopupMenuButton<String>(
                          tooltip: _tr('Actions', 'Действия'),
                          onSelected: (action) => Navigator.pop(context, (
                            id: item.id,
                            action: action,
                          )),
                          itemBuilder: (_) => [
                            PopupMenuItem(
                              value: 'rename',
                              child: Text(_tr('Rename', 'Переименовать')),
                            ),
                            PopupMenuItem(
                              value: 'duplicate',
                              child: Text(_tr('Duplicate', 'Дублировать')),
                            ),
                            PopupMenuItem(
                              value: 'delete',
                              child: Text(_tr('Delete', 'Удалить')),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(_tr('Close', 'Закрыть')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, (
              id: '',
              action: templates ? 'save' : 'new',
            )),
            child: Text(
              templates
                  ? _tr('Save current metadata', 'Сохранить текущие метаданные')
                  : _tr('New draft', 'Новый черновик'),
            ),
          ),
        ],
      ),
    );
    if (mounted && selection != null) {
      await _libraryAction(selection, templates: templates);
    }
  }

  Future<void> _libraryAction(
    _LibraryAction selection, {
    required bool templates,
  }) async {
    final (id: id, action: action) = selection;
    if (action == 'new') {
      if (await _allowDraftSwitch() && mounted) await _openDraft(_newDraft());
      return;
    }
    if (action == 'save') {
      final name = await _name(
        _tr('New template', 'Новый шаблон'),
        _draft.name,
      );
      if (mounted && name != null) {
        _cache.savePublishTemplate(
          MetadataTemplate(
            id: _newId(),
            name: name,
            metadata: _draft.metadata,
            updatedAt: DateTime.now(),
          ),
        );
        _change(() => _notice = _tr('Template saved.', 'Шаблон сохранён.'));
      }
      return;
    }
    final template = templates
        ? _cache.getPublishTemplates().firstWhere((item) => item.id == id)
        : null;
    final draft = templates
        ? null
        : _cache.getPublishDrafts().firstWhere((item) => item.id == id);
    final name = template?.name ?? draft!.name;
    if (action == 'open') {
      if (template != null) {
        final apply = await _confirm(
          _tr('Apply template?', 'Применить шаблон?'),
          _tr(
            'This replaces common metadata and platform overrides in this draft.',
            'Шаблон заменит общие метаданные и переопределения платформ в этом черновике.',
          ),
          _tr('Apply', 'Применить'),
        );
        if (apply && mounted) _replaceMetadata(template.metadata);
      } else if (_draft.id == id || await _allowDraftSwitch()) {
        if (mounted) {
          await _openDraft(
            _cache.getPublishDrafts().firstWhere((item) => item.id == id),
          );
        }
      }
      return;
    }
    if (action == 'delete') {
      if (!templates && _cache.hasActivePublishJobs(id)) {
        _change(
          () => _notice = _tr(
            'This draft has queued publications. Cancel or finish them first.',
            'У черновика есть запланированные публикации. Сначала отмените или завершите их.',
          ),
        );
        return;
      }
      if (!await _confirm(
            _tr('Delete saved item?', 'Удалить запись?'),
            name,
            _tr('Delete', 'Удалить'),
          ) ||
          !mounted) {
        return;
      }
      if (templates) {
        _cache.deletePublishTemplate(id);
      } else {
        _cache.deletePublishDraft(id);
        if (_draft.id == id) await _openDraft(_newDraft());
      }
      return;
    }
    final duplicate = action == 'duplicate';
    final nextName = await _name(
      duplicate
          ? _tr('Duplicate', 'Дублировать')
          : _tr('Rename', 'Переименовать'),
      duplicate ? '$name ${_tr('(copy)', '(копия)')}' : name,
    );
    if (!mounted || nextName == null) return;
    final now = DateTime.now();
    final nextId = duplicate ? _newId() : id;
    if (template != null) {
      _cache.savePublishTemplate(
        MetadataTemplate(
          id: nextId,
          name: nextName,
          metadata: template.metadata,
          updatedAt: now,
        ),
      );
    } else {
      final source = !duplicate && id == _draft.id ? _draft : draft!;
      final changed = source.copyWith(
        id: nextId,
        name: nextName,
        updatedAt: now,
        createdAt: duplicate ? now : null,
        attempts: duplicate ? const [] : null,
      );
      _cache.savePublishDraft(changed);
      if (!duplicate && id == _draft.id) _change(() => _draft = changed);
    }
  }

  Future<bool> _allowDraftSwitch() async {
    final saved = _cache
        .getPublishDrafts()
        .where((draft) => draft.id == _draft.id)
        .firstOrNull;
    if (saved != null &&
        _draft.toJson().toString() == saved.toJson().toString()) {
      return true;
    }
    final choice = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(_tr('Switch drafts?', 'Переключить черновик?')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(_tr('Cancel', 'Отмена')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, 'skip'),
            child: Text(
              _tr('Continue without saving', 'Продолжить без сохранения'),
            ),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, 'save'),
            child: Text(_tr('Save and continue', 'Сохранить и продолжить')),
          ),
        ],
      ),
    );
    if (!mounted || choice == null) return false;
    if (choice == 'save') _saveDraft();
    return true;
  }
}
