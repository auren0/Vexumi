import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vexumi/core/l10n/app_localizations.dart';
import 'package:vexumi/core/theme/vexumi_theme.dart';
import 'package:vexumi/data/sqlite_cache_service.dart';
import 'package:vexumi/integrations/platform_integrations_service.dart';
import 'package:vexumi/state/app_services_provider.dart';
import 'package:vexumi/state/settings_provider.dart';
import 'package:vexumi/ui/widgets/dialogs/publishing_center_dialog.dart';

void main() {
  const instagram = PublishDestination.instagramReels;

  test(
    'Instagram metadata and intentional blanks survive SQLite reopen',
    () async {
      final root = await Directory.systemTemp.createTemp('instagram-ui-');
      final cache = SqliteCacheService();
      addTearDown(() => root.delete(recursive: true));
      await cache.init(overrideDirectory: root.path);
      final now = DateTime.now();
      final metadata = const PublishMetadata(
        common: {PublishField.description: 'Inherited caption'},
        overrides: {
          instagram: {
            PublishField.hashtags: '',
            PublishField.instagramAiDisclosure: 'false',
            PublishField.instagramCoverOffset: '1000',
          },
        },
      );
      cache.savePublishTemplate(
        MetadataTemplate(
          id: 'template',
          name: 'Reel',
          updatedAt: now,
          metadata: metadata,
        ),
      );
      cache.savePublishDraft(
        PublishDraft(
          id: 'draft',
          name: 'Reel',
          sourceProjectId: 'project',
          createdAt: now,
          updatedAt: now,
          destinations: const {instagram},
          metadata: metadata,
        ),
      );
      cache.dispose();
      final reopened = SqliteCacheService();
      await reopened.init(overrideDirectory: root.path);
      try {
        for (final saved in [
          reopened.getPublishDrafts().single.metadata,
          reopened.getPublishTemplates().single.metadata,
        ]) {
          expect(
            saved.value(PublishField.description, instagram),
            'Inherited caption',
          );
          expect(saved.overrideFor(instagram, PublishField.hashtags), '');
          expect(
            saved.value(PublishField.instagramAiDisclosure, instagram),
            'false',
          );
          expect(
            saved.value(PublishField.instagramCoverOffset, instagram),
            '1000',
          );
        }
      } finally {
        reopened.dispose();
      }
    },
  );

  test(
    'caption limits include inline and separate hashtags and preserve text',
    () {
      final caption = List.filled(31, '#sample').join(' ');
      final metadata = const PublishMetadata().withField(
        PublishField.description,
        caption,
      );
      expect(
        publishMetadataIssues(instagram, metadata, isRu: false),
        isNotEmpty,
      );
      expect(metadata.value(PublishField.description, instagram), caption);
      expect(
        publishMetadataIssues(instagram, const PublishMetadata(), isRu: false),
        isEmpty,
      );
    },
  );

  testWidgets(
    'Instagram manual route and semantics are available in all themes at narrow width',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(475, 690));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('instagram-ui-'),
      ))!;
      final cache = SqliteCacheService();
      await tester.runAsync(() => cache.init(overrideDirectory: root.path));
      final container = ProviderContainer(
        overrides: [
          sqliteCacheProvider.overrideWithValue(cache),
          instagramOAuthBrokerUriProvider.overrideWithValue(null),
        ],
      );
      addTearDown(() async {
        container.dispose();
        cache.dispose();
        await root.delete(recursive: true);
      });
      container.read(settingsProvider.notifier).setLanguage(AppLanguage.en);
      for (final theme in AppThemeMode.values) {
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              key: ValueKey(theme),
              theme: buildVexumiTheme(themeMode: theme),
              home: const Scaffold(body: PublishingCenterDialog()),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final chip = find.widgetWithText(FilterChip, 'Instagram Reels');
        await tester.ensureVisible(chip);
        await tester.tap(chip);
        await tester.runAsync(
          () => container.read(instagramAccountViewProvider.future),
        );
        await tester.pumpAndSettle();
        expect(
          find.bySemanticsLabel(
            'Instagram · OAuth broker configuration required',
          ),
          findsOneWidget,
        );
        expect(find.text('Copy Instagram caption'), findsOneWidget);
        expect(
          tester
              .widget<OutlinedButton>(
                find.widgetWithText(OutlinedButton, 'Send to Instagram'),
              )
              .onPressed,
          isNull,
        );
        final tab = find.widgetWithText(ChoiceChip, 'Instagram Reels');
        await tester.ensureVisible(tab);
        await tester.tap(tab);
        await tester.pumpAndSettle();
        expect(find.text('Caption'), findsOneWidget);
        expect(find.text('Instagram AI content'), findsOneWidget);
        expect(find.text('Instagram cover position (ms)'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    },
    semanticsEnabled: true,
  );
}
