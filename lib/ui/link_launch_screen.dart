import 'dart:async';
import 'dart:ui' show AppExitResponse, AppExitType;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../i18n.dart';
import '../models/game.dart';
import '../models/mod_item.dart';
import '../models/srb2_server.dart';
import '../services/addon_paths.dart';
import '../services/antd_daemon.dart';
import '../services/app_log.dart';
import '../services/custom_games.dart';
import '../services/game_launcher.dart';
import '../services/launch_settings.dart';
import '../services/platform_utils.dart';
import '../services/save_guard.dart';
import '../services/server_downloads.dart';
import '../services/server_links.dart';
import '../services/servers_store.dart';
import '../services/srb2_query.dart';
import '../theme/app_themes.dart';
import 'game_icon.dart';
import 'link_join_dialog.dart';
import 'save_guard_dialogs.dart';
import 'settings_dialog.dart';
import 'srb2_text.dart';

enum _LinkPhase { loading, confirm, enableGame, connecting, error }

/// Компактный экран запуска по ссылке `srb2al://`, когда лаунчер был закрыт:
/// не показывает главное окно со вкладками, а сразу открывает окно входа или
/// (если галочка подтверждения снята) сразу подключается и закрывается.
class LinkLaunchScreen extends StatefulWidget {
  final String initialLink;
  final Future<void> Function({SettingsSection? settingsSection}) onOpenFullLauncher;
  final Future<ServerQueryResult?> Function(String host, int port)? queryServer;
  final Future<void> Function(String executable, List<String> args, String folder)? startProcess;
  final Future<void> Function()? exitApp;

  const LinkLaunchScreen({
    super.key,
    required this.initialLink,
    required this.onOpenFullLauncher,
    this.queryServer,
    this.startProcess,
    this.exitApp,
  });

  @override
  State<LinkLaunchScreen> createState() => _LinkLaunchScreenState();
}

class _LinkLaunchScreenState extends State<LinkLaunchScreen> {
  static const _linkChannel = MethodChannel('srb2al/links');

  late final AppLifecycleListener _lifecycle;
  final _dl = ServerDownloads.instance;

  _LinkPhase _phase = _LinkPhase.loading;
  bool _prefsLoaded = false;
  bool _askBeforeLinkJoin = true;
  Map<String, List<ModItem>> _manifestGroups = const {};

