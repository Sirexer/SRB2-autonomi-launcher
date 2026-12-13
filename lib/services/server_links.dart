import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../models/srb2_server.dart';
import 'servers_store.dart';

/// Канал `srb2al/links`: нативная часть присылает `onLink` со ссылкой, когда
/// запущен второй экземпляр. Обработчик у канала один, а слушателей может быть
/// несколько (экран входа по ссылке и главное окно). Поэтому смена экранов
/// не должна затирать чужой обработчик: слушатели добавляются и убираются
/// по одному.
class ServerLinkChannel {
  ServerLinkChannel._();

  static const channelName = 'srb2al/links';
  static const _channel = MethodChannel(channelName);
  static bool _bound = false;
  static final List<ValueChanged<String>> _listeners = [];

  static void addListener(ValueChanged<String> listener) {
    if (!_bound) {
      _bound = true;
      _channel.setMethodCallHandler((call) async {
        if (call.method != 'onLink' || call.arguments is! String) return;
        final raw = call.arguments as String;
        for (final l in List.of(_listeners)) {
          l(raw);
        }
      });
    }
    if (!_listeners.contains(listener)) _listeners.add(listener);
  }

  static void removeListener(ValueChanged<String> listener) => _listeners.remove(listener);

  @visibleForTesting
  static void resetForTest() {
    _listeners.clear();
    if (_bound) _channel.setMethodCallHandler(null);
    _bound = false;
  }
}

/// Разобранная ссылка вида `srb2al://join/<game_id>/<host>[:<port>]`
/// (или без `game_id`: `srb2al://join/<host>[:<port>]`).
class ServerLink {
  static const scheme = 'srb2al';
  static const askPrefKey = 'link_ask_before_join';
  static final _gameIdRe = RegExp(r'^[a-z0-9_.-]{1,41}$');
  static final _badHostRe = RegExp(r'[\s/\\"`\x00-\x1f]');

  final String? gameId;
  final String host;
  final int port;

  const ServerLink({this.gameId, required this.host, required this.port});

  String get address => host.contains(':') ? '[$host]:$port' : '$host:$port';
  String get key => serverKey(host, port);

  /// Собирает ссылку для копирования и передачи.
  static String buildUrl(String gameId, String host, int port) {
    final addr = host.contains(':') && !host.startsWith('[') ? '[$host]:$port' : '$host:$port';
    return '$scheme://join/$gameId/$addr';
  }

  static String _stripQuotes(String raw) {
    var s = raw.trim();
    if (s.length >= 2 && ((s.startsWith('"') && s.endsWith('"')) || (s.startsWith("'") && s.endsWith("'")))) {
      s = s.substring(1, s.length - 1).trim();
    }
    return s;
  }

  /// Разбирает `srb2al://...`. Возвращает null при неверном формате.
  static ServerLink? parse(String raw) {
    final s = _stripQuotes(raw);
    if (!s.toLowerCase().startsWith('$scheme://')) return null;
    var rest = s.substring(scheme.length + 3);
    final qIdx = rest.indexOf(RegExp(r'[?#]'));
    if (qIdx >= 0) rest = rest.substring(0, qIdx);
    while (rest.endsWith('/')) {
      rest = rest.substring(0, rest.length - 1);
    }
    final parts = [for (final part in rest.split('/')) if (part.isNotEmpty) part];
    if (parts.length < 2 || parts.length > 3) return null;

    final String? gameId;
    final String addrPart;
    final head = parts.first.toLowerCase();
    if (head == 'join' || head == 'connect') {
      if (parts.length == 2) {
        gameId = null;
        addrPart = parts[1];
      } else {
        gameId = parts[1].toLowerCase();
        addrPart = parts[2];
      }
    } else if (parts.length == 2) {
      gameId = head;
      addrPart = parts[1];
    } else {
      return null;
    }

    if (gameId != null && !_gameIdRe.hasMatch(gameId)) return null;
    final parsed = parseServerAddress(addrPart);
    if (parsed == null) return null;
    final (host, port) = parsed;
    if (host.isEmpty || _badHostRe.hasMatch(host)) return null;
    return ServerLink(gameId: gameId, host: host, port: port);
  }

