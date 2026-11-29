import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'killable.dart';
import 'midi_synth.dart' show MidiRenderer;
import 'music.dart';

/// Библиотеки, которыми музыку играет и сама игра: libopenmpt (трекерные
/// модули MOD/XM/IT/S3M) и libgme (Game Music Emu: SPC, VGM/VGZ, NSF...).
/// В Windows-сборках SRB2/SRB2Kart они лежат рядом с exe игры; в Linux —
/// пакеты libopenmpt0 и libgme0 (в AppImage лаунчера они уже есть).
enum NativeLib { openmpt, gme }

/// Отрисованный трек: WAV и начало петли (у VGM — из файла).
typedef RenderedMusic = (Uint8List wav, Duration? loopStart);

/// Поток декодированного 16-битного PCM из фонового изолята: заголовок приходит
/// сразу после открытия файла, затем идут порции PCM для мгновенного старта.
class NativeAudioStream {
  final int sampleRate;
  final int channels;
  final int estimatedFrames;
  final int loopMs;
  final Stream<Uint8List> chunks;
  final Future<int> totalFrames;
  final void Function() cancel;

  const NativeAudioStream({
    required this.sampleRate,
    required this.channels,
    required this.estimatedFrames,
    required this.loopMs,
    required this.chunks,
    required this.totalFrames,
    required this.cancel,
  });
}

class NativeMusic {
  NativeMusic._();

  static const rate = 44100;

  /// Самый длинный трек, который рендерим (у модулей бывает «бесконечная» длина).
  static const _maxSeconds = 20 * 60;

  /// Кадров за один вызов библиотеки.
  static const _chunk = 8192;

  static NativeLib libraryFor(MusicFormat f) => f.isTracker ? NativeLib.openmpt : NativeLib.gme;

  static List<String> _names(NativeLib lib) {
    final base = lib == NativeLib.gme ? 'gme' : 'openmpt';
    // libopenmpt-0.dll — имя в сборках MSYS2 (так её кладёт сборка лаунчера).
    if (Platform.isWindows) return ['lib$base.dll', 'lib$base-0.dll', '$base.dll'];
    if (Platform.isMacOS) return ['lib$base.dylib', 'lib$base.0.dylib'];
    return ['lib$base.so.0', 'lib$base.so'];
  }

  static String _symbol(NativeLib lib) =>
      lib == NativeLib.gme ? 'gme_open_data' : 'openmpt_module_read_interleaved_stereo';

  /// Где нашлась библиотека: полный путь или имя для системного поиска;
  /// null — нигде. Ищем рядом с лаунчером, в [dirs] (папки игр), затем в
  /// системе.
  static String? find(NativeLib lib, Iterable<String> dirs) => findLibrary(_names(lib), _symbol(lib), dirs);

  /// Библиотека с одним из имён [names], в которой есть функция [symbol]:
  /// рядом с лаунчером (и в его папке lib), в [dirs], затем в системе.
  /// Полный путь или имя для системного поиска; null — нигде.
  static String? findLibrary(List<String> names, String symbol, Iterable<String> dirs) {
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final seen = <String>{};
    final candidates = [
      for (final d in [exeDir, p.join(exeDir, 'lib'), ...dirs])
        for (final n in names) p.join(d, n),
      ...names,
    ];
    for (final c in candidates) {
      if (!seen.add(c)) continue;
      if (p.isAbsolute(c) && !File(c).existsSync()) continue;
      final opened = open(c);
      if (opened != null && opened.providesSymbol(symbol)) return c;
    }
    return null;
  }

  static final Map<String, DynamicLibrary?> _opened = {};

  static DynamicLibrary? _open(String path) => open(path);

  /// Открывает библиотеку (в Windows — с зависимостями из её папки); null — не вышло.
  static DynamicLibrary? open(String path) => _opened.putIfAbsent(path, () {
        try {
          if (Platform.isWindows && p.isAbsolute(path)) _preloadWithDependencies(path);
          return DynamicLibrary.open(path);
        } catch (_) {
          return null; // нет файла, другая разрядность и т.п.
        }
      });

  /// Windows ищет зависимости DLL рядом с exe лаунчера, а не рядом с самой
  /// DLL. Загружаем её с LOAD_WITH_ALTERED_SEARCH_PATH — тогда зависимости
  /// (например, openmpt-mpg123.dll) берутся из её папки; DynamicLibrary.open
  /// потом получит уже загруженный модуль.
  static void _preloadWithDependencies(String path) {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final loadLibraryEx = kernel32.lookupFunction<IntPtr Function(Pointer<Utf16>, IntPtr, Uint32),
        int Function(Pointer<Utf16>, int, int)>('LoadLibraryExW');
    final native = path.toNativeUtf16();
    try {
      loadLibraryEx(native, 0, 0x00000008);
    } finally {
      malloc.free(native);
    }
  }

  /// В отдельном изоляте: модуль или файл приставки → WAV библиотекой
  /// [library] (из [find]). Прогресс и отмена — как у рендера MIDI.
  /// [subtrack] — дорожка многодорожечного файла (NSF, GBS...), с нуля.
  static Future<RenderedMusic> renderInBackground(
    Uint8List bytes,
    MusicFormat format,
    String library, {
    int subtrack = 0,
    void Function(double progress)? onProgress,
    bool Function()? cancelled,
  }) async {
    final result = await runKillable(
      _renderJob,
      (TransferableTypedData.fromList([bytes]), format, library, subtrack),
      onProgress: onProgress,
      cancelled: cancelled,
    );
    final (wav, loopMs) = result as (TransferableTypedData, int);
    return (wav.materialize().asUint8List(), loopMs > 0 ? Duration(milliseconds: loopMs) : null);
  }