  ServerLink? _link;
  GameDef? _targetGame;
  String? _gameFolder;
  ServersStore? _store;
  LaunchSettings? _launch;
  ServerInfo? _info;
  String? _errorTitle;
  String? _errorMessage;
  bool _launching = false;
  bool _exiting = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        _dl.cancel();
        AntdDaemon.stop();
        return AppExitResponse.exit;
      },
      onDetach: () {
        _dl.cancel();
        AntdDaemon.stop();
      },
    );
    _dl.addListener(_onDownloadChanged);
    _linkChannel.setMethodCallHandler((call) async {
      if (call.method == 'onLink' && call.arguments is String) {
        if (_phase == _LinkPhase.confirm || _phase == _LinkPhase.enableGame || _phase == _LinkPhase.error) {
          unawaited(_processLink(call.arguments as String));
        }
      }
    });
    unawaited(_processLink(widget.initialLink));
  }

  @override
  void dispose() {
    _linkChannel.setMethodCallHandler(null);
    _dl.removeListener(_onDownloadChanged);
    _lifecycle.dispose();
    _store?.dispose();
    _launch?.dispose();
    super.dispose();
  }

  void _onDownloadChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _exitNow() async {
    if (_exiting) return;
    _exiting = true;
    AntdDaemon.stop();
    if (widget.exitApp != null) {
      await widget.exitApp!();
    } else {
      await ServicesBinding.instance.exitApplication(AppExitType.required);
    }
  }

  Future<void> _ensurePrefsLoaded() async {
    if (_prefsLoaded) return;
    final prefs = await SharedPreferences.getInstance();
    AddonPaths.versionFolders = prefs.getBool('addon_version_folders') ?? true;
    SaveGuard.enabled = prefs.getBool(SaveGuard.prefsKey) ?? false;
    _askBeforeLinkJoin = prefs.getBool(ServerLink.askPrefKey) ?? true;
    try {
      _manifestGroups = loadSavedRepositories(prefs).groups;
    } catch (_) {
      _manifestGroups = const {};
    }
    _prefsLoaded = true;
  }

  Future<void> _processLink(String raw) async {
    await _ensurePrefsLoaded();
    if (!mounted) return;
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;

    final link = ServerLink.parse(raw);
    if (link == null) {
      setState(() {
        _phase = _LinkPhase.error;
        _errorTitle = tr('Invalid srb2al:// link');
        _errorMessage = raw;
      });
      return;
    }

    GameDef? targetGame;
    if (link.gameId != null) {
      final found = Games.find(link.gameId!);
      if (found == null) {
        setState(() {
          _link = link;
          _phase = _LinkPhase.error;
          _errorTitle = tr('Unknown game');
          _errorMessage = tr('This link is for game "{id}", which is not in the launcher.', {'id': link.gameId!});
        });
        return;
      }
      if (!Games.isEnabled(found)) {
        setState(() {
          _link = link;
          _targetGame = found;
          _phase = _LinkPhase.enableGame;
        });
        return;
      }
      targetGame = found;
    } else {
      targetGame = Games.find(prefs.getString('app_game') ?? '') ?? Games.srb2;
    }

    await _prepareGameAndContinue(link, targetGame, prefs);
  }

  Future<void> _enableTargetGameAndContinue() async {
    final link = _link;
    final found = _targetGame;
    if (link == null || found == null) return;
    final prefs = await SharedPreferences.getInstance();
    await CustomGames.setEnabled(prefs, found.id, true);
    if (!mounted) return;
    await _prepareGameAndContinue(link, found, prefs);
  }

  Future<void> _prepareGameAndContinue(ServerLink link, GameDef game, SharedPreferences prefs) async {
    await prefs.setString('app_game', game.id);
    AppThemes.currentGame.value = game.id;

    _store?.dispose();
    _launch?.dispose();
    final store = ServersStore(game);
    final launch = LaunchSettings(game);
    await Future.wait([store.load(), launch.load()]);
    final folder = await savedGameFolder(game, prefs);
    if (!mounted) {
      store.dispose();
      launch.dispose();
      return;
    }

    setState(() {
      _link = link;
      _targetGame = game;
      _gameFolder = folder;
      _store = store;
      _launch = launch;
      _info = null;
      _errorTitle = null;
      _errorMessage = null;
    });

    final defaultExe = launch.defaultExecutable;
    if (_askBeforeLinkJoin || folder == null || defaultExe == null) {
      setState(() => _phase = _LinkPhase.confirm);
      return;
    }

    await _connectAndLaunch(executableId: defaultExe.id);
  }

  Future<void> _connectAndLaunch({String? executableId, ServerInfo? cachedInfo}) async {
    final link = _link;
    final game = _targetGame;
    final store = _store;
    final launch = _launch;
    if (link == null || game == null || store == null || launch == null) return;

    setState(() {
      _phase = _LinkPhase.connecting;
      _info = cachedInfo;
      _launching = false;
    });

    var launched = false;
    await joinServerAddress(
      context: context,
      store: store,
      game: game,
      gameFolder: _gameFolder,
      launch: launch,
      repoFiles: repoFilesForGame(_manifestGroups, game),
      host: link.host,
      port: link.port,
      serverKeyId: link.key,
      address: link.address,
      cachedInfo: cachedInfo,
      executableId: executableId,
      queryServer: widget.queryServer,
      isStillMounted: () => mounted,
      onServerInfo: (info) {
        if (mounted) setState(() => _info = info);
      },
      onLocalUpdated: () {
        if (mounted) setState(() {});
      },
      onLaunch: (address, serverFiles, exeId) async {
        launched = true;
        await _launchGameAndExit(
          game: game,
          launch: launch,
          folder: _gameFolder!,
          address: address,
          serverFiles: serverFiles,
          executableId: exeId,
        );
      },
    );

    if (mounted && !launched && _phase == _LinkPhase.connecting) {
      await _exitNow();
    }
  }

  Future<void> _launchGameAndExit({
    required GameDef game,
    required LaunchSettings launch,
    required String folder,
    required String address,
    required List<String>? serverFiles,
    required String? executableId,
  }) async {
    if (mounted) setState(() => _launching = true);
    final fileArgs = <String>[
      if (serverFiles != null && serverFiles.isNotEmpty) ...[
        '-file',
        ...serverFiles.map((x) => gameRelativePath(folder, x)),
      ],
    ];
    final cmdParts = launch.commandLine(connectTo: address, executableId: executableId);
    final isDefault =
        (launch.byId(executableId)?.command ?? launch.command).trim() == PlatformUtils.defaultLaunchCommand(game: game);
    final executable = await resolveGameExecutable(cmdParts.first, game: game, gameFolder: folder, isDefault: isDefault);
    final finalArgs = [...cmdParts.skip(1), ...fileArgs];

    if (SaveGuard.enabled) {
      try {
        final targets = SaveGuard.targetsFor(game.id, await SaveGuard.gameDataOf(serverFiles ?? const <String>[]));
        final events = await SaveGuard.check(game.id, folder, repair: true, only: targets);
        if (events.isNotEmpty) {
          noticeSaveEvents(events);
          if (mounted && events.any((e) => e.type == SaveEventType.decreased)) {
            await askDecreasedSaves(context, events);
          }
        }
      } catch (e) {
        AppLog.console('[saves] check before link launch failed: $e');
      }
    }

    try {
      if (widget.startProcess != null) {
        await widget.startProcess!(executable, finalArgs, folder);
      } else {
        await startDetachedGameProcess(executable: executable, finalArgs: finalArgs, folder: folder);
      }
      await _exitNow();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _launching = false;
        _phase = _LinkPhase.error;
        _errorTitle = tr('Could not start the game');
        _errorMessage = '$executable\n\n$e';
      });
    }
  }

  Future<void> _openFull([SettingsSection? section]) async {
    if (_dl.busy) _dl.cancel();
    await widget.onOpenFullLauncher(settingsSection: section);
  }

  Widget _buildConfirm() {
    return LinkJoinDialog(
      key: ValueKey('${_targetGame!.id}:${_link!.address}'),
      link: _link!,
      game: _targetGame!,
      store: _store!,
      launch: _launch!,
      gameFolder: _gameFolder,
      repoFiles: repoFilesForGame(_manifestGroups, _targetGame!),
      askEveryTime: _askBeforeLinkJoin,
      queryServer: widget.queryServer,
      onAskEveryTimeChanged: (v) async {
        _askBeforeLinkJoin = v;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(ServerLink.askPrefKey, v);
      },
      onOpenLauncher: () => _openFull(),
      onDecision: (choice) async {
        if (choice == null) {
          await _exitNow();
          return;
        }
        if (choice.openSettings) {
          await _openFull(_gameFolder == null ? SettingsSection.game : SettingsSection.launch);
          return;
        }
        await _connectAndLaunch(executableId: choice.executableId, cachedInfo: choice.info);
      },
    );
  }

  Widget _buildEnableGame() {
    final g = _targetGame!;
    return _compactFrame(
      icon: GameIcon(g, size: 32),
      title: tr('{game} is disabled', {'game': g.name}),
      subtitle: _link?.address,
      body: Text(tr('Enable {game} to join this server?', {'game': g.name})),
      actions: [
        TextButton(onPressed: () => _openFull(), child: Text(tr('Open launcher'))),
        const Spacer(),
        TextButton(onPressed: _exitNow, child: Text(tr('Cancel'))),
        const SizedBox(width: 8),
        ElevatedButton(onPressed: _enableTargetGameAndContinue, child: Text(tr('Enable'))),
      ],
    );
  }

  Widget _buildConnecting() {
    final g = _targetGame!;
    final link = _link!;
    final activeMd5 = _dl.downloading.keys.firstOrNull;
    final activeProgress = activeMd5 == null ? null : _dl.downloading[activeMd5];
    final activeName = activeMd5 == null
        ? null
        : _info?.files.where((f) => f.md5 == activeMd5).firstOrNull?.name;
    final source = activeMd5 == null ? '' : ServerDownloads.sourceLabel(_dl.sourceOf[activeMd5]);

    final statusText = _launching
        ? tr('Starting the game...')
        : _dl.busy
            ? (_dl.batchTotal > 1
                ? tr('Downloading addons ({i}/{total})...', {'i': _dl.batchIndex, 'total': _dl.batchTotal})
                : tr('Downloading server addon...'))
            : tr('Connecting to server...');

    return _compactFrame(
      icon: GameIcon(g, size: 32),
      titleWidget: _info != null && _info!.name.isNotEmpty
          ? srb2Name(_info!.nameSpans, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold))
          : Text(link.address, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
      subtitle: '${g.name} · ${link.address}',
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2.2)),
              const SizedBox(width: 12),
              Expanded(child: Text(statusText, style: const TextStyle(fontSize: 14))),
            ],
          ),
          if (_dl.busy) ...[
            const SizedBox(height: 14),
            LinearProgressIndicator(value: activeProgress),
            if (activeName != null || source.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                [
                  ?activeName,
                  if (source.isNotEmpty) source,
                  if (activeProgress != null) '${(activeProgress * 100).toStringAsFixed(0)}%',
                ].join(' · '),
                style: const TextStyle(fontSize: 12, color: Colors.grey),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ],
        ],
      ),
      actions: [
        TextButton(onPressed: () => _openFull(), child: Text(tr('Open launcher'))),
        const Spacer(),
        TextButton(
          onPressed: () async {
            if (_dl.busy) _dl.cancel();
            await _exitNow();
          },
          child: Text(tr('Cancel')),
        ),
      ],
    );
  }

  Widget _buildError() {
    final g = _targetGame;
    return _compactFrame(
      icon: g != null
          ? GameIcon(g, size: 32)
          : const Icon(Icons.error_outline, color: Colors.orangeAccent, size: 32),
      title: _errorTitle ?? tr('Launch error'),
      subtitle: _link == null ? null : '${g?.name ?? ''} · ${_link!.address}',
      body: SelectableText(_errorMessage ?? '', style: const TextStyle(fontSize: 13)),
      actions: [
        TextButton(onPressed: () => _openFull(), child: Text(tr('Open launcher'))),
        const Spacer(),
        if (g != null) ...[
          TextButton(
            onPressed: () => _openFull(_gameFolder == null ? SettingsSection.game : SettingsSection.launch),
            child: Text(tr('Open Settings')),
          ),
          const SizedBox(width: 8),
        ],
        ElevatedButton(onPressed: _exitNow, child: Text(tr('Close'))),
      ],
    );
  }

  Widget _compactFrame({
    required Widget icon,
    String? title,
    Widget? titleWidget,
    String? subtitle,
    required Widget body,
    required List<Widget> actions,
  }) =>
      Padding(
        padding: const EdgeInsets.all(24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    icon,
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          titleWidget ??
                              Text(title ?? '', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                          if (subtitle != null && subtitle.isNotEmpty)
                            Text(subtitle, style: const TextStyle(fontSize: 12, color: Colors.grey)),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                body,
                const SizedBox(height: 20),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 8,
                  children: actions.where((w) => w is! Spacer).toList(),
                ),
              ],
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final child = switch (_phase) {
      _LinkPhase.loading => const Center(child: CircularProgressIndicator()),
      _LinkPhase.confirm => _buildConfirm(),
      _LinkPhase.enableGame => _buildEnableGame(),
      _LinkPhase.connecting => _buildConnecting(),
      _LinkPhase.error => _buildError(),
    };
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: SafeArea(child: child),
    );
  }
}