  /// Ищет первую валидную ссылку `srb2al://` среди аргументов командной строки.
  static String? extractFromArgs(List<String> args) {
    for (final arg in args) {
      if (parse(arg) != null) return arg.trim();
    }
    return null;
  }

  /// Ищет первый аргумент со схемой `srb2al://` (включая пустые/битые ссылки,
  /// чтобы показать уведомление об ошибке в главном окне лаунчера).
  static String? extractAnyFromArgs(List<String> args) {
    for (final arg in args) {
      final s = _stripQuotes(arg);
      if (s.toLowerCase().startsWith('$scheme://')) return s;
    }
    return null;
  }
}

enum LinkRegistrationState { registered, otherTarget, notRegistered, unsupported }

class LinkRegistrationStatus {
  final LinkRegistrationState state;
  final String? registeredPath;

  const LinkRegistrationStatus(this.state, [this.registeredPath]);
}

/// Регистрация обработчика протокола `srb2al://` в ОС без прав администратора:
/// HKCU\Software\Classes\srb2al на Windows, ~/.local/share/applications на Linux.
class ServerLinkRegistry {
  ServerLinkRegistry._();

  static const _desktopId = 'com.srb2.autonomi_launcher.srb2al.desktop';

  /// Текущий путь к исполняемому файлу (для AppImage — сам файл AppImage).
  static String get currentExecutable {
    if (Platform.isLinux) {
      final appImage = (Platform.environment['APPIMAGE'] ?? '').trim();
      if (appImage.isNotEmpty) return appImage;
    }
    return Platform.resolvedExecutable;
  }

  static LinkRegistrationStatus status() {
    if (Platform.isWindows) return _windowsStatus();
    if (Platform.isLinux) return linuxStatusFor();
    return const LinkRegistrationStatus(LinkRegistrationState.unsupported);
  }

  static Future<bool> register() async {
    if (Platform.isWindows) return _windowsRegister();
    if (Platform.isLinux) return linuxRegisterFor();
    return false;
  }

  static Future<bool> unregister() async {
    if (Platform.isWindows) return _windowsUnregister();
    if (Platform.isLinux) return linuxUnregisterFor();
    return false;
  }

  /// Выделяет путь к exe из команды реестра вида `"C:\...\srb2al.exe" "%1"`.
  @visibleForTesting
  static String? parseCommandExecutable(String? command) {
    if (command == null) return null;
    final s = command.trim();
    if (s.isEmpty) return null;
    if (s.startsWith('"')) {
      final end = s.indexOf('"', 1);
      if (end <= 1) return null;
      return s.substring(1, end);
    }
    final space = s.indexOf(RegExp(r'\s'));
    return space < 0 ? s : s.substring(0, space);
  }

  // ---- Linux XDG .desktop ----

  static String _linuxApplicationsDir([String? dataHomeOverride]) {
    final envData = (dataHomeOverride ?? Platform.environment['XDG_DATA_HOME'] ?? '').trim();
    final base = envData.isNotEmpty
        ? envData
        : p.join(Platform.environment['HOME'] ?? '', '.local', 'share');
    return p.join(base, 'applications');
  }

  @visibleForTesting
  static LinkRegistrationStatus linuxStatusFor({String? dataHome, String? executable}) {
    final exe = executable ?? currentExecutable;
    final file = File(p.join(_linuxApplicationsDir(dataHome), _desktopId));
    if (!file.existsSync()) return const LinkRegistrationStatus(LinkRegistrationState.notRegistered);
    try {
      String? execLine;
      for (final line in file.readAsLinesSync()) {
        if (line.startsWith('Exec=')) {
          execLine = line.substring(5).trim();
          break;
        }
      }
      final parsed = parseCommandExecutable(execLine);
      if (parsed == null || parsed.isEmpty) {
        return const LinkRegistrationStatus(LinkRegistrationState.otherTarget);
      }
      final same = p.normalize(parsed) == p.normalize(exe);
      return LinkRegistrationStatus(
        same ? LinkRegistrationState.registered : LinkRegistrationState.otherTarget,
        parsed,
      );
    } catch (_) {
      return const LinkRegistrationStatus(LinkRegistrationState.notRegistered);
    }
  }