  static void _renderJob(IsolateJob job) {
    final (data, format, library, subtrack) = job.input as (TransferableTypedData, MusicFormat, String, int);
    final bytes = data.materialize().asUint8List();
    final lib = _open(library) ?? (throw StateError('Cannot load $library'));
    var sampleRate = rate, channels = 2, loopMs = 0;
    final out = BytesBuilder(copy: false);
    _decodeAny(
      lib,
      bytes,
      format,
      subtrack,
      onHeader: (r, ch, _, loop) {
        sampleRate = r;
        channels = ch;
        loopMs = loop;
      },
      onChunk: out.add,
      onProgress: job.progress,
      isCancelled: () => job.isCancelled,
    );
    final pcmBytes = out.takeBytes();
    final wav = Uint8List(44 + pcmBytes.length);
    wav.setRange(0, 44, MidiRenderer.wavHeader(pcmBytes.length, sampleRate, channels));
    wav.setRange(44, wav.length, pcmBytes);
    job.done((TransferableTypedData.fromList([wav]), loopMs));
  }

  /// Запускает потоковое декодирование/рендер [bytes] (MIDI/MUS через SoundFont
  /// или встроенный синтез, Opus, модули libopenmpt, приставки libgme)
  /// в отдельном изоляте и возвращает заголовок + поток PCM-чанков.
  static Future<NativeAudioStream> startStream(
    Uint8List bytes,
    MusicFormat format,
    String? library, {
    int subtrack = 0,
  }) async {
    final port = ReceivePort();
    final exitPort = ReceivePort();
    final flag = CancelFlag();
    final header = Completer<(int, int, int, int)>();
    final total = Completer<int>();
    final chunks = StreamController<Uint8List>();
    Isolate? isolate;
    Timer? forceKill;
    var cancelled = false;
    var exited = false;
    var returned = false;

    void failStreams(Object ex) {
      if (returned) {
        if (!total.isCompleted) total.completeError(ex);
        if (!chunks.isClosed) chunks.addError(ex);
      }
      if (!chunks.isClosed) chunks.close();
    }

    void cancel() {
      if (cancelled) return;
      cancelled = true;
      flag.cancel();
      if (isolate != null && !exited) {
        forceKill ??= Timer(const Duration(seconds: 2), () {
          if (!exited) isolate?.kill(priority: Isolate.immediate);
        });
      }
      if (!header.isCompleted) header.completeError(const RenderCancelled());
      failStreams(const RenderCancelled());
      port.close();
    }

    exitPort.listen((_) {
      exited = true;
      forceKill?.cancel();
      flag.free();
      exitPort.close();
      if (!cancelled && !total.isCompleted) {
        final ex = StateError('Stream stopped');
        if (!header.isCompleted) header.completeError(ex);
        failStreams(ex);
      }
      port.close();
    });

    port.listen((msg) {
      if (cancelled) return;
      switch (msg) {
        case ('h', final int sr, final int ch, final int est, final int loop):
          if (!header.isCompleted) header.complete((sr, ch, est, loop));
        case ('c', final TransferableTypedData data):
          if (!chunks.isClosed) chunks.add(data.materialize().asUint8List());
        case ('d', final int frames):
          if (!total.isCompleted) total.complete(frames);
          if (!chunks.isClosed) chunks.close();
          port.close();
        case ('e', final String err):
          final ex = FormatException(err);
          if (!header.isCompleted) header.completeError(ex);
          failStreams(ex);
          port.close();
        case final List list:
          final ex = FormatException(list.isEmpty ? 'Stream failed' : '${list.first}');
          if (!header.isCompleted) header.completeError(ex);
          failStreams(ex);
          port.close();
      }
    });

    try {
      isolate = await Isolate.spawn(
        _streamEntry,
        (TransferableTypedData.fromList([bytes]), format, library, subtrack, port.sendPort, flag.address),
        onError: port.sendPort,
        onExit: exitPort.sendPort,
      );
      final (sr, ch, est, loop) = await header.future;
      returned = true;
      return NativeAudioStream(
        sampleRate: sr,
        channels: ch,
        estimatedFrames: est,
        loopMs: loop,
        chunks: chunks.stream,
        totalFrames: total.future,
        cancel: cancel,
      );
    } catch (_) {
      if (isolate == null) {
        flag.free();
        exitPort.close();
      }
      cancel();
      rethrow;
    }
  }

