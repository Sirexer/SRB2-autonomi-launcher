import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/game.dart';
import '../models/mod_item.dart';
import '../ui/file_actions.dart' show cleanChildEnvironment;
import 'app_log.dart';
import 'manifest_service.dart';
import 'platform_utils.dart';
import 'server_downloads.dart';

/// Ключ настройки папки игры в SharedPreferences (у SRB2 — прежний ключ).
String gameFolderPrefKey(GameDef g) => g == Games.srb2 ? 'srb2_folder_path' : g.key('folder_path');

/// Сохранённая папка игры [g], очищенная от лишних пробелов/кавычек; null — не задана.
Future<String?> savedGameFolder(GameDef g, [SharedPreferences? prefs]) async {
  final sp = prefs ?? await SharedPreferences.getInstance();
  final path = PlatformUtils.cleanUserPath(sp.getString(gameFolderPrefKey(g)) ?? '');
  return path.isEmpty ? null : path;
}

/// Путь для `-file`: относительно папки игры, если файл внутри неё. SRB2
/// сравнивает начало абсолютного пути со своим путём с учётом регистра,
/// а относительный путь без `..` принимает всегда.
String gameRelativePath(String folder, String path) =>
    p.isWithin(folder, path) ? p.relative(path, from: folder) : path;

/// Находит исполняемый файл игры. Имена и относительные пути сначала ищутся
/// в [gameFolder], иначе остаются как есть для поиска ОС в PATH.
Future<String> resolveGameExecutable(
  String executable, {
  required GameDef game,
  required String gameFolder,
  required bool isDefault,
}) async {
  if (p.isAbsolute(executable)) return executable;

  final candidates = <String>[executable];
  if (Platform.isWindows && p.extension(executable).isEmpty) {
    candidates.add('$executable.exe');
  }
  if (isDefault) {
    candidates.addAll(PlatformUtils.knownExecutables(game: game).where((e) => e != executable));
  }

  for (final name in candidates) {
    final local = p.normalize(p.join(gameFolder, name));
    if (FileSystemEntity.typeSync(local) == FileSystemEntityType.file) {
      return local;
    }
  }
  return executable;
}

/// Восстанавливает сохранённые репозитории из `saved_repositories` в SharedPreferences.
({
  Map<String, String> raw,
  Map<String, List<ModItem>> groups,
  Set<String> imageHashes,
}) loadSavedRepositories(SharedPreferences prefs) {
  final raw = <String, String>{};
  final groups = <String, List<ModItem>>{};
  final imageHashes = <String>{};
  final savedManifestsRaw = prefs.getString('saved_repositories');
  if (savedManifestsRaw == null) {
    return (raw: raw, groups: groups, imageHashes: imageHashes);
  }
  final decoded = jsonDecode(savedManifestsRaw) as Map<String, dynamic>;
  decoded.forEach((title, jsonValue) {
    final text = jsonValue.toString();
    final mods = ManifestService.parseMainIndex(text, sourceName: title);
    groups[title] = mods;
    raw[title] = text;
    for (final mod in mods) {
      if (mod.imageHash.isNotEmpty) imageHashes.add(mod.imageHash);
    }
  });
  return (raw: raw, groups: groups, imageHashes: imageHashes);
}

/// Файлы всех подключённых репозиториев для [game] по MD5.
Map<String, RepoFileRef> repoFilesForGame(Map<String, List<ModItem>> manifestGroups, GameDef game) => {
      for (final mods in manifestGroups.values)
        for (final mod in mods)
          if (mod.forGame(game.id, orBase: game.addonBase) case final scoped?)
            for (final file in scoped.files)
              if (file.md5.isNotEmpty && file.hash.isNotEmpty) file.md5.toLowerCase(): (scoped, file),
    };

/// Запускает процесс игры в отвязанном режиме (с поддержкой alias в Linux-оболочке)
/// и возвращает PID запущенного процесса.
Future<int> startDetachedGameProcess({
  required String executable,
  required List<String> finalArgs,
  required String folder,
}) async {
  final childEnv = cleanChildEnvironment();
  var exe = executable;
  var args = finalArgs;
  if (!Platform.isWindows && !executable.contains('/') && !PlatformUtils.onPath(executable, childEnv)) {
    final viaShell = await PlatformUtils.shellCommand(executable, childEnv);
    if (viaShell != null) {
      AppLog.console('[launch] "$executable" is not on PATH; starting it through ${viaShell.$1} (alias or function)');
      exe = viaShell.$1;
      args = [...viaShell.$2, ...finalArgs];
    }
  }
  final proc = await Process.start(
    exe,
    args,
    mode: ProcessStartMode.detached,
    workingDirectory: folder,
    environment: childEnv,
    includeParentEnvironment: childEnv == null,
  );
  return proc.pid;
}
