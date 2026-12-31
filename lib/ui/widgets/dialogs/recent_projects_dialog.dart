import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/vexumi_theme.dart';
import '../../../state/project_provider.dart';
import '../../../state/settings_provider.dart';

class RecentProjectsDialog extends ConsumerWidget {
  const RecentProjectsDialog({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final lang = ref.watch(settingsProvider.select((s) => s.language));
    final s = AppStrings(lang);
    final recent = ref.watch(projectProvider).recentProjects;
    final c = VexumiColors.of(context);

    return AlertDialog(
      title: Row(
        children: [
          Icon(FluentIcons.history_20_regular, color: c.primary, size: 20),
          const SizedBox(width: 10),
          Text(s.recentProjects),
        ],
      ),
      content: SizedBox(
        width: 460,
        height: 320,
        child: recent.isEmpty
            ? Center(
                child: Text(
                  s.isRu ? 'Недавних проектов пока нет' : 'No recent projects yet',
                  style: TextStyle(color: c.textSecondary),
                ),
              )
            : ListView.separated(
                itemCount: recent.length,
                separatorBuilder: (_, _) =>
                    Divider(height: 1, color: c.borderSubtle),
                itemBuilder: (ctx, i) {
                  final item = recent[i];
                  return ListTile(
                    leading: Icon(
                      item.isMissing
                          ? FluentIcons.warning_20_regular
                          : FluentIcons.video_clip_20_regular,
                      color: item.isMissing ? c.danger : c.primary,
                    ),
                    title: Text(item.name,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(
                      item.filePath,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: c.textMuted),
                    ),
                    trailing: Text(
                      '${item.resolutionLabel} • ${item.fps.label}',
                      style: TextStyle(fontSize: 11, color: c.textSecondary),
                    ),
                    onTap: item.isMissing
                        ? null
                        : () {
                            Navigator.of(context).pop();
                            ref
                                .read(projectProvider.notifier)
                                .openProject(item.filePath);
                          },
                  );
                },
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s.close),
        ),
      ],
    );
  }
}