  static void _streamEntry((TransferableTypedData, MusicFormat, String?, int, SendPort, int) init) {
    final (data, format, library, subtrack, port, cancelAddr) = init;
    bool isCancelled() => isCancelFlagSet(cancelAddr);
    try {
      final bytes = data.materialize().asUint8List();
      void sendHeader(int sr, int ch, int est, int loop) => port.send(('h', sr, ch, est, loop));
      void sendChunk(Uint8List pcm) => port.send(('c', TransferableTypedData.fromList([pcm])));
      final int total;
      if (format.isSynth) {
        total = MidiRenderer.renderStream(
          bytes,
          library,
          onHeader: sendHeader,
          onChunk: sendChunk,
          isCancelled: isCancelled,
        );
      } else {
        final lib = _open(library!) ?? (throw StateError('Cannot load $library'));
        total = _decodeAny(
          lib,
          bytes,
          format,
          subtrack,
          onHeader: sendHeader,
          onChunk: sendChunk,
          isCancelled: isCancelled,
        );
      }
      port.send(('d', total));
    } on RenderCancelled {
      // Изолят уже освободил нативные ресурсы и файл в finally.
    } catch (e) {
      port.send(('e', '$e'));
    }
  }

  static int _decodeAny(
    DynamicLibrary lib,
    Uint8List bytes,
    MusicFormat format,
    int subtrack, {
    required void Function(int rate, int channels, int estFrames, int loopMs) onHeader,
    required void Function(Uint8List pcm) onChunk,
    void Function(double)? onProgress,
    bool Function()? isCancelled,
  }) {
    if (format == MusicFormat.opus) {
      return _decodeOpus(
        lib,
        bytes,
        onHeader: onHeader,
        onChunk: onChunk,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    }
    if (format.isTracker) {
      return _decodeOpenmpt(
        lib,
        bytes,
        onHeader: onHeader,
        onChunk: onChunk,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    }
    return _decodeGme(
      lib,
      bytes,
      subtrack,
      onHeader: onHeader,
      onChunk: onChunk,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
  }

  // ---- libvorbisfile: OGG, которые не открывает stb_vorbis ----

  /// libvorbisfile (идёт со сборкой лаунчера как зависимость libopenmpt; в
  /// Linux — пакет libvorbisfile3): путь или имя; null — не нашлась.
  static String? findVorbisFile(Iterable<String> dirs) => findLibrary(
      Platform.isWindows
          ? const ['libvorbisfile-3.dll', 'libvorbisfile.dll', 'vorbisfile.dll']
          : Platform.isMacOS
              ? const ['libvorbisfile.3.dylib', 'libvorbisfile.dylib']
              : const ['libvorbisfile.so.3', 'libvorbisfile.so'],
      'ov_open_callbacks',
      dirs);

  /// В отдельном изоляте: OGG Vorbis → WAV через libvorbisfile [library].
  /// Нужно для файлов, которые встроенный декодер (stb_vorbis) не читает —
  /// например, старые OGG с floor 0.
  static Future<Uint8List> decodeVorbisInBackground(
    Uint8List bytes,
    String library, {
    void Function(double progress)? onProgress,
    bool Function()? cancelled,
  }) async {
    final result = await runKillable(
      _vorbisJob,
      (TransferableTypedData.fromList([bytes]), library),
      onProgress: onProgress,
      cancelled: cancelled,
    );
    return (result as TransferableTypedData).materialize().asUint8List();
  }

  // ---- libopus: OGG Opus → WAV ----

  /// libopus (входит в сборку SoLoud для Windows как opus.dll; в Linux — пакет
  /// libopus0): путь или имя; null — не нашлась.
  static String? findOpus(Iterable<String> dirs) => findLibrary(
      Platform.isWindows
          ? const ['opus.dll', 'libopus-0.dll', 'libopus.dll']
          : Platform.isMacOS
              ? const ['libopus.0.dylib', 'libopus.dylib']
              : const ['libopus.so.0', 'libopus.so'],
      'opus_decoder_create',
      dirs);

  /// В отдельном изоляте: OGG Opus → WAV через libopus [library].
  static Future<Uint8List> decodeOpusInBackground(
    Uint8List bytes,
    String library, {
    void Function(double progress)? onProgress,
    bool Function()? cancelled,
  }) async {
    final result = await runKillable(
      _opusJob,
      (TransferableTypedData.fromList([bytes]), library),
      onProgress: onProgress,
      cancelled: cancelled,
    );
    return (result as TransferableTypedData).materialize().asUint8List();
  }

  /// Разбор пакетов Ogg-потока (из первого логического потока или с нужным serial).
  static List<({Uint8List data, int granule, bool eos})> extractOggPackets(Uint8List b) {
    final out = <({Uint8List data, int granule, bool eos})>[];
    final bd = ByteData.sublistView(b);
    final cur = BytesBuilder(copy: false);
    int? targetSerial;
    var p = 0;
    while (p + 27 <= b.length) {
      if (b[p] != 0x4F || b[p + 1] != 0x67 || b[p + 2] != 0x67 || b[p + 3] != 0x53) break;
      final flags = b[p + 5];
      final granule = bd.getInt64(p + 6, Endian.little);
      final serial = bd.getUint32(p + 14, Endian.little);
      final segs = b[p + 26];
      var dataOff = p + 27 + segs;
      if (dataOff > b.length) break;
      var payloadLen = 0;
      for (var i = 0; i < segs; i++) {
        payloadLen += b[p + 27 + i];
      }
      if (dataOff + payloadLen > b.length) break;
      targetSerial ??= serial;
      if (serial == targetSerial) {
        if (flags & 0x01 == 0 && cur.isNotEmpty) {
          out.add((data: cur.takeBytes(), granule: -1, eos: false));
        }
        for (var i = 0; i < segs; i++) {
          final segLen = b[p + 27 + i];
          if (segLen > 0) cur.add(Uint8List.sublistView(b, dataOff, dataOff + segLen));
          dataOff += segLen;
          if (segLen < 255) {
            final isLastOnPage = i == segs - 1;
            out.add((
              data: cur.takeBytes(),
              granule: isLastOnPage ? granule : -1,
              eos: isLastOnPage && (flags & 0x04 != 0),
            ));
          }
        }
        if (flags & 0x04 != 0) break;
      } else {
        dataOff += payloadLen;
      }
      p = dataOff;
    }
    return out;
  }

  static void _opusJob(IsolateJob job) {
    final (data, library) = job.input as (TransferableTypedData, String);
    final bytes = data.materialize().asUint8List();
    final lib = _open(library) ?? (throw StateError('Cannot load $library'));
    var sampleRate = 48000, channels = 2;
    final out = BytesBuilder(copy: false);
    _decodeOpus(
      lib,
      bytes,
      onHeader: (r, ch, _, _) {
        sampleRate = r;
        channels = ch;
      },
      onChunk: out.add,
      onProgress: job.progress,
      isCancelled: () => job.isCancelled,
    );
    final pcmBytes = out.takeBytes();
    final wav = Uint8List(44 + pcmBytes.length);
    wav.setRange(0, 44, MidiRenderer.wavHeader(pcmBytes.length, sampleRate, channels));
    wav.setRange(44, wav.length, pcmBytes);
    job.done(TransferableTypedData.fromList([wav]));
  }

  static int _decodeOpus(
    DynamicLibrary lib,
    Uint8List bytes, {
    required void Function(int rate, int channels, int estFrames, int loopMs) onHeader,
    required void Function(Uint8List pcm) onChunk,
    void Function(double)? onProgress,
    bool Function()? isCancelled,
  }) {
    final packets = extractOggPackets(bytes);
    if (packets.isEmpty) throw const FormatException('libopus: empty Ogg stream');

    final head = packets.first.data;
    // 'OpusHead'
    if (head.length < 19 ||
        head[0] != 0x4F ||
        head[1] != 0x70 ||
        head[2] != 0x75 ||
        head[3] != 0x73 ||
        head[4] != 0x48 ||
        head[5] != 0x65 ||
        head[6] != 0x61 ||
        head[7] != 0x64) {
      throw const FormatException('libopus: missing OpusHead');
    }
    final hbd = ByteData.sublistView(head);
    final channels = head[9];
    if (channels < 1 || channels > 8) throw FormatException('libopus: unsupported channels ($channels)');
    var preSkip = hbd.getUint16(10, Endian.little);
    final outputGainQ78 = hbd.getInt16(16, Endian.little);
    final mappingFamily = head[18];
    const sampleRate = 48000;
    const maxFrameSize = 5760; // макс. кадр Opus: 120 мс при 48 кГц

    final initialPreSkip = preSkip;
    final lastGranule = packets.last.granule;
    final maxFrames = _maxSeconds * sampleRate;
    final estFrames = lastGranule > initialPreSkip ? math.min(lastGranule - initialPreSkip, maxFrames) : maxFrames;
    onHeader(sampleRate, channels, estFrames, 0);

    final errPtr = calloc<Int32>();
    Pointer<Void> dec = nullptr;
    var isMultistream = false;
    var pktCap = 4096;
    var pktPtr = calloc<Uint8>(pktCap);
    final pcmPtr = calloc<Int16>(maxFrameSize * channels);
    Pointer<Uint8> mapPtr = nullptr;

    try {
      if (mappingFamily == 0 && (channels == 1 || channels == 2)) {
        final create = lib.lookupFunction<
            Pointer<Void> Function(Int32, Int32, Pointer<Int32>),
            Pointer<Void> Function(int, int, Pointer<Int32>)>('opus_decoder_create');
        dec = create(sampleRate, channels, errPtr);
      } else {
        if (head.length < 21 + channels) throw const FormatException('libopus: truncated multistream OpusHead');
        isMultistream = true;
        final streams = head[19];
        final coupled = head[20];
        mapPtr = calloc<Uint8>(channels);
        mapPtr.asTypedList(channels).setRange(0, channels, head, 21);
        final createMs = lib.lookupFunction<
            Pointer<Void> Function(Int32, Int32, Int32, Int32, Pointer<Uint8>, Pointer<Int32>),
            Pointer<Void> Function(int, int, int, int, Pointer<Uint8>, Pointer<Int32>)>(
            'opus_multistream_decoder_create');
        dec = createMs(sampleRate, channels, streams, coupled, mapPtr, errPtr);
      }
      if (dec == nullptr || errPtr.value != 0) {
        throw StateError('opus_decoder_create failed (${errPtr.value})');
      }

      final decodeSingle = isMultistream
          ? null
          : lib.lookupFunction<
              Int32 Function(Pointer<Void>, Pointer<Uint8>, Int32, Pointer<Int16>, Int32, Int32),
              int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Int16>, int, int)>('opus_decode');
      final decodeMs = isMultistream
          ? lib.lookupFunction<
              Int32 Function(Pointer<Void>, Pointer<Uint8>, Int32, Pointer<Int16>, Int32, Int32),
              int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Int16>, int, int)>('opus_multistream_decode')
          : null;

      final audioStart = packets.length > 1 &&
              packets[1].data.length >= 8 &&
              packets[1].data[0] == 0x4F &&
              packets[1].data[4] == 0x54
          ? 2 // OpusTags
          : 1;
      final audioPackets = packets.length - audioStart;
      final chunkBuf = BytesBuilder(copy: false);
      final gainScale = outputGainQ78 == 0 ? 1.0 : math.pow(10.0, outputGainQ78 / (20.0 * 256.0)).toDouble();
      var firstEmitted = false;
      var totalFrames = 0;

      for (var i = audioStart; i < packets.length; i++) {
        if (isCancelled?.call() ?? false) throw const RenderCancelled();
        final pkt = packets[i];
        if (pkt.data.isEmpty) continue;
        if (pkt.data.length > pktCap) {
          calloc.free(pktPtr);
          pktCap = pkt.data.length;
          pktPtr = calloc<Uint8>(pktCap);
        }
        pktPtr.asTypedList(pkt.data.length).setAll(0, pkt.data);
        final decoded = isMultistream
            ? decodeMs!(dec, pktPtr, pkt.data.length, pcmPtr, maxFrameSize, 0)
            : decodeSingle!(dec, pktPtr, pkt.data.length, pcmPtr, maxFrameSize, 0);
        if (decoded <= 0) continue;

        var startFrame = 0;
        if (preSkip > 0) {
          final skip = math.min(preSkip, decoded);
          preSkip -= skip;
          startFrame = skip;
        }
        var keepFrames = decoded - startFrame;
        if (pkt.eos && pkt.granule > 0) {
          final expectedTotal = pkt.granule - initialPreSkip;
          if (expectedTotal >= 0 && totalFrames + keepFrames > expectedTotal) {
            keepFrames = math.max(0, expectedTotal - totalFrames);
          }
        }
        if (totalFrames + keepFrames > maxFrames) {
          keepFrames = math.max(0, maxFrames - totalFrames);
        }
        if (keepFrames > 0) {
          final slice = pcmPtr.asTypedList(decoded * channels);
          final fromIdx = startFrame * channels;
          final toIdx = (startFrame + keepFrames) * channels;
          if (gainScale == 1.0) {
            chunkBuf.add(Uint8List.fromList(Uint8List.sublistView(slice, fromIdx, toIdx)));
          } else {
            final scaled = Int16List(keepFrames * channels);
            for (var s = 0; s < scaled.length; s++) {
              scaled[s] = (slice[fromIdx + s] * gainScale).round().clamp(-32768, 32767);
            }
            chunkBuf.add(Uint8List.fromList(Uint8List.sublistView(scaled)));
          }
          totalFrames += keepFrames;
          final threshold = firstEmitted ? (sampleRate ~/ 2) * channels * 2 : (sampleRate ~/ 5) * channels * 2;
          if (chunkBuf.length >= threshold) {
            firstEmitted = true;
            onChunk(chunkBuf.takeBytes());
          }
        }
        if (audioPackets > 0) onProgress?.call((i - audioStart + 1) / audioPackets);
        if (totalFrames >= maxFrames) break;
      }

      if (chunkBuf.isNotEmpty) onChunk(chunkBuf.takeBytes());
      return totalFrames;
    } finally {
      if (dec != nullptr) {
        final destroy = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
            isMultistream ? 'opus_multistream_decoder_destroy' : 'opus_decoder_destroy');
        destroy(dec);
      }
      if (mapPtr != nullptr) calloc.free(mapPtr);
      calloc.free(errPtr);
      calloc.free(pktPtr);
      calloc.free(pcmPtr);
    }
  }

