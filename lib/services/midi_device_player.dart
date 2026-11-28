import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'midi_out.dart';
import 'midi_synth.dart';

/// Проигрывание MIDI на устройство системы ([MidiOut]): ноты отправляет
/// один постоянный изолят по своему таймеру, чтобы все вызовы winmm / ALSA
/// шли строго из одного потока по очереди. Пауза — тишина на всех каналах;
/// перемотка — тишина и заново все инструменты, контроллеры и высота тона
/// до нового места; громкость — громкость каналов (CC7), устройство не
/// трогается. Для визуализации — уровни звучащих нот по полосам.
class MidiDevicePlayback {
  /// Полос визуализации (как у плеера).
  static const bars = 48;

  final int _id;
  final SendPort _commands;
  final ReceivePort _events;

  /// Длина трека.
  final Duration length;
  final String _device;

  String get device => _device;

  Duration _reported = Duration.zero;
  final Stopwatch _since = Stopwatch();
  bool _paused = false;
  bool _stopped = false;

  /// Трек доиграл до конца (без повтора).
  bool finished = false;

  /// Уровни полос 0..1 (последние присланные).
  Float32List levels = Float32List(bars);

  /// Устройство отказало во время игры (текст ошибки).
  String? error;

  MidiDevicePlayback._(this._id, this._commands, this._events, this.length, this._device);

  /// Устройством владеет один трек за раз; все операции открытия, смены и
  /// закрытия выполняются строго последовательно.
  static MidiDevicePlayback? _current;

  /// Сколько устройств сейчас открыто (для тестов: не больше одного).
  @visibleForTesting
  static int get openCount => _current == null ? 0 : 1;

  static Future<void> _serial = Future.value();
  static Isolate? _hostIsolate;
  static SendPort? _hostPort;
  static ReceivePort? _hostExit;
  static ReceivePort? _hostError;
  static int _nextId = 1;
  static Completer<SendPort>? _hostStarting;

  Future<void>? _stopFuture;

