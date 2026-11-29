import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

/// Рендер прерван: пользователь выбрал другой трек.
class RenderCancelled implements Exception {
  const RenderCancelled();
  @override
  String toString() => 'Render cancelled';
}

/// 1-байтовый нативный флаг отмены, разделяемый между главным и рабочим
/// изолятом. Освобождается только после завершения рабочего изолята.
class CancelFlag {
  final Pointer<Uint8> _ptr;
  bool _freed = false;

  CancelFlag() : _ptr = calloc<Uint8>(1);

  int get address => _ptr.address;

  void cancel() {
    if (!_freed) _ptr.value = 1;
  }

  void free() {
    if (_freed) return;
    _freed = true;
    calloc.free(_ptr);
  }
}

/// Проверяет флаг отмены по его адресу (для фонового изолята).
bool isCancelFlagSet(int address) =>
    address != 0 && Pointer<Uint8>.fromAddress(address).value != 0;

/// Задача в изоляте: входные данные, прогресс, кооперативная отмена и результат.
class IsolateJob {
  final SendPort _port;
  final Object? input;
  final int _cancelAddr;
  int _percent = -1;
  IsolateJob._(this._port, this.input, this._cancelAddr);

  bool get isCancelled => isCancelFlagSet(_cancelAddr);

  /// Доля готового (0..1); отправляется не чаще раза на процент.
  void progress(double p) {
    final percent = (p * 100).floor();
    if (percent == _percent) return;
    _percent = percent;
    _port.send(p);
  }

  void done(Object? result) => _port.send(_Result(result));
}

class _Result {
  final Object? value;
  const _Result(this.value);
}

void _entry((void Function(IsolateJob), Object?, SendPort, int) m) {
  try {
    m.$1(IsolateJob._(m.$3, m.$2, m.$4));
  } on RenderCancelled {
    // Отмена уже раскрутила стек через все блоки finally.
  }
}

/// Запускает [entry] в отдельном изоляте с [input]. Возвращает то, что
/// передано в [IsolateJob.done]. Если [cancelled] вернёт true, изоляту
/// выставляется флаг кооперативной отмены (чтобы сработали блоки finally)
/// и бросается [RenderCancelled]. Ошибка в изоляте — FormatException с её текстом.
Future<Object?> runKillable(
  void Function(IsolateJob job) entry,
  Object? input, {
  void Function(double progress)? onProgress,
  bool Function()? cancelled,
}) async {
  final port = ReceivePort();
  final exitPort = ReceivePort();
  final flag = CancelFlag();
  final result = Completer<Object?>();
  Isolate? isolate;
  Timer? poll;
  Timer? forceKill;
  var exited = false;

  void armForceKill() {
    forceKill ??= Timer(const Duration(seconds: 2), () {
      if (!exited) isolate?.kill(priority: Isolate.immediate);
    });
  }

  void requestCancel() {
    flag.cancel();
    if (!result.isCompleted) result.completeError(const RenderCancelled());
    if (isolate != null && !exited) armForceKill();
  }

  exitPort.listen((_) {
    exited = true;
    forceKill?.cancel();
    flag.free();
    exitPort.close();
  });

  port.listen((msg) {
    if (result.isCompleted) return;
    if (cancelled?.call() ?? false) {
      requestCancel();
    } else if (msg is double) {
      onProgress?.call(msg);
    } else if (msg is _Result) {
      result.complete(msg.value);
    } else if (msg is List) {
      // Необработанная ошибка в изоляте: [текст, стек].
      result.completeError(FormatException(msg.isEmpty ? 'Render failed' : '${msg.first}'));
    } else if (msg == null) {
      result.completeError(StateError('Render stopped'));
    }
  });

  if (cancelled != null) {
    poll = Timer.periodic(const Duration(milliseconds: 30), (_) {
      if (!result.isCompleted && cancelled()) requestCancel();
    });
  }

  try {
    isolate = await Isolate.spawn(
      _entry,
      (entry, input, port.sendPort, flag.address),
      onError: port.sendPort,
      onExit: exitPort.sendPort,
    );
    return await result.future;
  } catch (e) {
    if (isolate == null) {
      flag.free();
      exitPort.close();
    } else if (e is! RenderCancelled) {
      armForceKill();
    }
    rethrow;
  } finally {
    poll?.cancel();
    port.close();
  }
}