  // Источник для колбэков libvorbisfile (в изоляте декодера он один).
  static Uint8List _ovData = Uint8List(0);
  static int _ovPos = 0;

  static int _ovRead(Pointer<Void> ptr, int size, int count, Pointer<Void> source) {
    final want = size * count;
    final n = math.min(want, _ovData.length - _ovPos);
    if (n <= 0 || size == 0) return 0;
    ptr.cast<Uint8>().asTypedList(n).setRange(0, n, _ovData, _ovPos);
    _ovPos += n;
    return n ~/ size;
  }

  static int _ovSeek(Pointer<Void> source, int offset, int whence) {
    final to = switch (whence) {
      0 => offset, // SEEK_SET
      1 => _ovPos + offset, // SEEK_CUR
      2 => _ovData.length + offset, // SEEK_END
      _ => -1,
    };
    if (to < 0 || to > _ovData.length) return -1;
    _ovPos = to;
    return 0;
  }

  static int _ovTell(Pointer<Void> source) => _ovPos;

  static void _vorbisJob(IsolateJob job) {
    final (data, library) = job.input as (TransferableTypedData, String);
    _ovData = data.materialize().asUint8List();
    _ovPos = 0;
    final lib = _open(library) ?? (throw StateError('Cannot load $library'));
    final openCallbacks = lib.lookupFunction<
        Int Function(Pointer<Void>, Pointer<Void>, Pointer<Utf8>, Long, _OvCallbacks),
        int Function(Pointer<Void>, Pointer<Void>, Pointer<Utf8>, int, _OvCallbacks)>('ov_open_callbacks');
    final info = lib.lookupFunction<Pointer<_VorbisInfo> Function(Pointer<Void>, Int),
        Pointer<_VorbisInfo> Function(Pointer<Void>, int)>('ov_info');
    final pcmTotal = lib.lookupFunction<Int64 Function(Pointer<Void>, Int), int Function(Pointer<Void>, int)>('ov_pcm_total');
    final read = lib.lookupFunction<
        Long Function(Pointer<Void>, Pointer<Uint8>, Int, Int, Int, Int, Pointer<Int>),
        int Function(Pointer<Void>, Pointer<Uint8>, int, int, int, int, Pointer<Int>)>('ov_read');
    final clear = lib.lookupFunction<Int Function(Pointer<Void>), int Function(Pointer<Void>)>('ov_clear');

    // OggVorbis_File — около 1 КБ; с запасом.
    final vf = calloc<Uint8>(16384).cast<Void>();
    final callbacks = calloc<_OvCallbacks>();
    callbacks.ref
      ..read = Pointer.fromFunction<Size Function(Pointer<Void>, Size, Size, Pointer<Void>)>(_ovRead, 0)
      ..seek = Pointer.fromFunction<Int Function(Pointer<Void>, Int64, Int)>(_ovSeek, -1)
      ..close = nullptr
      ..tell = Pointer.fromFunction<Long Function(Pointer<Void>)>(_ovTell, -1);
    const chunk = 1 << 14;
    final buffer = calloc<Uint8>(chunk);
    final section = calloc<Int>();
    var opened = false;
    late final Uint8List wav;
    try {
      // Источник — не NULL: с NULL libvorbisfile ничего не читает (_get_data).
      final rc = openCallbacks(buffer.cast(), vf, nullptr, 0, callbacks.ref);
      if (rc < 0) throw FormatException('libvorbisfile cannot open this file ($rc)');
      opened = true;
      final vi = info(vf, -1);
      if (vi == nullptr) throw const FormatException('libvorbisfile: no stream info');
      final channels = vi.ref.channels, rate = vi.ref.rate;
      if (channels < 1 || channels > 8 || rate <= 0) throw const FormatException('libvorbisfile: bad stream info');
      final total = pcmTotal(vf, -1);
      final out = BytesBuilder(copy: true);
      var frames = 0;
      var holes = 0;
      while (true) {
        if (job.isCancelled) throw const RenderCancelled();
        final n = read(vf, buffer, chunk, 0, 2, 1, section); // little-endian, 16 бит, со знаком
        if (n == 0) break;
        if (n == -128 /* OV_HOLE */) {
          if (++holes > 64) break;
          continue;
        }
        if (n < 0) throw FormatException('libvorbisfile read error ($n)');
        out.add(buffer.asTypedList(n));
        frames += n ~/ (2 * channels);
        if (total > 0) job.progress(math.min(1, frames / total));
        if (frames > _maxSeconds * rate) break;
      }
      if (frames == 0) throw const FormatException('libvorbisfile: no audio frames decoded');
      final pcm = out.takeBytes();
      wav = MidiRenderer.wav(pcm.buffer.asInt16List(pcm.offsetInBytes, pcm.length ~/ 2), rate, channels);
    } finally {
      if (opened) clear(vf);
      calloc.free(buffer);
      calloc.free(section);
      calloc.free(callbacks);
      calloc.free(vf);
      _ovData = Uint8List(0);
    }
    job.done(TransferableTypedData.fromList([wav]));
  }

