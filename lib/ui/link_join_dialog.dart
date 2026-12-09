import 'package:flutter/material.dart';

import '../i18n.dart';
import '../models/game.dart';
import '../models/launch_config.dart';
import '../models/srb2_server.dart';
import '../services/launch_settings.dart';
import '../services/server_downloads.dart';
import '../services/server_files.dart';
import '../services/server_links.dart';
import '../services/servers_store.dart';
import '../services/srb2_query.dart';
import 'game_icon.dart';
import 'srb2_text.dart';

/// Результат окна подтверждения подключения по `srb2al://` ссылке.
class LinkJoinChoice {
  final String? executableId;
  final bool openSettings;
  final ServerInfo? info;

  const LinkJoinChoice({this.executableId, this.openSettings = false, this.info});
}

/// Общий сценарий входа на сервер (используется и из вкладки Servers, и по `srb2al://` ссылке):
/// опрашивает сервер, проверяет/докачивает недостающие аддоны и запускает игру.
Future<void> joinServerAddress({
  required BuildContext context,
  required ServersStore store,
  required GameDef game,
  required String? gameFolder,
  required LaunchSettings launch,
  required Map<String, RepoFileRef> repoFiles,
  required String host,
  required int port,
  required String serverKeyId,
  required String address,
  ServerInfo? cachedInfo,
  String? executableId,
  bool Function()? isStillMounted,
  void Function()? onLocalUpdated,
  ValueChanged<ServerInfo>? onServerInfo,
  Future<ServerQueryResult?> Function(String host, int port)? queryServer,
  required void Function(String address, List<String>? serverFiles, String? executableId) onLaunch,
}) async {
  final dl = ServerDownloads.instance;
  if (dl.busy) return;
  executableId ??= launch.defaultExecutable?.id;
  if (gameFolder == null) {
    onLaunch(address, null, executableId);
    return;
  }

  final info = (await (queryServer ?? store.queryServer)(host, port))?.info ?? cachedInfo;
  if (!context.mounted || !(isStillMounted?.call() ?? true)) return;
  if (info == null) {
    onLaunch(address, null, executableId);
    return;
  }
  onServerInfo?.call(info);

  if (info.files.any((f) => !f.isFolder && !dl.local.containsKey(f.md5))) {
    final index = await LocalFileIndex.shared(gameFolder, force: true);
    for (final f in info.files) {
      if (f.isFolder) continue;
      dl.local[f.md5] = await index.find(f) ?? '';
    }
    onLocalUpdated?.call();
    if (!context.mounted || !(isStillMounted?.call() ?? true)) return;
  }

  List<ServerFile> missingOf(ServerInfo s) => [
        for (final f in s.files)
          if (!f.isFolder && (dl.local[f.md5] ?? '').isEmpty) f,
      ];

  final missing = missingOf(info);
  if (missing.isNotEmpty) {
    final downloadable = [
      for (final f in missing)
        if (ServerDownloads.sourcesFor(f, info, repoFiles).isNotEmpty) f,
    ];
    await dl.download(
      files: downloadable,
      info: info,
      key: serverKeyId,
      host: host,
      port: port,
      serverName: info.name.isEmpty ? address : info.name,
      game: game,
      gameFolder: gameFolder,
      repoFiles: repoFiles,
    );
    if (!context.mounted || dl.cancelled || !(isStillMounted?.call() ?? true)) return;

    final still = missingOf(info);
    if (still.isNotEmpty) {
      final go = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          icon: const Icon(Icons.warning_amber_rounded, color: Colors.orangeAccent, size: 36),
          title: Text('${still.length} addon(s) could not be downloaded'),
          content: SizedBox(
            width: 460,
            child: Text(
              '${still.map((f) => f.name).join('\n')}\n\n'
              '${tr('The game will try to get them itself when joining, if the server sends them.')}',
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr('Cancel'))),
            ElevatedButton(onPressed: () => Navigator.pop(context, true), child: Text(tr('Join anyway'))),
          ],
        ),
      );
      if (go != true) return;
    }
  }
  if (!context.mounted || !(isStillMounted?.call() ?? true)) return;

  final paths = [for (final f in info.files) if (!f.isFolder) dl.local[f.md5]];
  final canPreload = info.files.isNotEmpty &&
      info.files.every((f) => !f.isFolder) &&
      paths.every((x) => x != null && x.isNotEmpty);
  onLaunch(
    address,
    canPreload && store.preloadAddons && store.game.protocol.preloadFiles ? [for (final x in paths) x!] : null,
    executableId,
  );
}

/// Диалог подтверждения подключения по ссылке `srb2al://`.
class LinkJoinDialog extends StatefulWidget {
  final ServerLink link;
  final GameDef game;
  final ServersStore store;
  final LaunchSettings launch;
  final String? gameFolder;
  final Map<String, RepoFileRef> repoFiles;
  final bool askEveryTime;
  final ValueChanged<bool> onAskEveryTimeChanged;
  final Future<ServerQueryResult?> Function(String host, int port)? queryServer;

