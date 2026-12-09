import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../integrations/platform_integrations_service.dart';

class InstagramAccountControls extends ConsumerStatefulWidget {
  const InstagramAccountControls({
    super.key,
    required this.isRu,
    this.enabled = true,
  });

  final bool isRu;
  final bool enabled;

  @override
  ConsumerState<InstagramAccountControls> createState() =>
      _InstagramAccountControlsState();
}

class _InstagramAccountControlsState
    extends ConsumerState<InstagramAccountControls> {
  bool _working = false;
  InstagramAuthorization? _result;
  String _tr(String en, String ru) => widget.isRu ? ru : en;

  Future<void> _act(Future<InstagramAuthorization> Function() task) async {
    setState(() => _working = true);
    InstagramAuthorization result;
    try {
      result = await task();
    } on Exception {
      result = InstagramAuthorization.unavailable;
    }
    if (!mounted) return;
    ref.invalidate(instagramAccountViewProvider);
    setState(() {
      _working = false;
      _result = result;
    });
  }

  @override
  Widget build(BuildContext context) {
    final view = ref.watch(instagramAccountViewProvider);
    final data = view.value;
    final account = data?.status;
    final pending = _result == InstagramAuthorization.pending;
    final configured = account?.clientIdConfigured == true;
    final enabled = widget.enabled && !_working && configured;
    final publisher = ref.read(platformIntegrationsProvider.notifier);
    final status = switch ((data?.issue, _result)) {
      _ when _working || view.isLoading => _tr('Connecting…', 'Подключение…'),
      _ when view.hasError => _tr('Connection error', 'Ошибка подключения'),
      _ when !configured => _tr(
        'OAuth broker configuration required',
        'Требуется конфигурация OAuth broker',
      ),
      ('unsupportedAccount', _) => _tr(
        'Unsupported account type',
        'Неподдерживаемый тип аккаунта',
      ),
      ('insufficientPermissions', _) => _tr(
        'Insufficient permissions',
        'Недостаточно разрешений',
      ),
      (_, InstagramAuthorization.pending) => _tr(
        'Finish sign-in in your browser',
        'Завершите вход в браузере',
      ),
      (
        _,
        InstagramAuthorization.stateMismatch ||
            InstagramAuthorization.unavailable,
      ) =>
        _tr('Connection error', 'Ошибка подключения'),
      _ when data?.expired == true => _tr(
        'Access token expired',
        'Токен доступа истёк',
      ),
      _ when account?.connected == true => _tr('Connected', 'Подключён'),
      (
        _,
        InstagramAuthorization.denied ||
            InstagramAuthorization.authorizationRequired,
      ) =>
        _tr('Authorization required', 'Требуется авторизация'),
      _ => _tr('Not connected', 'Не подключён'),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(status, semanticsLabel: 'Instagram · $status'),
        if (account?.username case final String name)
          Text('$name · ${data?.type == 'CREATOR' ? 'Creator' : 'Business'}'),
        Text(
          _tr(
            'Requires a Business or Creator account, a linked Facebook Page, and publishing permissions.',
            'Требуются аккаунт Business или Creator, привязанная Facebook Page и права публикации.',
          ),
        ),
        if (!configured && !view.isLoading)
          Text(
            _tr(
              'Publishing permissions: instagram_basic, instagram_content_publish, pages_read_engagement.',
              'Права публикации: instagram_basic, instagram_content_publish, pages_read_engagement.',
            ),
          ),
        if (configured)
          Wrap(
            spacing: 8,
            children: [
              if (account?.connected != true || data?.expired == true)
                OutlinedButton(
                  onPressed: enabled
                      ? () => _act(publisher.beginInstagramAuthorization)
                      : null,
                  child: Text(_tr('Connect Instagram', 'Подключить Instagram')),
                ),
              if (pending)
                OutlinedButton(
                  onPressed: enabled
                      ? () => _act(publisher.completeInstagramAuthorization)
                      : null,
                  child: Text(_tr('Check sign-in', 'Проверить вход')),
                ),
              if (account?.connected == true)
                TextButton(
                  onPressed: enabled
                      ? () => _act(
                          () async => await publisher.disconnectInstagram()
                              ? InstagramAuthorization.authorizationRequired
                              : InstagramAuthorization.unavailable,
                        )
                      : null,
                  child: Text(
                    _tr('Disconnect Instagram', 'Отключить Instagram'),
                  ),
                ),
            ],
          ),
      ],
    );
  }
}