  static Future<T> _runSerialized<T>(Future<T> Function() fn) {
    final completer = Completer<T>();
    _serial = _serial.whenComplete(() async {
      try {
        completer.complete(await fn());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  static Future<SendPort> _ensureHost() async {
    if (_hostPort case final p?) return p;
    if (_hostStarting case final pending?) return pending.future;
    final starting = _hostStarting = Completer<SendPort>();
    final ready = ReceivePort();
    final exit = ReceivePort();
    final err = ReceivePort();
    _hostExit = exit;
    _hostError = err;

    void dropHost([Object? failure]) {
      _hostPort = null;
      _hostIsolate = null;
      _hostExit?.close();
      _hostError?.close();
      _hostExit = null;
      _hostError = null;
      if (!starting.isCompleted) {
        starting.completeError(failure ?? StateError('MIDI worker exited unexpectedly'));
      }
      if (identical(_hostStarting, starting)) _hostStarting = null;
    }

    late StreamSubscription<dynamic> readySub;
    readySub = ready.listen((m) {
      if (m is SendPort && !starting.isCompleted) {
        _hostPort = m;
        starting.complete(m);
      }
      readySub.cancel();
      ready.close();
    });
    err.listen((e) {
      final msg = e is List && e.isNotEmpty ? '${e.first}' : '$e';
      dropHost(StateError(msg));
    });
    exit.listen((_) => dropHost());

    try {
      _hostIsolate = await Isolate.spawn(
        _hostMain,
        ready.sendPort,
        onError: err.sendPort,
        onExit: exit.sendPort,
        debugName: 'midi-out',
      );
      return await starting.future.timeout(const Duration(seconds: 10));
    } catch (e) {
      readySub.cancel();
      ready.close();
      _killHost();
      rethrow;
    } finally {
      if (identical(_hostStarting, starting)) _hostStarting = null;
    }
  }

  static void _killHost() {
    _hostPort = null;
    _hostIsolate?.kill(priority: Isolate.immediate);
    _hostIsolate = null;
    _hostExit?.close();
    _hostError?.close();
    _hostExit = null;
    _hostError = null;
  }

  /// Открывает устройство [device] и начинает играть [file] с [from].
  /// Не открылось — исключение с причиной.
  static Future<MidiDevicePlayback> start(String device, MidiFile file,
          {Duration from = Duration.zero, double volume = 1, bool loop = false}) =>
      _runSerialized(() => _openTrack(device, file, from: from, volume: volume, loop: loop, reuse: false));

  /// Переключает уже открытое устройство на другой трек без его закрытия и
  /// повторного открытия (на Windows это исключает гонки и зависания winmm).
  Future<MidiDevicePlayback> replace(MidiFile file,
          {Duration from = Duration.zero, double volume = 1, bool loop = false}) =>
      _runSerialized(() => _openTrack(_device, file, from: from, volume: volume, loop: loop, reuse: true));

  static Future<MidiDevicePlayback> _openTrack(
    String device,
    MidiFile file, {
    required Duration from,
    required double volume,
    required bool loop,
    required bool reuse,
  }) async {
    final prev = _current;
    final canReuse = reuse && prev != null && !prev._stopped && prev._device == device;
    if (!canReuse && prev != null) {
      await prev._closeNow();
    }

    final host = await _ensureHost();
    final id = _nextId++;
    final n = file.events.length;
    final times = Float64List(n);
    final msgs = Int32List(n);
    for (var i = 0; i < n; i++) {
      final e = file.events[i];
      times[i] = e.time;
      msgs[i] = e.status | (e.a << 8) | (e.b << 16);
    }

    final events = ReceivePort();
    final ack = ReceivePort();
    final ready = Completer<void>();
    late MidiDevicePlayback playback;
    var assigned = false;

    final ackSub = ack.listen((m) {
      if (ready.isCompleted) return;
      if (m is String) {
        ready.completeError(StateError(m));
      } else {
        ready.complete();
      }
    });
    final exit = ReceivePort();
    exit.listen((_) {
      if (!ready.isCompleted) ready.completeError(StateError('MIDI device worker stopped unexpectedly'));
    });
    _hostIsolate?.addOnExitListener(exit.sendPort);

    events.listen((m) {
      if (!assigned) return;
      if (m is String) {
        playback.error = m;
      } else if (m is (double, Float32List?)) {
        playback._reported = Duration(microseconds: (m.$1 * 1e6).round());
        playback._since
          ..reset()
          ..start();
        if (m.$2 != null) playback.levels = m.$2!;
      } else if (m == #end) {
        playback.finished = true;
      }
    });

    host.send((
      'start',
      id,
      device,
      TransferableTypedData.fromList([times]),
      TransferableTypedData.fromList([msgs]),
      file.duration,
      from.inMicroseconds / 1e6,
      volume,
      loop,
      canReuse,
      events.sendPort,
      ack.sendPort,
    ));

    try {
      await ready.future.timeout(const Duration(seconds: 10));
      if (canReuse) prev._markReplaced();
      playback = MidiDevicePlayback._(
        id,
        host,
        events,
        Duration(microseconds: (file.duration * 1e6).round()),
        device,
      );
      assigned = true;
      playback._reported = from;
      playback._since.start();
      _current = playback;
      return playback;
    } catch (e) {
      events.close();
      if (e is TimeoutException) _killHost();
      rethrow;
    } finally {
      _hostIsolate?.removeOnExitListener(exit.sendPort);
      exit.close();
      await ackSub.cancel();
      ack.close();
    }
  }

  void _markReplaced() {
    if (_stopped) return;
    _stopped = true;
    _stopFuture ??= Future.value();
    _events.close();
    if (identical(_current, this)) _current = null;
  }

  /// Где сейчас трек (между отчётами изолята — по своим часам).
  Duration get position {
    if (_paused || finished) return _reported;
    final p = _reported + _since.elapsed;
    return p > length ? length : p;
  }

  void pause() {
    if (_stopped) return;
    _reported = position;
    _paused = true;
    _commands.send(('pause', _id));
  }

  void resume() {
    if (_stopped) return;
    _paused = false;
    _since
      ..reset()
      ..start();
    _commands.send(('resume', _id));
  }

  void seek(Duration to) {
    if (_stopped) return;
    finished = false;
    _reported = to;
    _since
      ..reset()
      ..start();
    _commands.send(('seek', _id, to.inMicroseconds / 1e6));
  }

  void setVolume(double v) {
    if (!_stopped) _commands.send(('volume', _id, v));
  }

  void setLoop(bool v) {
    if (!_stopped) _commands.send(('loop', _id, v));
  }

  /// Тишина, устройство закрывается. Повторный вызов ждёт того же.
  Future<void> stop() => _stopFuture ??= _runSerialized(_closeNow);

  Future<void> _closeNow() async {
    if (_stopped) return;
    _stopped = true;
    _events.close();
    final host = _hostPort;
    if (host != null) {
      final ack = ReceivePort();
      final done = Completer<void>();
      final sub = ack.listen((_) {
        if (!done.isCompleted) done.complete();
      });
      final exit = ReceivePort();
      exit.listen((_) {
        if (!done.isCompleted) done.complete();
      });
      _hostIsolate?.addOnExitListener(exit.sendPort);
      host.send(('stop', _id, ack.sendPort));
      await done.future.timeout(const Duration(seconds: 3), onTimeout: _killHost);
      _hostIsolate?.removeOnExitListener(exit.sendPort);
      exit.close();
      await sub.cancel();
      ack.close();
    }
    if (identical(_current, this)) _current = null;
  }

  // --- Изолят ---

  static void _hostMain(SendPort readyPort) {
    final commands = ReceivePort();
    readyPort.send(commands.sendPort);

    MidiOut? out;
    String? openDevice;
    MidiPlaybackCore? core;
    SendPort? clientEvents;
    var activeSession = 0;
    var pumping = false;

    void startPump() {
      if (pumping || core == null) return;
      pumping = true;
      () async {
        var lastReport = -1.0;
        while (core != null) {
          final c = core!;
          final sid = activeSession;
          final events = clientEvents;
          final now = c.step();
          if (sid != activeSession || !identical(core, c)) break;
          if (c.ended) {
            events?.send(#end);
            c.ended = false;
          }
          // Отчёт ~30 раз в секунду: место и уровни полос.
          if (now - lastReport >= 0.033 || now < lastReport) {
            lastReport = now;
            events?.send((c.time, c.levels()));
          }
          // Сон до ближайшей ноты, но не дольше 2 мс: команды тоже нужно читать.
          await Future<void>.delayed(Duration(microseconds: (c.untilNext() * 1e6).clamp(500, 2000).round()));
        }
        pumping = false;
        if (core != null) startPump();
      }();
    }

    commands.listen((m) {
      switch (m) {
        case (
            'start',
            final int id,
            final String device,
            final TransferableTypedData times,
            final TransferableTypedData msgs,
            final double duration,
            final double from,
            final double volume,
            final bool loop,
            final bool reuse,
            final SendPort events,
            final SendPort ack,
          ):
          if (!reuse || out == null || openDevice != device) {
            activeSession++;
            core = null;
            clientEvents = null;
            if (out != null) {
              try {
                out!.close();
              } catch (_) {}
              out = null;
              openDevice = null;
            }
            try {
              out = MidiOut.open(device);
              openDevice = device;
            } catch (e) {
              ack.send('$e');
              return;
            }
          }
          activeSession = id;
          clientEvents = events;
          core = MidiPlaybackCore(
            out!,
            times.materialize().asFloat64List(),
            msgs.materialize().asInt32List(),
            duration,
            volume,
            loop,
          )..seek(from);
          ack.send(out!.handle);
          startPump();
        case ('pause', final int id) when id == activeSession:
          core?.pause();
        case ('resume', final int id) when id == activeSession:
          core?.resume();
        case ('seek', final int id, final double t) when id == activeSession:
          core?.seek(t);
        case ('volume', final int id, final double v) when id == activeSession:
          core?.setVolume(v);
        case ('loop', final int id, final bool v) when id == activeSession:
          if (core case final c?) c.loop = v;
        case ('stop', final int id, final SendPort ack):
          if (id == activeSession) {
            activeSession++;
            core = null;
            clientEvents = null;
            try {
              out?.close();
            } catch (_) {}
            out = null;
            openDevice = null;
          }
          ack.send(null);
      }
    });
  }
}

/// Состояние проигрывания в изоляте (открыт для тестов).
@visibleForTesting
class MidiPlaybackCore {
  final MidiOut out;
  final Float64List times;
  final Int32List msgs;
  final double duration;
  double volume;
  bool loop;

  MidiPlaybackCore(this.out, this.times, this.msgs, this.duration, this.volume, this.loop);

  final Stopwatch _clock = Stopwatch();
  double _offset = 0; // время трека в момент запуска часов
  int _next = 0;
  bool paused = false;
  bool ended = false;

  /// Громкость каналов из файла (CC7); отправляется умноженной на [volume].
  final List<int> _channelVolume = List.filled(16, 100);

  /// Звучащие ноты: канал*128+нота → сила.
  final Map<int, int> _notes = {};

  double get time => paused ? _offset : _offset + _clock.elapsedMicroseconds / 1e6;

  /// Отправляет всё, чему пришло время; текущее время трека.
  double step() {
    if (paused) return time;
    final t = time;
    while (_next < times.length && times[_next] <= t) {
      _send(msgs[_next++]);
    }
    if (_next >= times.length && t >= duration) {
      if (loop) {
        seek(0);
      } else if (!ended && !paused) {
        pause();
        _offset = duration;
        ended = true;
      }
    }
    return t;
  }

  /// Секунд до следующего события.
  double untilNext() => _next < times.length && !paused ? math.max(0, times[_next] - time) : 0.002;

  void _send(int m) {
    final status = m & 0xFF, a = (m >> 8) & 0x7F, b = (m >> 16) & 0x7F;
    final ch = status & 0x0F;
    switch (status & 0xF0) {
      case 0x90 when b > 0:
        _notes[ch * 128 + a] = b;
      case 0x80 || 0x90:
        _notes.remove(ch * 128 + a);
      case 0xB0 when a == 7:
        _channelVolume[ch] = b;
        out.send(status, a, (b * volume).round());
        return;
      case 0xB0 when a == 120 || a == 123:
        _notes.removeWhere((k, _) => k ~/ 128 == ch);
    }
    out.send(status, a, b);
  }

  void pause() {
    if (paused) return;
    _offset = time;
    _clock.stop();
    paused = true;
    out.silence();
    _notes.clear();
  }

  void resume() {
    if (!paused) return;
    paused = false;
    _clock
      ..reset()
      ..start();
  }

  /// К времени [t]: тишина, затем все не-нотные события до [t] (инструменты,
  /// контроллеры, высота тона) — как будто трек играл с начала.
  void seek(double t) {
    out.silence();
    _notes.clear();
    for (var ch = 0; ch < 16; ch++) {
      out.send(0xB0 | ch, 121, 0); // Reset All Controllers
      out.send(0xE0 | ch, 0, 0x40); // высота тона — по центру
      _channelVolume[ch] = 100;
    }
    var i = 0;
    while (i < times.length && times[i] < t) {
      final m = msgs[i++];
      final type = m & 0xF0;
      if (type == 0x80 || type == 0x90 || type == 0xA0) continue;
      _send(m);
    }
    for (var ch = 0; ch < 16; ch++) {
      out.send(0xB0 | ch, 7, (_channelVolume[ch] * volume).round());
    }
    _next = i;
    _offset = t;
    ended = false;
    _clock
      ..reset()
      ..start();
    if (paused) _clock.stop();
  }

  void setVolume(double v) {
    volume = v.clamp(0.0, 1.0);
    for (var ch = 0; ch < 16; ch++) {
      out.send(0xB0 | ch, 7, (_channelVolume[ch] * volume).round());
    }
  }

  /// Уровни полос: ноты 24…107 (C1…B7) по [MidiDevicePlayback.bars] полосам,
  /// сила — по самой громкой ноте полосы. Ударные (канал 10) — по всем низам.
  Float32List levels() {
    final out = Float32List(MidiDevicePlayback.bars);
    for (final MapEntry(key: k, value: v) in _notes.entries) {
      final ch = k ~/ 128, note = k % 128;
      final level = math.pow(v / 127, 0.7).toDouble() * (_channelVolume[ch] / 127);
      final bar = ch == 9
          ? (note % 8)
          : (((note - 24).clamp(0, 83)) * MidiDevicePlayback.bars ~/ 84);
      if (level > out[bar]) out[bar] = level;
    }
    return out;
  }
}