  /// При задании [onDecision] виджет работает как встроенная панель (без AlertDialog).
  final ValueChanged<LinkJoinChoice?>? onDecision;

  /// Кнопка «Открыть лаунчер» в компактном окне запуска по ссылке.
  final VoidCallback? onOpenLauncher;

  const LinkJoinDialog({
    super.key,
    required this.link,
    required this.game,
    required this.store,
    required this.launch,
    required this.gameFolder,
    required this.repoFiles,
    required this.askEveryTime,
    required this.onAskEveryTimeChanged,
    this.queryServer,
    this.onDecision,
    this.onOpenLauncher,
  });

  static Future<LinkJoinChoice?> show(
    BuildContext context, {
    required ServerLink link,
    required GameDef game,
    required ServersStore store,
    required LaunchSettings launch,
    required String? gameFolder,
    required Map<String, RepoFileRef> repoFiles,
    required bool askEveryTime,
    required ValueChanged<bool> onAskEveryTimeChanged,
    Future<ServerQueryResult?> Function(String host, int port)? queryServer,
  }) =>
      showDialog<LinkJoinChoice>(
        context: context,
        builder: (_) => LinkJoinDialog(
          link: link,
          game: game,
          store: store,
          launch: launch,
          gameFolder: gameFolder,
          repoFiles: repoFiles,
          askEveryTime: askEveryTime,
          onAskEveryTimeChanged: onAskEveryTimeChanged,
          queryServer: queryServer,
        ),
      );

  @override
  State<LinkJoinDialog> createState() => _LinkJoinDialogState();
}

class _LinkJoinDialogState extends State<LinkJoinDialog> {
  ServerQueryResult? _result;
  bool _querying = true;
  List<ServerFile>? _missingFiles;
  late String? _selectedExeId = widget.launch.defaultExecutable?.id ?? widget.launch.executables.firstOrNull?.id;
  late bool _askEveryTime = widget.askEveryTime;

  @override
  void initState() {
    super.initState();
    _query();
  }

  Future<void> _query() async {
    setState(() {
      _querying = true;
      _missingFiles = null;
    });
    final res = await (widget.queryServer ?? widget.store.queryServer)(widget.link.host, widget.link.port);
    if (!mounted) return;
    setState(() {
      _result = res;
      _querying = false;
    });
    final info = res?.info;
    final folder = widget.gameFolder;
    if (info != null && folder != null && info.files.any((f) => !f.isFolder)) {
      final index = await LocalFileIndex.shared(folder, force: true);
      final missing = <ServerFile>[];
      for (final f in info.files) {
        if (f.isFolder) continue;
        if (await index.find(f) == null) missing.add(f);
      }
      if (mounted) setState(() => _missingFiles = missing);
    }
  }

  String _addonsSummaryText(ServerInfo info) {
    final files = [for (final f in info.files) if (!f.isFolder) f];
    final missing = _missingFiles;
    if (missing == null) {
      final totalBytes = ServerDownloads.totalSize(files);
      return totalBytes > 0
          ? tr('Addons: {n} ({size})', {'n': files.length, 'size': ServerDownloads.formatSize(totalBytes)})
          : tr('Addons: {n}', {'n': files.length});
    }
    if (missing.isEmpty) {
      return tr('All {n} server addon(s) are already downloaded.', {'n': files.length});
    }
    final s = ServerDownloads.summarizeMissing(info, missing, widget.repoFiles);
    final size = ServerDownloads.formatSize(s.missingBytes);
    if (s.downloadableCount == missing.length) {
      return tr('{m} of {n} server addon(s) need to be downloaded before joining ({size}).', {
        'm': missing.length,
        'n': files.length,
        'size': size,
      });
    }
    if (s.downloadableCount > 0) {
      return tr('{m} of {n} server addon(s) are missing ({size}); {d} can be downloaded automatically ({dSize}).', {
        'm': missing.length,
        'n': files.length,
        'size': size,
        'd': s.downloadableCount,
        'dSize': ServerDownloads.formatSize(s.downloadableBytes),
      });
    }
    return tr('{m} of {n} server addon(s) are missing ({size}) and cannot be downloaded automatically.', {
      'm': missing.length,
      'n': files.length,
      'size': size,
    });
  }