  /// Трекерный модуль через libopenmpt: один проход песни, петля — с начала.
  static int _decodeOpenmpt(
    DynamicLibrary lib,
    Uint8List bytes, {
    required void Function(int rate, int channels, int estFrames, int loopMs) onHeader,
    required void Function(Uint8List pcm) onChunk,
    void Function(double)? onProgress,
    bool Function()? isCancelled,
  }) {
    final setRepeat =
        lib.lookupFunction<Int32 Function(Pointer<Void>, Int32), int Function(Pointer<Void>, int)>('openmpt_module_set_repeat_count');
    final duration =
        lib.lookupFunction<Double Function(Pointer<Void>), double Function(Pointer<Void>)>('openmpt_module_get_duration_seconds');
    final read = lib.lookupFunction<Size Function(Pointer<Void>, Int32, Size, Pointer<Int16>),
        int Function(Pointer<Void>, int, int, Pointer<Int16>)>('openmpt_module_read_interleaved_stereo');
    final destroy = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('openmpt_module_destroy');
    // Без сообщений в консоль.
    final silent = lib.providesSymbol('openmpt_log_func_silent') ? lib.lookup<Void>('openmpt_log_func_silent') : nullptr;

    final data = malloc<Uint8>(math.max(1, bytes.length));
    final buf = malloc<Int16>(_chunk * 2);
    Pointer<Void> mod = nullptr;
    try {
      data.asTypedList(bytes.length).setAll(0, bytes);
      mod = _openmptCreate(lib, data, bytes.length, silent);
      if (mod == nullptr) throw const FormatException('libopenmpt cannot open this module');
      setRepeat(mod, 0);
      final seconds = duration(mod);
      final total = (math.min(seconds.isFinite && seconds > 0 ? seconds : _maxSeconds, _maxSeconds) * rate).ceil();
      onHeader(rate, 2, total, 0);
      var done = 0;
      while (done < total) {
        if (isCancelled?.call() ?? false) throw const RenderCancelled();
        final n = read(mod, rate, math.min(_chunk, total - done), buf);
        if (n <= 0) break;
        onChunk(Uint8List.fromList(Uint8List.sublistView(buf.cast<Uint8>().asTypedList(n * 4))));
        done += n;
        onProgress?.call(done / total);
      }
      return done;
    } finally {
      if (mod != nullptr) destroy(mod);
      malloc.free(data);
      malloc.free(buf);
    }
  }