  @visibleForTesting
  static Future<bool> linuxRegisterFor({
    String? dataHome,
    String? executable,
    bool runXdgTools = true,
  }) async {
    try {
      final dirPath = _linuxApplicationsDir(dataHome);
      final dir = Directory(dirPath);
      await dir.create(recursive: true);
      final exe = (executable ?? currentExecutable).replaceAll('"', '\\"');
      final file = File(p.join(dirPath, _desktopId));
      await file.writeAsString(
        '[Desktop Entry]\n'
        'Type=Application\n'
        'Name=SRB2 Autonomi Launcher (srb2al://)\n'
        'Comment=Join SRB2 servers via srb2al:// links\n'
        'Exec="$exe" %u\n'
        'Icon=srb2al\n'
        'Terminal=false\n'
        'NoDisplay=true\n'
        'MimeType=x-scheme-handler/${ServerLink.scheme};\n'
        'Categories=Game;\n',
      );
      if (runXdgTools) {
        try {
          await Process.run('xdg-mime', ['default', _desktopId, 'x-scheme-handler/${ServerLink.scheme}']);
        } catch (_) {}
        try {
          await Process.run('update-desktop-database', [dirPath]);
        } catch (_) {}
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  @visibleForTesting
  static Future<bool> linuxUnregisterFor({String? dataHome, bool runXdgTools = true}) async {
    try {
      final dirPath = _linuxApplicationsDir(dataHome);
      final file = File(p.join(dirPath, _desktopId));
      if (await file.exists()) await file.delete();
      if (runXdgTools) {
        try {
          await Process.run('update-desktop-database', [dirPath]);
        } catch (_) {}
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  // ---- Windows HKCU\Software\Classes\srb2al ----

  static const _hkcu = 0x80000001;
  static const _keyRead = 0x20019;
  static const _keyWrite = 0x20006;
  static const _regSz = 1;
  static const _winBaseKey = r'Software\Classes\srb2al';
  static const _winCmdKey = r'Software\Classes\srb2al\shell\open\command';
  static const _winIconKey = r'Software\Classes\srb2al\DefaultIcon';

  static final DynamicLibrary? _advapi = Platform.isWindows ? DynamicLibrary.open('advapi32.dll') : null;

  static LinkRegistrationStatus _windowsStatus() {
    final cmd = _winQueryString(_winCmdKey, null);
    if (cmd == null) return const LinkRegistrationStatus(LinkRegistrationState.notRegistered);
    final parsed = parseCommandExecutable(cmd);
    if (parsed == null) return const LinkRegistrationStatus(LinkRegistrationState.otherTarget);
    final same = p.normalize(parsed).toLowerCase() == p.normalize(currentExecutable).toLowerCase();
    return LinkRegistrationStatus(
      same ? LinkRegistrationState.registered : LinkRegistrationState.otherTarget,
      parsed,
    );
  }

  static bool _windowsRegister() {
    final exe = currentExecutable;
    return _winSetString(_winBaseKey, null, 'URL:SRB2 Autonomi Launcher Protocol') &&
        _winSetString(_winBaseKey, 'URL Protocol', '') &&
        _winSetString(_winIconKey, null, '"$exe",0') &&
        _winSetString(_winCmdKey, null, '"$exe" "%1"');
  }

  static bool _windowsUnregister() {
    final lib = _advapi;
    if (lib == null) return false;
    final deleteTree = lib.lookupFunction<Int32 Function(UintPtr, Pointer<Utf16>),
        int Function(int, Pointer<Utf16>)>('RegDeleteTreeW');
    final subKey = _winBaseKey.toNativeUtf16();
    try {
      final rc = deleteTree(_hkcu, subKey);
      return rc == 0 || rc == 2; // ERROR_SUCCESS or ERROR_FILE_NOT_FOUND
    } finally {
      calloc.free(subKey);
    }
  }

  static String? _winQueryString(String subKey, String? valueName) {
    final lib = _advapi;
    if (lib == null) return null;
    final openKey = lib.lookupFunction<
        Int32 Function(UintPtr, Pointer<Utf16>, Uint32, Uint32, Pointer<UintPtr>),
        int Function(int, Pointer<Utf16>, int, int, Pointer<UintPtr>)>('RegOpenKeyExW');
    final queryValue = lib.lookupFunction<
        Int32 Function(UintPtr, Pointer<Utf16>, Pointer<Uint32>, Pointer<Uint32>, Pointer<Uint8>, Pointer<Uint32>),
        int Function(int, Pointer<Utf16>, Pointer<Uint32>, Pointer<Uint32>, Pointer<Uint8>, Pointer<Uint32>)>(
        'RegQueryValueExW');
    final closeKey = lib.lookupFunction<Int32 Function(UintPtr), int Function(int)>('RegCloseKey');

    final keyPtr = calloc<UintPtr>();
    final subPtr = subKey.toNativeUtf16();
    final valPtr = valueName == null ? nullptr : valueName.toNativeUtf16();
    final typePtr = calloc<Uint32>();
    final sizePtr = calloc<Uint32>();
    Pointer<Uint8> buf = nullptr;
    try {
      if (openKey(_hkcu, subPtr, 0, _keyRead, keyPtr) != 0) return null;
      try {
        final hKey = keyPtr.value;
        sizePtr.value = 0;
        final rc1 = queryValue(hKey, valPtr, nullptr, typePtr, nullptr, sizePtr);
        if (rc1 != 0 || sizePtr.value == 0) return null;
        final bytes = sizePtr.value;
        buf = calloc<Uint8>(bytes);
        final rc2 = queryValue(hKey, valPtr, nullptr, typePtr, buf, sizePtr);
        if (rc2 != 0 || (typePtr.value != _regSz && typePtr.value != 2 /* REG_EXPAND_SZ */)) return null;
        return buf.cast<Utf16>().toDartString();
      } finally {
        closeKey(keyPtr.value);
      }
    } finally {
      if (buf != nullptr) calloc.free(buf);
      calloc.free(sizePtr);
      calloc.free(typePtr);
      if (valPtr != nullptr) calloc.free(valPtr);
      calloc.free(subPtr);
      calloc.free(keyPtr);
    }
  }

  static bool _winSetString(String subKey, String? valueName, String data) {
    final lib = _advapi;
    if (lib == null) return false;
    final createKey = lib.lookupFunction<
        Int32 Function(UintPtr, Pointer<Utf16>, Uint32, Pointer<Utf16>, Uint32, Uint32, Pointer<Void>,
            Pointer<UintPtr>, Pointer<Uint32>),
        int Function(int, Pointer<Utf16>, int, Pointer<Utf16>, int, int, Pointer<Void>,
            Pointer<UintPtr>, Pointer<Uint32>)>('RegCreateKeyExW');
    final setValue = lib.lookupFunction<
        Int32 Function(UintPtr, Pointer<Utf16>, Uint32, Uint32, Pointer<Uint8>, Uint32),
        int Function(int, Pointer<Utf16>, int, int, Pointer<Uint8>, int)>('RegSetValueExW');
    final closeKey = lib.lookupFunction<Int32 Function(UintPtr), int Function(int)>('RegCloseKey');

    final keyPtr = calloc<UintPtr>();
    final subPtr = subKey.toNativeUtf16();
    final valPtr = valueName == null ? nullptr : valueName.toNativeUtf16();
    final dataPtr = data.toNativeUtf16();
    try {
      if (createKey(_hkcu, subPtr, 0, nullptr, 0, _keyWrite, nullptr, keyPtr, nullptr) != 0) return false;
      try {
        final byteLen = (data.length + 1) * 2;
        return setValue(keyPtr.value, valPtr, 0, _regSz, dataPtr.cast<Uint8>(), byteLen) == 0;
      } finally {
        closeKey(keyPtr.value);
      }
    } finally {
      calloc.free(dataPtr);
      if (valPtr != nullptr) calloc.free(valPtr);
      calloc.free(subPtr);
      calloc.free(keyPtr);
    }
  }
}