  Widget _chip(IconData icon, String text, [Color? color]) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: color),
            const SizedBox(width: 4),
            Text(text, style: TextStyle(fontSize: 12, color: color)),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final info = _result?.info;
    final exes = widget.launch.executables;
    final selectedExe = exes.where((e) => e.id == _selectedExeId).firstOrNull ?? widget.launch.defaultExecutable;
    final canJoin = widget.gameFolder != null && selectedExe != null;
    void finish(LinkJoinChoice? choice) {
      if (widget.onDecision != null) {
        widget.onDecision!(choice);
      } else {
        Navigator.pop(context, choice);
      }
    }

    final title = Row(
      children: [
        GameIcon(widget.game, size: 28),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (info != null && info.name.isNotEmpty)
                srb2Name(info.nameSpans, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold))
              else
                Text(widget.link.address, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              Text(
                '${widget.game.name} · ${widget.link.address}',
                style: const TextStyle(fontSize: 12, color: Colors.grey, fontWeight: FontWeight.normal),
              ),
            ],
          ),
        ),
        IconButton(
          icon: _querying
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.refresh, size: 20),
          tooltip: tr('Refresh server info'),
          onPressed: _querying ? null : _query,
        ),
      ],
    );

    final content = SizedBox(
      width: 460,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_querying && info == null)
            Row(
              children: [
                const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 10),
                Text(tr('Querying server...'), style: const TextStyle(fontSize: 13, color: Colors.grey)),
              ],
            )
          else if (info != null) ...[
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _chip(Icons.sports_esports, info.gametype),
                _chip(Icons.people_outline, '${info.players}/${info.maxPlayers}'),
                if (_result?.pingMs != null) _chip(Icons.network_ping, '${_result!.pingMs} ms'),
                _chip(Icons.info_outline, 'v${info.versionString}'),
                if (info.fullMapTitle.isNotEmpty) _chip(Icons.map_outlined, info.fullMapTitle),
              ],
            ),
            const SizedBox(height: 8),
            if (info.files.where((f) => !f.isFolder).isNotEmpty)
              Text(
                _addonsSummaryText(info),
                style: TextStyle(
                  fontSize: 12,
                  color: _missingFiles?.isEmpty == true ? Colors.green : Colors.grey,
                ),
              ),
          ] else if (_result != null)
            Card(
              color: Colors.orange.withValues(alpha: 0.15),
              margin: EdgeInsets.zero,
              child: ListTile(
                dense: true,
                leading: const Icon(Icons.cloud_off, color: Colors.orangeAccent),
                title: Text(tr('No answer from the server')),
                subtitle: Text(_result!.error == 'No response'
                    ? tr('The server is offline, the address is wrong or the port is blocked.')
                    : tr(_result!.error ?? '')),
              ),
            ),
          const SizedBox(height: 16),
          if (widget.gameFolder == null)
            Text(
              tr('Game folder is not set. Open Settings to configure {game}.', {'game': widget.game.name}),
              style: const TextStyle(fontSize: 13, color: Colors.orangeAccent),
            )
          else if (exes.isEmpty)
            Text(
              tr('No game executable configured for {game}. Open Settings to add one.', {'game': widget.game.name}),
              style: const TextStyle(fontSize: 13, color: Colors.orangeAccent),
            )
          else
            DropdownButtonFormField<String>(
              key: ValueKey(_selectedExeId),
              initialValue: selectedExe?.id,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: tr('Build'),
                border: const OutlineInputBorder(),
                isDense: true,
              ),
              items: [
                for (final LaunchExecutable e in exes)
                  DropdownMenuItem(
                    value: e.id,
                    child: Text(e.name, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (v) => setState(() => _selectedExeId = v),
            ),
          const SizedBox(height: 8),
          CheckboxListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: _askEveryTime,
            title: Text(tr('Show this dialog every time')),
            onChanged: (v) {
              final next = v ?? true;
              setState(() => _askEveryTime = next);
              widget.onAskEveryTimeChanged(next);
            },
          ),
        ],
      ),
    );

    final trailingActions = <Widget>[
      TextButton(onPressed: () => finish(null), child: Text(tr('Cancel'))),
      if (!canJoin)
        ElevatedButton.icon(
          icon: const Icon(Icons.settings, size: 18),
          label: Text(tr('Open Settings')),
          onPressed: () => finish(const LinkJoinChoice(openSettings: true)),
        )
      else
        ElevatedButton.icon(
          icon: const Icon(Icons.play_arrow, size: 18),
          label: Text(tr('Join')),
          onPressed: () => finish(LinkJoinChoice(executableId: selectedExe.id, info: info)),
        ),
    ];

    if (widget.onDecision == null) {
      return AlertDialog(title: title, content: content, actions: trailingActions);
    }

    return Padding(
      padding: const EdgeInsets.all(20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              title,
              const SizedBox(height: 16),
              Flexible(child: SingleChildScrollView(child: content)),
              const SizedBox(height: 16),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (widget.onOpenLauncher != null)
                    TextButton(onPressed: widget.onOpenLauncher, child: Text(tr('Open launcher')))
                  else
                    const SizedBox.shrink(),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: trailingActions,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