  /// Модуль из памяти: новая функция (libopenmpt 0.3+) или старая.
  static Pointer<Void> _openmptCreate(DynamicLibrary lib, Pointer<Uint8> data, int length, Pointer<Void> log) {
    if (lib.providesSymbol('openmpt_module_create_from_memory2')) {
      final create = lib.lookupFunction<
          Pointer<Void> Function(Pointer<Uint8>, Size, Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Void>,
              Pointer<Int32>, Pointer<Pointer<Utf8>>, Pointer<Void>),
          Pointer<Void> Function(Pointer<Uint8>, int, Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Void>,
              Pointer<Int32>, Pointer<Pointer<Utf8>>, Pointer<Void>)>('openmpt_module_create_from_memory2');
      return create(data, length, log, nullptr, nullptr, nullptr, nullptr, nullptr, nullptr);
    }
    final create = lib.lookupFunction<Pointer<Void> Function(Pointer<Uint8>, Size, Pointer<Void>, Pointer<Void>, Pointer<Void>),
        Pointer<Void> Function(Pointer<Uint8>, int, Pointer<Void>, Pointer<Void>, Pointer<Void>)>('openmpt_module_create_from_memory');
    return create(data, length, log, nullptr, nullptr);
  }

  /// Музыка приставок через libgme, дорожка [subtrack]. Если в файле есть петля
  /// (VGM), рендерим вступление и одну петлю и возвращаем её начало (мс);
  /// иначе — длину из тегов или 2.5 минуты, петля с начала.
  static int _decodeGme(
    DynamicLibrary lib,
    Uint8List bytes,
    int subtrack, {
    required void Function(int rate, int channels, int estFrames, int loopMs) onHeader,
    required void Function(Uint8List pcm) onChunk,
    void Function(double)? onProgress,
    bool Function()? isCancelled,
  }) {
    bytes = _gunzip(bytes);
    final open = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Uint8>, Long, Pointer<Pointer<Void>>, Int32),
        Pointer<Utf8> Function(Pointer<Uint8>, int, Pointer<Pointer<Void>>, int)>('gme_open_data');
    final startTrack =
        lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Int32), Pointer<Utf8> Function(Pointer<Void>, int)>('gme_start_track');
    final play = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Int32, Pointer<Int16>),
        Pointer<Utf8> Function(Pointer<Void>, int, Pointer<Int16>)>('gme_play');
    final ended = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('gme_track_ended');
    final trackInfo = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Pointer<Pointer<Int32>>, Int32),
        Pointer<Utf8> Function(Pointer<Void>, Pointer<Pointer<Int32>>, int)>('gme_track_info');
    final freeInfo = lib.lookupFunction<Void Function(Pointer<Int32>), void Function(Pointer<Int32>)>('gme_free_info');
    final delete = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('gme_delete');
    final ignoreSilence = lib.providesSymbol('gme_ignore_silence')
        ? lib.lookupFunction<Void Function(Pointer<Void>, Int32), void Function(Pointer<Void>, int)>('gme_ignore_silence')
        : null;

    void check(Pointer<Utf8> error) {
      if (error != nullptr) throw FormatException('libgme: ${error.toDartString()}');
    }

    final data = malloc<Uint8>(math.max(1, bytes.length));
    final out = malloc<Pointer<Void>>();
    final info = malloc<Pointer<Int32>>();
    final buf = malloc<Int16>(_chunk * 2);
    out.value = nullptr;
    try {
      data.asTypedList(bytes.length).setAll(0, bytes);
      check(open(data, bytes.length, out, rate));
      final emu = out.value;
      // gme_info_t начинается с length, intro_length, loop_length (мс, -1 — нет).
      var lengthMs = 150000, loopMs = 0;
      if (trackInfo(emu, info, subtrack) == nullptr) {
        final i = info.value;
        final length = i[0], intro = i[1], loopLength = i[2];
        if (intro >= 0 && loopLength > 0) {
          lengthMs = intro + loopLength;
          loopMs = intro;
        } else if (length > 0) {
          lengthMs = length;
        }
        freeInfo(i);
      }
      ignoreSilence?.call(emu, 1);
      check(startTrack(emu, subtrack));
      final total = math.min(lengthMs, _maxSeconds * 1000) * rate ~/ 1000;
      onHeader(rate, 2, total, loopMs);
      var done = 0;
      while (done < total && ended(emu) == 0) {
        if (isCancelled?.call() ?? false) throw const RenderCancelled();
        final n = math.min(_chunk, total - done);
        check(play(emu, n * 2, buf));
        onChunk(Uint8List.fromList(Uint8List.sublistView(buf.cast<Uint8>().asTypedList(n * 4))));
        done += n;
        onProgress?.call(done / total);
      }
      return done;
    } finally {
      if (out.value != nullptr) delete(out.value);
      malloc.free(data);
      malloc.free(out);
      malloc.free(info);
      malloc.free(buf);
    }
  }

  /// VGZ — сжатый gzip VGM; игра тоже сама распаковывает его перед libgme.
  static Uint8List _gunzip(Uint8List b) =>
      b.length > 2 && b[0] == 0x1F && b[1] == 0x8B ? Uint8List.fromList(gzip.decode(b)) : b;

  /// Длительность и теги модуля (libopenmpt) или файла приставки (libgme):
  /// название, автор, игра, число дорожек. [library] — из [find].
  static TrackDetails details(String library, Uint8List bytes, MusicFormat format) {
    final lib = _open(library);
    if (lib == null) return const TrackDetails();
    return format.isTracker ? _openmptDetails(lib, bytes) : _gmeDetails(lib, _gunzip(bytes));
  }

  static TrackDetails _openmptDetails(DynamicLibrary lib, Uint8List bytes) {
    final duration =
        lib.lookupFunction<Double Function(Pointer<Void>), double Function(Pointer<Void>)>('openmpt_module_get_duration_seconds');
    final metadata = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>),
        Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>)>('openmpt_module_get_metadata');
    final freeString = lib.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>('openmpt_free_string');
    final destroy = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('openmpt_module_destroy');
    final silent = lib.providesSymbol('openmpt_log_func_silent') ? lib.lookup<Void>('openmpt_log_func_silent') : nullptr;
    final data = malloc<Uint8>(math.max(1, bytes.length));
    Pointer<Void> mod = nullptr;
    String meta(String key) {
      final k = key.toNativeUtf8();
      try {
        final v = metadata(mod, k);
        if (v == nullptr) return '';
        try {
          return v.toDartString().trim();
        } finally {
          freeString(v);
        }
      } finally {
        malloc.free(k);
      }
    }

    try {
      data.asTypedList(bytes.length).setAll(0, bytes);
      mod = _openmptCreate(lib, data, bytes.length, silent);
      if (mod == nullptr) return const TrackDetails();
      final seconds = duration(mod);
      return TrackDetails(
        durationMs: seconds.isFinite && seconds > 0 ? (seconds * 1000).round() : null,
        title: meta('title'),
        author: meta('artist'),
      );
    } catch (_) {
      return const TrackDetails();
    } finally {
      if (mod != nullptr) destroy(mod);
      malloc.free(data);
    }
  }

  static TrackDetails _gmeDetails(DynamicLibrary lib, Uint8List bytes) {
    final open = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Uint8>, Long, Pointer<Pointer<Void>>, Int32),
        Pointer<Utf8> Function(Pointer<Uint8>, int, Pointer<Pointer<Void>>, int)>('gme_open_data');
    final trackCount = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('gme_track_count');
    final trackInfo = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Void>, Pointer<Pointer<Int32>>, Int32),
        Pointer<Utf8> Function(Pointer<Void>, Pointer<Pointer<Int32>>, int)>('gme_track_info');
    final freeInfo = lib.lookupFunction<Void Function(Pointer<Int32>), void Function(Pointer<Int32>)>('gme_free_info');
    final delete = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('gme_delete');
    final data = malloc<Uint8>(math.max(1, bytes.length));
    final out = malloc<Pointer<Void>>();
    final info = malloc<Pointer<Int32>>();
    out.value = nullptr;
    try {
      data.asTypedList(bytes.length).setAll(0, bytes);
      if (open(data, bytes.length, out, rate) != nullptr) return const TrackDetails();
      final emu = out.value;
      final count = trackCount(emu);
      if (trackInfo(emu, info, 0) != nullptr) return TrackDetails(subtracks: math.max(1, count));
      final i = info.value;
      try {
        // gme_info_t: 16 int (длины и резерв), затем строки system, game, song, author.
        final length = i[0], intro = i[1], loopLength = i[2];
        final strings = Pointer<Pointer<Utf8>>.fromAddress(i.address + 16 * sizeOf<Int32>());
        String str(int n) {
          final v = strings[n];
          return v == nullptr ? '' : v.toDartString().trim();
        }

        return TrackDetails(
          durationMs: length > 0 ? length : (intro >= 0 && loopLength > 0 ? intro + loopLength : null),
          game: str(1),
          title: str(2),
          author: str(3),
          subtracks: math.max(1, count),
        );
      } finally {
        freeInfo(i);
      }
    } catch (_) {
      return const TrackDetails();
    } finally {
      if (out.value != nullptr) delete(out.value);
      malloc.free(data);
      malloc.free(out);
      malloc.free(info);
    }
  }
}

/// ov_callbacks (libvorbisfile): чтение, перемотка, закрытие, позиция.
final class _OvCallbacks extends Struct {
  external Pointer<NativeFunction<Size Function(Pointer<Void>, Size, Size, Pointer<Void>)>> read;
  external Pointer<NativeFunction<Int Function(Pointer<Void>, Int64, Int)>> seek;
  external Pointer<NativeFunction<Int Function(Pointer<Void>)>> close;
  external Pointer<NativeFunction<Long Function(Pointer<Void>)>> tell;
}

/// Начало vorbis_info: version, channels, rate.
final class _VorbisInfo extends Struct {
  @Int()
  external int version;
  @Int()
  external int channels;
  @Long()
  external int rate;
}

