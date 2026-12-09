import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:srb2_autonomi_launcher/services/killable.dart';
import 'package:srb2_autonomi_launcher/services/map_preview.dart';
import 'package:srb2_autonomi_launcher/services/midi_synth.dart';
import 'package:srb2_autonomi_launcher/services/music.dart';
import 'package:srb2_autonomi_launcher/services/music_details.dart';
import 'package:srb2_autonomi_launcher/services/music_player.dart';
import 'package:srb2_autonomi_launcher/services/native_music.dart';

import 'map_preview_test.dart' show buildWad, buildZip;

List<int> _u32le(int v) => [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF];
List<int> _u16le(int v) => [v & 0xFF, (v >> 8) & 0xFF];

void _cooperativeCancelEntry(IsolateJob job) {
  final (startedPath, cleanedPath) = job.input as (String, String);
  try {
    File(startedPath).writeAsStringSync('1');
    while (!job.isCancelled) {
      sleep(const Duration(milliseconds: 5));
    }
    throw const RenderCancelled();
  } finally {
    File(cleanedPath).writeAsStringSync('1');
  }
}

/// Минимальный Ogg: страница с пакетом id Vorbis и страница с комментариями.
Uint8List fakeOgg(Map<String, String> tags, {int rate = 44100, int? granule}) {
  List<int> page(List<int> packet, int seq, [int pos = 0]) {
    final segs = <int>[];
    var left = packet.length;
    while (left >= 255) {
      segs.add(255);
      left -= 255;
    }
    segs.add(left);
    return [...ascii.encode('OggS'), 0, 0, ..._u32le(pos), ..._u32le(0), ...List.filled(4, 0), ..._u32le(seq), ...List.filled(4, 0), segs.length, ...segs, ...packet];
  }

  final id = [1, ...ascii.encode('vorbis'), ..._u32le(0), 2, ..._u32le(rate), ...List.filled(13, 0)];
  final comments = [
    3, ...ascii.encode('vorbis'), ..._u32le(4), ...ascii.encode('test'), ..._u32le(tags.length),
    for (final e in tags.entries) ...[..._u32le(utf8.encode('${e.key}=${e.value}').length), ...utf8.encode('${e.key}=${e.value}')],
    1,
  ];
  return Uint8List.fromList([
    ...page(id, 0),
    ...page(comments, 1),
    if (granule != null) ...page(List.filled(10, 0), 2, granule), // «звук» до позиции granule
  ]);
}

/// MIDI формата 0: темп 120 BPM (500000 мкс), 96 тиков на четверть,
/// нота 60 на четверть, затем нота 64 на четверть.
Uint8List fakeMidi() {
  final track = [
    0, 0xFF, 0x51, 3, 0x07, 0xA1, 0x20, // темп
    0, 0xC0, 0, // программа 0
    0, 0x90, 60, 100,
    96, 0x80, 60, 0,
    0, 0x90, 64, 100,
    96, 0x90, 64, 0, // note on с нулевой скоростью = note off
    0, 0xFF, 0x2F, 0,
  ];
  return Uint8List.fromList([
    ...ascii.encode('MThd'), 0, 0, 0, 6, 0, 0, 0, 1, 0, 96, //
    ...ascii.encode('MTrk'), ..._u32le(track.length).reversed, ...track,
  ]);
}

/// Минимальный SoundFont: один пресет (0:0) → один инструмент → один
/// сэмпл (меандр 441 Гц, петля по всему сэмплу). [unused] — ещё один сэмпл
/// такой длины, на который не ссылается ни один инструмент.
Uint8List fakeSf2({int unused = 0}) {
  List<int> chunk(String id, List<int> data) => [...ascii.encode(id), ..._u32le(data.length), ...data, if (data.length.isOdd) 0];
  List<int> list(String type, List<int> body) => chunk('LIST', [...ascii.encode(type), ...body]);
  List<int> name(String s) => [...ascii.encode(s), ...List.filled(20 - s.length, 0)];
  List<int> gen(int op, int amount) => [..._u16le(op), ..._u16le(amount & 0xFFFF)];

  const n = 1000; // 10 периодов по 100 сэмплов при 44100 Гц
  final smpl = <int>[
    for (var i = 0; i < n; i++) ..._u16le((10000 * (i % 100 < 50 ? 1 : -1)) & 0xFFFF),
    ...List.filled(46 * 2, 0),
    if (unused > 0) ...[for (var i = 0; i < unused; i++) ..._u16le(i & 0x7FFF), ...List.filled(46 * 2, 0)],
  ];
  final phdr = [
    ...name('Test'), ..._u16le(0), ..._u16le(0), ..._u16le(0), ...List.filled(12, 0),
    ...name('EOP'), ..._u16le(0), ..._u16le(0), ..._u16le(1), ...List.filled(12, 0),
  ];
  final pbag = [..._u16le(0), ..._u16le(0), ..._u16le(1), ..._u16le(0)];
  final pgen = [...gen(41, 0), ...gen(0, 0)];
  final inst = [...name('Square'), ..._u16le(0), ...name('EOI'), ..._u16le(1)];
  final ibag = [..._u16le(0), ..._u16le(0), ..._u16le(2), ..._u16le(0)];
  final igen = [...gen(54, 1), ...gen(53, 0), ...gen(0, 0)];
  final shdr = [
    ...name('sq'), ..._u32le(0), ..._u32le(n), ..._u32le(0), ..._u32le(n), ..._u32le(44100), 69, 0, ..._u16le(0), ..._u16le(1),
    if (unused > 0) ...[
      ...name('big'), ..._u32le(n + 46), ..._u32le(n + 46 + unused), ..._u32le(n + 46), ..._u32le(n + 46 + unused),
      ..._u32le(44100), 60, 0, ..._u16le(0), ..._u16le(1),
    ],
    ...name('EOS'), ...List.filled(26, 0),
  ];
  final body = [
    ...ascii.encode('sfbk'),
    ...list('INFO', chunk('ifil', [2, 0, 1, 0])),
    ...list('sdta', chunk('smpl', smpl)),
    ...list('pdta', [
      ...chunk('phdr', phdr), ...chunk('pbag', pbag), ...chunk('pmod', List.filled(10, 0)), ...chunk('pgen', pgen),
      ...chunk('inst', inst), ...chunk('ibag', ibag), ...chunk('imod', List.filled(10, 0)), ...chunk('igen', igen),
      ...chunk('shdr', shdr),
    ]),
  ];
  return Uint8List.fromList(chunk('RIFF', body));
}

double _rms(Int16List pcm, int from, int to) {
  var sum = 0.0;
  for (var i = from; i < to; i++) {
    sum += pcm[i] * pcm[i].toDouble();
  }
  return (sum / (to - from)).abs();
}

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('music_'));
  tearDown(() => dir.delete(recursive: true));

  test('MUSICDEF of SRB2 2.2', () {
    final defs = MusicScanner.parseMusicDef(File('test/fixtures/musicdef.txt').readAsStringSync());
    expect(defs['GFZ1']!.title, 'Greenflower 1');
    expect(defs['GFZ1']!.authors, startsWith('clairebun, Shane Strife'));
    expect(defs['_TITLE']!.title, 'Titlescreen');
    expect(defs.values.any((d) => d.altTitle == 'Castle Eggman 1'), isTrue);
    expect(defs.length, greaterThan(60));
    // Несколько имён и приставка O_.
    final multi = MusicScanner.parseMusicDef('Lump O_AAA,BBB\nTitle = Two_Names\n');
    expect(multi.keys, ['AAA', 'BBB']);
  });

  test('WAD: O_/D_ lumps and M_START..M_END, PK3: Music/ with subfolders, MUSICDEF titles', () async {
    final wad = p.join(dir.path, 'music.wad');
    await File(wad).writeAsBytes(buildWad([
      ('MUSICDEF', ascii.encode('Lump GFZ1\nTitle = Greenflower_1\nAuthors = clairebun\n')),
      ('O_GFZ1', fakeOgg({})),
      ('D_BOSS', fakeMidi()),
      ('M_START', []),
      ('INTRO', fakeOgg({})),
      ('JUNK', ascii.encode('not music')), // нераспознанное — не показываем
      ('M_END', []),
      ('PLAYPAL', List.filled(768, 0)),
    ]));
    final pk3 = p.join(dir.path, 'pack.pk3');
    await File(pk3).writeAsBytes(buildZip([
      ('Music/Zone1/O_THZ1.ogg', fakeOgg({'LOOPMS': '1500'})),
      ('Music/D_FUN.mid', fakeMidi()),
      ('Sounds/DSJUMP.ogg', fakeOgg({})), // не музыка
      ('Textures/AltDashPad/D_0_MN1.lmp', ascii.encode('Doom patch texture data')), // текстура с D_, не музыка
    ]));
    final tracks = MusicScanner.scan([wad, pk3]);
    expect(tracks.map((t) => t.lump), ['GFZ1', 'BOSS', 'INTRO', 'THZ1', 'FUN']);
    expect(tracks.first.title, 'Greenflower 1');
    expect(tracks.first.format, MusicFormat.ogg); // lump без расширения — по первым байтам
    expect(tracks.first.authors, 'clairebun');
    expect(tracks[1].format, MusicFormat.midi);
    expect(tracks[3].format, MusicFormat.ogg);

    final data = MusicScanner.load(tracks[3]);
    expect(data.format, MusicFormat.ogg);
    expect(data.loopStart, const Duration(milliseconds: 1500));
    expect(MusicScanner.load(tracks[1]).format, MusicFormat.midi);
  });

  test('head of a deflated zip entry without reading all of it', () {
    // Несжимаемые данные: сжатая запись больше, чем читается для заголовка.
    var x = 12345;
    final big = Uint8List.fromList([
      ...ascii.encode('OggS'),
      for (var i = 0; i < 200000; i++) (x = (x * 1103515245 + 12345) & 0x7FFFFFFF) >> 16 & 0xFF,
    ]);
    final pk3 = p.join(dir.path, 'big.pk3');
    File(pk3).writeAsBytesSync(buildZip([('Music/O_BIG', big), ('Music/O_SMALL', fakeOgg({}))]));
    final a = AddonArchive.open(pk3)!;
    try {
      expect(a.entries.first.compressedSize, greaterThan(2048 * 16 + 1024));
      expect(a.readHead(a.entries.first, 2048), big.sublist(0, 2048));
      expect(a.readHead(a.entries.last, 2048), fakeOgg({}));
    } finally {
      a.close();
    }
    final tracks = MusicScanner.scan([pk3]);
    expect(tracks.map((t) => t.format), [MusicFormat.ogg, MusicFormat.ogg]);
  });

  test('player list: search, hidden formats, A-Z sort by file groups', () {
    MusicTrack t(String file, String lump, {String title = '', MusicFormat f = MusicFormat.ogg}) =>
        MusicTrack(file: file, entry: lump, lump: lump, title: title, format: f);
    final tracks = [
      t('/g/zones.pk3', 'THZ2', title: 'Techno Hill 2'),
      t('/g/zones.pk3', 'GFZ10', title: 'Greenflower 10'),
      t('/g/zones.pk3', 'GFZ2', title: 'Greenflower 2'),
      t('/a/Addon.wad', 'BOSS', f: MusicFormat.midi),
      t('/a/Addon.wad', 'ACT1', title: 'Zeta'),
    ];
    List<String> lumps(List<MusicTrack> l) => [for (final x in l) x.lump];
    expect(lumps(arrangeTracks(tracks)), ['THZ2', 'GFZ10', 'GFZ2', 'BOSS', 'ACT1']);
    expect(lumps(arrangeTracks(tracks, sort: MusicSort.title)), ['BOSS', 'ACT1', 'GFZ2', 'GFZ10', 'THZ2']);
    expect(lumps(arrangeTracks(tracks, sort: MusicSort.lump)), ['ACT1', 'BOSS', 'GFZ2', 'GFZ10', 'THZ2']);
    expect(lumps(arrangeTracks(tracks, hidden: {MusicFormat.midi})), ['THZ2', 'GFZ10', 'GFZ2', 'ACT1']);
    expect(lumps(arrangeTracks(tracks, query: 'greenflower')), ['GFZ10', 'GFZ2']);
    expect(lumps(arrangeTracks(tracks, query: 'addon')), ['BOSS', 'ACT1']);
    expect(naturalCompare('Act 2', 'act 10'), lessThan(0));

    // Разделы (игра, категория) — в порядке появления, и при сортировке тоже.
    final mixed = [
      t('/srb2/zones.pk3', 'GFZ1').withSource('srb2', MusicCategory.game),
      t('/srb2/DOWNLOAD/b.pk3', 'B').withSource('srb2', MusicCategory.addons),
      t('/srb2/DOWNLOAD/a.pk3', 'A').withSource('srb2', MusicCategory.addons),
      t('/kart/music.kart', 'KART').withSource('srb2kart', MusicCategory.game),
      t('/home/x.ogg', 'X').withSource('', MusicCategory.opened),
    ];
    expect(lumps(arrangeTracks(mixed, sort: MusicSort.title)), ['GFZ1', 'A', 'B', 'KART', 'X']);
    expect(lumps(arrangeTracks(mixed, query: 'srb2kart', gameNames: {'srb2kart': 'SRB2Kart'})), ['KART']);
    expect(mixed[1].section, isNot(mixed[0].section));
    expect(naturalCompare('MAP01', 'MAP1'), 0);
  });

  test('loop points: LOOPMS, LOOPPOINT in samples, COMMENT', () {
    expect(MusicScanner.loopFromTags({'LOOPMS': '30250'}, 44100), const Duration(milliseconds: 30250));
    expect(MusicScanner.loopFromTags({'LOOPPOINT': '1334025'}, 44100), const Duration(microseconds: 30250000));
    expect(MusicScanner.loopFromTags({'COMMENT': 'LOOPPOINT=44100'}, 44100), const Duration(seconds: 1));
    expect(MusicScanner.loopFromTags({}, 44100), isNull);
    expect(MusicScanner.loopPoint(fakeOgg({'LOOPPOINT': '48000'}, rate: 48000), MusicFormat.ogg), const Duration(seconds: 1));
  });

  test('format detection', () {
    Uint8List b(List<int> x) => Uint8List.fromList([...x, ...List.filled(1200, 0)]);
    expect(MusicScanner.detectFormat(fakeOgg({})), MusicFormat.ogg);
    expect(MusicScanner.detectFormat(fakeMidi()), MusicFormat.midi);
    expect(MusicScanner.detectFormat(b(ascii.encode('fLaC'))), MusicFormat.flac);
    expect(MusicScanner.detectFormat(b(ascii.encode('ID3'))), MusicFormat.mp3);
    expect(MusicScanner.detectFormat(b(ascii.encode('Extended Module: x'))), MusicFormat.xm);
    expect(MusicScanner.detectFormat(b(ascii.encode('IMPM'))), MusicFormat.it);
    expect(MusicScanner.detectFormat(b([...List.filled(44, 0), ...ascii.encode('SCRM')])), MusicFormat.s3m);
    expect(MusicScanner.detectFormat(b([...List.filled(1080, 0), ...ascii.encode('M.K.')])), MusicFormat.mod);
    expect(MusicScanner.detectFormat(b(ascii.encode('SNES-SPC700 Sound File'))), MusicFormat.spc);
    expect(MusicScanner.detectFormat(b(ascii.encode('Vgm '))), MusicFormat.vgm);
    expect(MusicScanner.detectFormat(b([0x1F, 0x8B])), MusicFormat.vgz);
    expect(MusicScanner.detectFormat(b(ascii.encode('NESM\x1A'))), MusicFormat.nsf);
    expect(MusicScanner.formatFromExtension('it'), MusicFormat.it);
    expect(MusicScanner.formatFromExtension('vgz'), MusicFormat.vgz);
    expect(MusicFormat.opus.playable && MusicFormat.opus.isRendered, isTrue);
    expect(MusicFormat.ogg.playable, isTrue);
    expect(MusicFormat.xm.playable && MusicFormat.xm.isTracker && !MusicFormat.xm.isGme, isTrue);
    expect(MusicFormat.vgz.isGme && MusicFormat.spc.isGme && MusicFormat.ay.isGme, isTrue);
    expect(MusicFormat.mus.isSynth && MusicFormat.midi.isSynth, isTrue);
    expect(MusicFormat.it.label, 'IT');
    expect(MusicFormat.it.extension, 'wav'); // в движок идёт уже отрисованным
  });

  test('MIDI: tempo, running status, note off by velocity 0', () {
    final m = MidiFile.parse(fakeMidi());
    final notes = m.events.where((e) => e.type == 0x90 || e.type == 0x80).toList();
    expect(notes.map((e) => e.time), [0.0, 0.5, 0.5, 1.0]);
    expect(m.duration, 1.0);
  });

  test('MIDI: SysEx before the tempo and between notes does not shift the track', () {
    // Как в D_S1CNTI: сброс GS в начале дорожки, затем темп 240 BPM.
    const gsReset = [0xF0, 10, 0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7F, 0x00, 0x41, 0xF7];
    final track = [
      0, ...gsReset,
      0, 0xFF, 0x51, 3, 0x03, 0xD0, 0x90, // 250000 мкс на четверть
      0, 0x90, 60, 100,
      96, 0x80, 60, 0,
      0, ...gsReset, // посреди нот
      0, 0x90, 64, 100,
      96, 0x80, 64, 0,
      0, 0xFF, 0x2F, 0,
    ];
    final m = MidiFile.parse(Uint8List.fromList([
      ...ascii.encode('MThd'), 0, 0, 0, 6, 0, 0, 0, 1, 0, 96, //
      ...ascii.encode('MTrk'), ..._u32le(track.length).reversed, ...track,
    ]));
    expect([for (final e in m.events) (e.time, e.status, e.a)],
        [(0.0, 0x90, 60), (0.25, 0x80, 60), (0.25, 0x90, 64), (0.5, 0x80, 64)]);
  });

  test('old scan cache: MIDI and MUS durations are read again, others kept', () {
    final info = MusicFileInfo(
      tracks: const [('D_A', 'D_A', MusicFormat.midi), ('O_B', 'O_B', MusicFormat.ogg), ('D_C', 'D_C', MusicFormat.mus)],
      details: {
        'D_A': const TrackDetails(durationMs: 7385000),
        'O_B': const TrackDetails(durationMs: 60000),
        'D_C': const TrackDetails(durationMs: 1000),
      },
    );
    MusicPlayer.dropSynthDetails(info);
    expect(info.details.keys, ['O_B']);
  });

  test('Doom MUS converts to MIDI events', () {
    final mus = Uint8List.fromList([
      ...ascii.encode('MUS'), 0x1A, ..._u16le(10), ..._u16le(16), ..._u16le(1), ..._u16le(0), ..._u16le(0), ..._u16le(0),
      0x1F, 36, // ударные (канал 15 → 10-й канал MIDI), громкость по умолчанию
      0x90, 0x80 | 60, 110, 70, // нота с громкостью, потом пауза 70 тиков (0.5 с)
      0x80, 60, 70, // отпустить, пауза
      0x60, // конец партитуры
    ]);
    expect(MusicScanner.detectFormat(mus), MusicFormat.mus);
    final m = MidiFile.parse(mus);
    expect([for (final e in m.events) (e.time, e.status, e.a, e.b)], [
      (0.0, 0x99, 36, 100),
      (0.0, 0x90, 60, 110),
      (0.5, 0x80, 60, 0),
    ]);
    expect(m.duration, 1.0);
    expect(_rms(MidiRenderer.render(m, null), 0, 44100), greaterThan(1000));
  });

  test('MIDI renders with the built-in synth and with a SoundFont', () {
    final simple = MidiRenderer.render(MidiFile.parse(fakeMidi()), null);
    expect(simple.length, greaterThan(44100 * 2 * 2)); // 1 с + хвост, стерео
    expect(_rms(simple, 0, 44100), greaterThan(1000)); // звучит
    expect(_rms(simple, simple.length - 2000, simple.length), lessThan(10)); // затихло

    final font = SoundFont.parse(fakeSf2());
    final sf = MidiRenderer.render(MidiFile.parse(fakeMidi()), font);
    expect(_rms(sf, 0, 44100), greaterThan(1000));

    final wav = MidiRenderer.wav(simple, 44100, 2);
    expect(ascii.decode(wav.sublist(0, 4)), 'RIFF');
    expect(MusicScanner.detectFormat(wav), MusicFormat.wav);
  });

  test('SoundFont from a file reads only the samples that sound', () async {
    final path = p.join(dir.path, 'big.sf2');
    await File(path).writeAsBytes(fakeSf2(unused: 300000));
    final font = SoundFont.load(path);
    try {
      expect(font.loadedSamples, 0);
      final pcm = MidiRenderer.render(MidiFile.parse(fakeMidi()), font);
      expect(_rms(pcm, 0, 44100), greaterThan(1000));
      expect(font.loadedSamples, 1001); // сэмпл и нулевой разделитель после него
      // Тот же звук, что из байтов в памяти.
      expect(pcm, MidiRenderer.render(MidiFile.parse(fakeMidi()), SoundFont.parse(fakeSf2())));
    } finally {
      font.close();
    }

    // В отдельном изоляте — с прогрессом, результат тот же.
    final progress = <double>[];
    final wav = await MidiRenderer.renderToWavInBackground(fakeMidi(), path, onProgress: progress.add);
    expect(progress, isNotEmpty);
    expect(progress.every((x) => x >= 0 && x < 1), isTrue);
    final again = SoundFont.load(path);
    try {
      expect(wav, MidiRenderer.renderToWav(fakeMidi(), again));
    } finally {
      again.close();
    }
    // Потоковый рендер SoundFont MIDI (MUS/MID) отдаёт заголовок и те же PCM-байты по частям.
    final sfStream = await NativeMusic.startStream(fakeMidi(), MusicFormat.midi, path);
    expect(sfStream.sampleRate, MidiRenderer.sampleRate);
    expect(sfStream.channels, 2);
    expect(sfStream.loopMs, 0);
    final sfPcm = BytesBuilder(copy: false);
    var sfChunks = 0;
    await for (final c in sfStream.chunks) {
      sfChunks++;
      sfPcm.add(c);
    }
    expect(sfChunks, greaterThan(1));
    expect(await sfStream.totalFrames, sfPcm.length ~/ 4);
    expect(sfPcm.toBytes(), Uint8List.sublistView(wav, 44));

    // Потоковый рендер со встроенным синтезатором (sf2 == null) и MUS.
    final simpleWav = MidiRenderer.renderToWav(fakeMidi(), null);
    final simpleStream = await NativeMusic.startStream(fakeMidi(), MusicFormat.mus, null);
    final simplePcm = BytesBuilder(copy: false);
    await for (final c in simpleStream.chunks) {
      simplePcm.add(c);
    }
    expect(simplePcm.toBytes(), Uint8List.sublistView(simpleWav, 44));

    // Отсутствующий SoundFont даёт ошибку без зависания потока.
    await expectLater(
      NativeMusic.startStream(fakeMidi(), MusicFormat.midi, p.join(dir.path, 'missing.sf2')),
      throwsA(anything),
    );

    // Не SoundFont — понятная ошибка, а не зависание.
    await expectLater(
      MidiRenderer.renderToWavInBackground(fakeMidi(), p.join(dir.path, 'missing.sf2')),
      throwsA(anything),
    );
  });

  test('MUSICDEF of the game does not rename an addon track; levels of a track', () {
    final game = p.join(dir.path, 'srb2.pk3');
    File(game).writeAsBytesSync(buildZip([
      ('MUSICDEF', ascii.encode('Lump _TITLE\nTitle = Titlescreen\nAuthors = Vanilla\n\nLump GFZ1\nTitle = Greenflower_1\n')),
      ('Music/O__TITLE.ogg', fakeOgg({})),
      ('Music/O_GFZ1.ogg', fakeOgg({})),
      ('SOC/levels.soc', ascii.encode('Level 1\nLevelname = Greenflower Zone\nAct = 1\nMusic = O_GFZ1\n\n'
          'Level 2\nLevelname = Greenflower Zone\nAct = 2\nMusic = GFZ2\n')),
    ]));
    final addon = p.join(dir.path, 'addon.wad');
    File(addon).writeAsBytesSync(buildWad([
      ('O__TITLE', fakeOgg({})), // замена без своего MUSICDEF
      ('O_GFZ1', fakeOgg({})),
      ('O_MYSONG', fakeOgg({})),
      ('MAINCFG', ascii.encode('Level 2\nMusic = MYSONG\n')),
    ]));
    final sources = [
      MusicSource(game, 'srb2', MusicCategory.game),
      MusicSource(addon, 'srb2', MusicCategory.addons),
    ];
    final infos = {for (final s in sources) s.path: MusicScanner.scanFile(s.path)};
    final tracks = MusicLibrary.compose(sources, infos);
    MusicTrack find(String file, String lump) => tracks.firstWhere((t) => t.file == file && t.lump == lump);
    expect(find(game, '_TITLE').title, 'Titlescreen');
    expect(find(game, '_TITLE').authors, 'Vanilla');
    expect(find(addon, '_TITLE').title, ''); // не «Titlescreen» из файлов игры
    expect(find(addon, '_TITLE').displayAuthors, '');
    expect(find(addon, 'GFZ1').category, MusicCategory.addons);

    List<(String, String, bool)> levels(MusicTrack t) =>
        [for (final l in MusicLibrary.levelsOf(t, sources, infos)) (l.map, l.title, l.fromTrackFile)];
    expect(levels(find(game, 'GFZ1')), [('MAP01', 'Greenflower Zone 1', false)]);
    expect(levels(find(addon, 'GFZ1')), [('MAP01', 'Greenflower Zone 1', false)]); // заменяет музыку уровня игры
    expect(levels(find(addon, 'MYSONG')), [('MAP02', 'Greenflower Zone 2', true)]); // аддон сменил музыку MAP02
    expect(levels(find(game, '_TITLE')), isEmpty);

    // Сведения о файле переживают сохранение в кэш.
    final again = MusicFileInfo.fromJson(jsonDecode(jsonEncode(infos[game]!.toJson())) as Map<String, Object?>);
    expect(again.tracks, infos[game]!.tracks);
    expect(again.defs['_TITLE']!.authors, 'Vanilla');
    expect(again.levelMusic['MAP01'], ['GFZ1']);
    expect(again.levelTitles['MAP02'], 'Greenflower Zone 2');
    final withDetails = MusicFileInfo(details: {'#0': const TrackDetails(durationMs: 1234, title: 'T', subtracks: 3)});
    final d = MusicFileInfo.fromJson(jsonDecode(jsonEncode(withDetails.toJson())) as Map<String, Object?>).details['#0']!;
    expect((d.durationMs, d.title, d.subtracks), (1234, 'T', 3));
  });

  test('an unreadable MUSICDEF does not hide the tracks of the file', () {
    // MUSICDEF «сжат» неизвестным методом (12 — bzip2): прочитать его нельзя.
    final zip = buildZip([('MUSICDEF', ascii.encode('Lump GFZ1\nTitle = X\n')), ('Music/O_GFZ1.ogg', fakeOgg({}))]);
    final central = zip.length - 22 - (46 + 8) - (46 + 16);
    ByteData.sublistView(zip).setUint16(central + 10, 12, Endian.little); // метод в центральном каталоге
    final path = p.join(dir.path, 'music.pk3');
    File(path).writeAsBytesSync(zip);
    final tracks = MusicScanner.scan([path]);
    expect(tracks.map((t) => t.lump), ['GFZ1']);
    expect(tracks.single.title, ''); // названия нет, но трек есть
  });

  test('duplicates are looked for within one game only', () {
    final song = fakeOgg({'TITLE': 'Same'});
    final modern = p.join(dir.path, 'music.pk3');
    File(modern).writeAsBytesSync(buildZip([('Music/O_MAP01M.ogg', song)]));
    final legacy = p.join(dir.path, 'music.dta');
    File(legacy).writeAsBytesSync(buildWad([('O_MAP01M', song), ('O_COPY', song)]));
    final sources = [
      MusicSource(modern, 'srb2', MusicCategory.game),
      MusicSource(legacy, 'srb2legacy', MusicCategory.game),
    ];
    final tracks = MusicLibrary.compose(sources, {for (final s in sources) s.path: MusicScanner.scanFile(s.path)});
    // Копия в другой игре видна, копия в той же игре — скрыта.
    expect([for (final t in arrangeTracks(tracks, hideDuplicates: true)) (p.basename(t.file), t.lump)],
        [('music.pk3', 'MAP01M'), ('music.dta', 'MAP01M')]);
  });

  test('duplicates: the same music in several files is shown once', () {
    final song = fakeOgg({'TITLE': 'Same'});
    final v1 = p.join(dir.path, 'Pack-v1.pk3');
    File(v1).writeAsBytesSync(buildZip([('Music/O_SONG.ogg', song), ('Music/O_OLD.ogg', fakeOgg({'TITLE': 'Old'}))]));
    final v2 = p.join(dir.path, 'Pack-v2.pk3');
    File(v2).writeAsBytesSync(buildZip([('Music/O_SONG.ogg', song)]));
    final wad = p.join(dir.path, 'copy.wad');
    File(wad).writeAsBytesSync(buildWad([('O_RENAME', song)]));
    final opened = p.join(dir.path, 'opened.wad');
    File(opened).writeAsBytesSync(buildWad([('O_SONG', song)]));
    final sources = [
      MusicSource(v1, 'srb2', MusicCategory.downloads),
      MusicSource(v2, 'srb2', MusicCategory.downloads),
      MusicSource(wad, 'srb2', MusicCategory.folder),
      MusicSource(opened, '', MusicCategory.opened),
    ];
    final infos = {for (final s in sources) s.path: MusicScanner.scanFile(s.path)};
    final tracks = MusicLibrary.compose(sources, infos);
    MusicTrack find(String file, String lump) => tracks.firstWhere((t) => t.file == file && t.lump == lump);
    // PK3 и WAD — один отпечаток (размер и CRC-32 содержимого).
    expect(find(v1, 'SONG').fingerprint, isNotEmpty);
    expect(find(v2, 'SONG').fingerprint, find(v1, 'SONG').fingerprint);
    expect(find(wad, 'RENAME').fingerprint, find(v1, 'SONG').fingerprint);
    expect(find(v1, 'OLD').fingerprint, isNot(find(v1, 'SONG').fingerprint));

    List<(String, String)> shown(List<MusicTrack> list) => [for (final t in list) (p.basename(t.file), t.lump)];
    // Остаётся более новая версия (v2), копии в других разделах скрыты; открытые вручную — нет.
    expect(shown(arrangeTracks(tracks, hideDuplicates: true)),
        [('Pack-v1.pk3', 'OLD'), ('Pack-v2.pk3', 'SONG'), ('opened.wad', 'SONG')]);
    expect(arrangeTracks(tracks).length, 5);
    // Поиск по имени файла находит и его копию.
    expect(shown(arrangeTracks(tracks, hideDuplicates: true, query: 'v1')), [('Pack-v1.pk3', 'SONG'), ('Pack-v1.pk3', 'OLD')]);
    expect(duplicateTrackKeys(tracks), {find(v1, 'SONG').key, find(wad, 'RENAME').key});
    // Избранное не скрывается и остаётся вместо своих копий.
    expect(duplicateTrackKeys(tracks, keep: {find(v1, 'SONG').key}), {find(v2, 'SONG').key, find(wad, 'RENAME').key});
    expect(duplicateTrackKeys(tracks, keep: {find(v1, 'SONG').key, find(wad, 'RENAME').key}), {find(v2, 'SONG').key});

    final again = MusicFileInfo.fromJson(jsonDecode(jsonEncode(infos[wad]!.toJson())) as Map<String, Object?>);
    expect(again.fingerprints, infos[wad]!.fingerprints);
  });

  test('SOC level music: Music and old MusicSlot', () {
    final info = MapScanner.parseSocInfo('Level 1\nLevelname = A\nMusic = O_GFZ1\n\nLevel 2\nMusicSlot = 5\n\n'
        'Level RR_TEST\nMusic = RRA, RRB\n');
    expect(info.music['MAP01'], ['GFZ1']);
    expect(info.music['MAP02'], ['MAP05M']);
    expect(info.music['RR_TEST'], ['RRA', 'RRB']);

    final more = MapScanner.parseSocInfo('Level 3\nMusic = NONE\n\nLevel RR_TEST\nMusic = RRA\nEncoreMusic = RRAE, RRBE\n');
    expect(more.music['MAP03'], isEmpty); // тишина, а не MAP03M
    expect(more.encoreMusic['RR_TEST'], ['RRAE', 'RRBE']);
  });

  test('level music: MAPxxM by default, Music = NONE, Encore', () {
    final kart = p.join(dir.path, 'pack.pk3');
    File(kart).writeAsBytesSync(buildZip([
      ('Maps/MAPY8.wad', buildWad([('MAPY8', []), ('THINGS', [0])])),
      ('Music/O_MAPY8M.ogg', fakeOgg({})),
      ('Music/O_MAPY8E.ogg', fakeOgg({})),
      ('Music/O_MAPY9M.ogg', fakeOgg({})),
      ('SOC/levels.soc', ascii.encode('Level Y8\nLevelName = Killer Skies\nTypeOfLevel = Race\n\n'
          'Level Y9\nLevelName = Quiet Zone\nMusic = NONE\n')),
    ]));
    final rr = p.join(dir.path, 'rr.pk3');
    File(rr).writeAsBytesSync(buildZip([
      ('Maps/MAP01.wad', buildWad([('MAP01', []), ('THINGS', [0])])),
      ('Music/O_MAP01M.ogg', fakeOgg({})),
      ('Music/O_RRA.ogg', fakeOgg({})),
      ('Music/O_RRAE.ogg', fakeOgg({})),
      ('SOC/levels.soc', ascii.encode('Level RR_TEST\nLevelName = Test Run\nMusic = RRA\nEncoreMusic = RRAE\n')),
    ]));
    final sources = [
      MusicSource(kart, 'srb2kart', MusicCategory.addons),
      MusicSource(rr, 'drrr', MusicCategory.addons),
    ];
    final infos = {for (final s in sources) s.path: MusicScanner.scanFile(s.path)};
    final tracks = MusicLibrary.compose(sources, infos);
    List<(String, String, bool, bool)> levels(String file, String lump) => [
          for (final l in MusicLibrary.levelsOf(tracks.firstWhere((t) => t.file == file && t.lump == lump), sources, infos))
            (l.map, l.title, l.encore, l.byName),
        ];
    expect(levels(kart, 'MAPY8M'), [('MAPY8', 'Killer Skies', false, false)]); // Music не задан — MAPY8M
    expect(levels(kart, 'MAPY8E'), [('MAPY8', 'Killer Skies', true, true)]); // Encore только по имени
    expect(levels(kart, 'MAPY9M'), isEmpty); // Music = NONE
    expect(levels(rr, 'MAP01M'), isEmpty); // у Ring Racers музыки по умолчанию нет
    expect(levels(rr, 'RRA'), [('RR_TEST', 'Test Run', false, false)]);
    expect(levels(rr, 'RRAE'), [('RR_TEST', 'Test Run', true, false)]);

    final again = MusicFileInfo.fromJson(jsonDecode(jsonEncode(infos[rr]!.toJson())) as Map<String, Object?>);
    expect(again.levelEncore['RR_TEST'], ['RRAE']);
  });

  test('durations from headers: WAV, OGG, FLAC, MP3, MIDI', () {
    final wav = MidiRenderer.wav(Int16List(44100 * 2), 44100, 2);
    expect(MusicScanner.durationMs(wav, MusicFormat.wav), 1000);
    expect(MusicScanner.durationMs(fakeOgg({}, granule: 88200), MusicFormat.ogg), 2000);
    expect(MusicScanner.durationMs(fakeOgg({}), MusicFormat.ogg), isNull); // позиции нет

    final flac = Uint8List(42);
    flac.setAll(0, ascii.encode('fLaC'));
    flac.setAll(4, [0x80, 0, 0, 34]); // последний блок, STREAMINFO
    // 44100 Гц (20 бит), 2 канала, 16 бит, 88200 сэмплов.
    flac.setAll(18, [0x0A, 0xC4, 0x42, 0xF0, 0x00, 0x01, 0x58, 0x88]);
    expect(MusicScanner.durationMs(flac, MusicFormat.flac), 2000);

    // MPEG1 Layer III 128 кбит/с, 44100 Гц: 16000 байт — 1 с.
    final mp3 = Uint8List(16000)..setAll(0, [0xFF, 0xFB, 0x90, 0x00]);
    expect(MusicScanner.durationMs(mp3, MusicFormat.mp3), 1000);
    expect(MusicScanner.detectFormat(mp3), MusicFormat.mp3);

    expect(MusicDetails.of(fakeMidi(), MusicFormat.midi)!.durationMs, 1000);
    expect(MusicDetails.of(fakeOgg({}, granule: 44100), MusicFormat.ogg)!.durationMs, 1000);
    expect(MusicDetails.of(Uint8List.fromList(ascii.encode('IMPM')), MusicFormat.it), isNull); // без libopenmpt — потом
  });

  // Рендер библиотеками игры — если они есть в системе (в CI ставятся
  // пакеты libgme0 и libopenmpt0), иначе тест пропускается.
  test('VGM through libgme', () async {
    final lib = NativeMusic.find(NativeLib.gme, const []);
    if (lib == null) {
      markTestSkipped('libgme not found');
      return;
    }
    // VGM 1.50: SN76489, тон на канале 0 одну секунду.
    final data = [0x50, 0x8F, 0x50, 0x06, 0x50, 0x90, 0x61, 0x44, 0xAC, 0x66];
    final head = ByteData(0x40)
      ..setUint32(0x00, 0x206D6756, Endian.little) // 'Vgm '
      ..setUint32(0x04, 0x40 + data.length - 4, Endian.little)
      ..setUint32(0x08, 0x150, Endian.little)
      ..setUint32(0x0C, 3579545, Endian.little)
      ..setUint32(0x18, 44100, Endian.little)
      ..setUint32(0x34, 0x40 - 0x34, Endian.little);
    final vgm = Uint8List.fromList([...head.buffer.asUint8List(), ...data]);
    expect(MusicScanner.detectFormat(vgm), MusicFormat.vgm);
    for (final bytes in [vgm, Uint8List.fromList(gzip.encode(vgm))]) {
      final progress = <double>[];
      final (wav, loop) =
          await NativeMusic.renderInBackground(bytes, MusicFormat.vgm, lib, onProgress: progress.add);
      expect(MusicScanner.detectFormat(wav), MusicFormat.wav);
      expect(loop, isNull); // петли в файле нет
      final pcm = Int16List.sublistView(wav, 44);
      expect(pcm.length, closeTo(44100 * 2, 2048));
      expect(_rms(pcm, 0, pcm.length), greaterThan(1000));
      expect(progress, isNotEmpty);
    }
  });

  test('MOD through libopenmpt', () async {
    final lib = NativeMusic.find(NativeLib.openmpt, const []);
    if (lib == null) {
      markTestSkipped('libopenmpt not found');
      return;
    }
    // ProTracker: 1 сэмпл (меандр, петля), 1 паттерн 64 строки, нота в первой.
    final mod = Uint8List(1084 + 1024 + 64);
    final bd = ByteData.sublistView(mod);
    mod.setAll(0, ascii.encode('test'));
    bd
      ..setUint16(20 + 22, 32) // длина сэмпла в словах (big-endian)
      ..setUint8(20 + 25, 64) // громкость
      ..setUint16(20 + 28, 32); // длина петли в словах
    mod[950] = 1; // длина песни
    mod[951] = 127;
    mod.setAll(1080, ascii.encode('M.K.'));
    mod.setAll(1084, [0x01, 0xAC, 0x10, 0x00]); // сэмпл 1, период 428 (C-2)
    for (var i = 0; i < 64; i++) {
      mod[1084 + 1024 + i] = i < 32 ? 100 : 156; // ±100 (signed 8 бит)
    }
    expect(MusicScanner.detectFormat(mod), MusicFormat.mod);
    final (wav, loop) = await NativeMusic.renderInBackground(mod, MusicFormat.mod, lib);
    expect(loop, isNull);
    final pcm = Int16List.sublistView(wav, 44);
    // 64 строки × 6 тиков при 125 BPM = 7.68 с.
    expect(pcm.length / 2 / 44100, closeTo(7.68, 0.2));
    expect(_rms(pcm, 0, 44100), greaterThan(1000));
  });

  test('export names and extensions', () {
    const t = MusicTrack(file: '/a/addon.pk3', entry: 'Music/O_GFZ1.ogg', lump: 'GFZ1', title: 'Greenflower: 1?');
    expect(MusicPlayer.exportFileName(t), 'GFZ1 - Greenflower_ 1_');
    expect(MusicPlayer.exportFileName(const MusicTrack(file: 'x', entry: '#1', lump: 'BOSS')), 'BOSS');
    expect(MusicPlayer.exportExtension(MusicFormat.midi, Uint8List(0)), 'mid');
    expect(MusicPlayer.exportExtension(MusicFormat.it, Uint8List(0)), 'it');
    expect(MusicPlayer.exportExtension(MusicFormat.nsf, Uint8List.fromList(ascii.encode('NSFE...'))), 'nsfe');
  });

  test('MusicPlayer safely stops, shuts down and reports missing audio DLL without crashing', () async {
    final player = MusicPlayer();
    expect(player.spectrum(), isNull);
    player.stopSpectrum();
    await player.stop();
    await player.shutdown();

    final ogg = p.join(dir.path, 'song.ogg');
    File(ogg).writeAsBytesSync(fakeOgg({}));
    const t = MusicTrack(file: 'missing_song', entry: 'song.ogg', lump: 'SONG');
    await player.play(MusicTrack(file: ogg, entry: 'song.ogg', lump: 'SONG'));
    // На тестовом раннере без flutter_soloud_plugin.dll ошибка ловится в player.error, не падая.
    expect(player.error, isNotNull);
    expect(player.loading, isFalse);
    await player.play(t);
    expect(player.error, isNotNull);
    player.dispose();
  });

  test('scanFilesInBackground streams batches across multiple files', () async {
    final files = <String>[];
    for (var i = 0; i < 6; i++) {
      final f = p.join(dir.path, 'track_$i.ogg');
      File(f).writeAsBytesSync(fakeOgg({}, granule: 44100));
      files.add(f);
    }
    // Замыкание с непередаваемым в изолят объектом (как MusicPlayer с UI-слушателями).
    final unsendable = MusicPlayer()..addListener(() {});
    final batched = <String, MusicFileInfo>{};
    var batchCalls = 0;
    final all = await MusicScanner.scanFilesInBackground(
      files,
      onBatch: (b) {
        unsendable.tracks;
        batchCalls++;
        batched.addAll(b);
      },
    );
    expect(all.keys, unorderedEquals(files));
    expect(batched.keys, unorderedEquals(files));
    expect(batchCalls, greaterThan(0));

    // Сквозная проверка MusicPlayer.scan с потоковым обновлением списка.
    await unsendable.scan([for (final f in files) MusicSource(f, '', MusicCategory.opened)]);
    expect(unsendable.tracks.map((t) => t.file), unorderedEquals(files));
    unsendable.dispose();
  });

  test('MusicDetails.read parses deflated FLAC header inside PK3', () {
    final flac = Uint8List(4096);
    flac.setAll(0, ascii.encode('fLaC'));
    flac.setAll(4, [0x80, 0, 0, 34]);
    flac.setAll(18, [0x0A, 0xC4, 0x42, 0xF0, 0x00, 0x01, 0x58, 0x88]);
    final pk3 = p.join(dir.path, 'flac_pack.pk3');
    File(pk3).writeAsBytesSync(buildZip([('music/O_TEST.flac', flac)]));

    final details = MusicDetails.read([(pk3, 'music/O_TEST.flac', MusicFormat.flac)]);
    expect(details[(pk3, 'music/O_TEST.flac')]?.durationMs, 2000);
  });

  test('Opus format metadata, Ogg packet extraction, and libopus decoding', () async {
    expect(MusicFormat.opus.playable, isTrue);
    expect(MusicFormat.opus.isRendered, isTrue);

    Uint8List oggPage(int flags, int granule, int serial, int seq, List<int> segs, List<int> payload) {
      final out = Uint8List(27 + segs.length + payload.length);
      final bd = ByteData.sublistView(out);
      out.setAll(0, ascii.encode('OggS'));
      out[5] = flags;
      bd.setInt64(6, granule, Endian.little);
      bd.setUint32(14, serial, Endian.little);
      bd.setUint32(18, seq, Endian.little);
      out[26] = segs.length;
      out.setRange(27, 27 + segs.length, segs);
      out.setRange(27 + segs.length, out.length, payload);
      return out;
    }

    final head = Uint8List(19);
    head.setAll(0, ascii.encode('OpusHead'));
    head[8] = 1; // version
    head[9] = 2; // channels
    ByteData.sublistView(head).setUint16(10, 312, Endian.little); // pre-skip
    ByteData.sublistView(head).setUint32(12, 48000, Endian.little);
    final tags = Uint8List.fromList([...ascii.encode('OpusTags'), 0, 0, 0, 0, 0, 0, 0, 0]);
    // Двухстраничный аудиопакет (проверка склейки через 255-байтный сегмент) + обычный 20 мс кадр.
    final frame1 = <int>[0xFC, ...List.filled(260, 0)];
    final frame2 = <int>[0xFC, 0xFF, 0xFE];
    final opusBytes = Uint8List.fromList([
      ...oggPage(0x02, 0, 7, 0, [head.length], head),
      ...oggPage(0x00, 0, 7, 1, [tags.length], tags),
      ...oggPage(0x00, -1, 7, 2, [255], frame1.sublist(0, 255)),
      ...oggPage(0x01, 960, 7, 3, [frame1.length - 255, frame2.length], [...frame1.sublist(255), ...frame2]),
      ...oggPage(0x04, 1920, 7, 4, const [], const []),
    ]);

    expect(MusicScanner.detectFormat(opusBytes), MusicFormat.opus);
    expect(MusicScanner.durationMs(opusBytes, MusicFormat.opus), ((1920 - 312) * 1000 / 48000).round());

    final packets = NativeMusic.extractOggPackets(opusBytes);
    expect(packets.length, 4);
    expect(packets[2].data.length, frame1.length);
    expect(packets[3].data, frame2);

    final lib = NativeMusic.findOpus([
      p.join('build', 'windows', 'x64', 'runner', 'Release'),
      p.join('build', 'windows', 'x64', 'runner', 'Debug'),
      p.join('windows', 'flutter', 'ephemeral', '.plugin_symlinks', 'flutter_soloud', 'windows', 'libs'),
    ]);
    if (lib == null) {
      markTestSkipped('libopus not found');
      return;
    }
    final wav = await NativeMusic.decodeOpusInBackground(opusBytes, lib);
    expect(MusicScanner.detectFormat(wav), MusicFormat.wav);
    final wbd = ByteData.sublistView(wav);
    expect(wbd.getUint16(22, Endian.little), 2); // stereo
    expect(wbd.getUint32(24, Endian.little), 48000); // 48 kHz
    // 2 * 960 (20 ms frames) - 312 pre-skip = 1608 stereo frames.
    expect((wav.length - 44) ~/ 4, 1608);

    // Потоковый декод через startStream отдаёт те же PCM-данные порциями.
    final stream = await NativeMusic.startStream(opusBytes, MusicFormat.opus, lib);
    expect(stream.sampleRate, 48000);
    expect(stream.channels, 2);
    expect(stream.loopMs, 0);
    final streamPcm = BytesBuilder(copy: false);
    await for (final chunk in stream.chunks) {
      streamPcm.add(chunk);
    }
    final streamedFrames = await stream.totalFrames;
    expect(streamedFrames, 1608);
    expect(streamPcm.toBytes(), Uint8List.sublistView(wav, 44));

    // Отмена потока startStream (например, при быстром переключении трека) завершает totalFrames без зависания.
    final cancelledStream = await NativeMusic.startStream(opusBytes, MusicFormat.opus, lib);
    cancelledStream.cancel();
    await expectLater(cancelledStream.totalFrames, throwsA(isA<Object>()));
  });

  test('malformed MIDI and truncated OGG/WAV headers fail cleanly without hang or RangeError', () async {
    final baseMid = fakeMidi();
    // 1) division == 0.
    final div0 = Uint8List.fromList(baseMid)
      ..[12] = 0
      ..[13] = 0;
    expect(() => MidiFile.parse(div0), throwsFormatException);

    // 2) Завершающий 0xFF в конце MTrk без байта типа мета-события.
    final eofFf = Uint8List.fromList([
      ...baseMid.sublist(0, 18),
      0, 0, 0, 2, // length = 2
      0x00, 0xFF,
    ]);
    expect(MidiFile.parse(eofFf).events, isEmpty);

    // 3) Переполняющийся VLQ, дающий отрицательный прыжок курсора (бесконечный цикл до фикса).
    final vlqLoop = Uint8List.fromList([
      ...baseMid.sublist(0, 18),
      0, 0, 0, 13,
      0x00, 0xFF, 0x01,
      0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x73,
    ]);
    expect(() => MidiFile.parse(vlqLoop), throwsFormatException);

    // 4) Укороченный OggS (16 байт) и обрезанный Vorbis-заголовок (41 байт) возвращают null без RangeError,
    // а защита от 0-сегментных/битых OGG-страниц не пускает их в stb_vorbis (избегая 0xc0000094 в Soloud_Filehack_fread).
    final shortOgg = Uint8List.fromList(ascii.encode('OggS') + List.filled(12, 0));
    expect(MusicScanner.durationMs(shortOgg, MusicFormat.ogg), isNull);
    expect(MusicPlayer.isSafeOggForStb(shortOgg), isFalse);
    final truncVorbis = Uint8List.fromList([
      ...ascii.encode('OggS'),
      ...List.filled(22, 0),
      1, // 1 segment
      15, // segment size
      1, ...ascii.encode('vorbis'),
      ...List.filled(6, 0), // обрывается посреди sampleRate
    ]);
    expect(MusicScanner.durationMs(truncVorbis, MusicFormat.ogg), isNull);
    expect(MusicPlayer.isSafeOggForStb(truncVorbis), isFalse);

    // OGG со страницей nseg == 0 тоже отклоняется, а целая страница — проходит.
    final zeroSegOgg = Uint8List.fromList([...ascii.encode('OggS'), ...List.filled(23, 0)]);
    expect(MusicPlayer.isSafeOggForStb(zeroSegOgg), isFalse);
    final validOggPage = Uint8List.fromList([...ascii.encode('OggS'), ...List.filled(22, 0), 1, 2, 0xAA, 0xBB]);
    expect(MusicPlayer.isSafeOggForStb(validOggPage), isTrue);

    final vorbisLib = NativeMusic.findVorbisFile([
      p.join('build', 'windows', 'x64', 'runner', 'Release'),
      p.join('build', 'windows', 'x64', 'runner', 'Release', 'lib'),
      p.join('build', 'windows', 'x64', 'runner', 'Debug'),
      p.join('build', 'windows', 'x64', 'runner', 'Debug', 'lib'),
    ]);
    if (vorbisLib != null) {
      await expectLater(NativeMusic.decodeVorbisInBackground(shortOgg, vorbisLib), throwsFormatException);
    }
  });

  test('cooperative cancellation runs finally blocks and unlocks SoundFont on Windows', () async {
    final started = p.join(dir.path, 'started.txt');
    final cleaned = p.join(dir.path, 'cleaned.txt');
    var cancel = false;
    final future = runKillable(
      _cooperativeCancelEntry,
      (started, cleaned),
      cancelled: () => cancel,
    );
    while (!File(started).existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    cancel = true;
    await expectLater(future, throwsA(isA<RenderCancelled>()));
    for (var i = 0; i < 40 && !File(cleaned).existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(File(cleaned).existsSync(), isTrue);

    final sf2Path = p.join(dir.path, 'cancel.sf2');
    await File(sf2Path).writeAsBytes(fakeSf2(unused: 300000));
    final stream = await NativeMusic.startStream(fakeMidi(), MusicFormat.midi, sf2Path);
    stream.cancel();
    await expectLater(stream.totalFrames, throwsA(isA<RenderCancelled>()));
    var deleted = false;
    for (var i = 0; i < 40 && !deleted; i++) {
      try {
        File(sf2Path).deleteSync();
        deleted = true;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }
    expect(deleted, isTrue);
  });

  test('shuffle mixes newly visible tracks after clearing a format filter', () {
    const m1 = MusicTrack(file: 'a.pk3', entry: 'm1', lump: 'M1', format: MusicFormat.midi);
    const m2 = MusicTrack(file: 'a.pk3', entry: 'm2', lump: 'M2', format: MusicFormat.midi);
    const m3 = MusicTrack(file: 'a.pk3', entry: 'm3', lump: 'M3', format: MusicFormat.midi);
    const o1 = MusicTrack(file: 'a.pk3', entry: 'o1', lump: 'O1', format: MusicFormat.ogg);
    const o2 = MusicTrack(file: 'a.pk3', entry: 'o2', lump: 'O2', format: MusicFormat.ogg);
    const o3 = MusicTrack(file: 'a.pk3', entry: 'o3', lump: 'O3', format: MusicFormat.ogg);

    final player = MusicPlayer();
    player.shuffle = true;
    player.tracks = [m1, m2, m3, o1, o2, o3];

    // 1. Сначала включён фильтр только на MIDI: мешок содержит лишь MIDI.
    player.playlist = [m1, m2, m3];
    player.current = m1;
    final secondMidi = player.pickNext()!;
    expect(secondMidi.format, MusicFormat.midi);
    player.current = secondMidi;

    // 2. Сняли фильтр и выбрали OGG-трек: оставшиеся OGG должны попасть в текущий круг.
    player.playlist = [m1, m2, m3, o1, o2, o3];
    player.current = o1;
    final picked = <MusicTrack>[];
    for (var i = 0; i < 3; i++) {
      final t = player.pickNext()!;
      picked.add(t);
      player.current = t;
    }
    expect(picked.where((t) => t.format == MusicFormat.ogg).map((t) => t.key), unorderedEquals([o2.key, o3.key]));

    // 3. В режиме «до конца списка» после опустошения мешка снятие фильтра играет новые треки, а не останавливается.
    final player2 = MusicPlayer()
      ..shuffle = true
      ..repeat = PlayerRepeat.once
      ..playlist = [m1, m2]
      ..current = m1;
    final onlyNext = player2.pickNext(auto: true)!;
    expect(onlyNext.key, m2.key);
    player2.current = onlyNext;

    player2.playlist = [m1, m2, o1, o2];
    final afterUnfilter = player2.pickNext(auto: true);
    expect(afterUnfilter, isNotNull);
    expect(afterUnfilter!.format, MusicFormat.ogg);
    player2.current = afterUnfilter;
    final secondOgg = player2.pickNext(auto: true);
    expect(secondOgg, isNotNull);
    expect(secondOgg!.format, MusicFormat.ogg);
    player2.current = secondOgg;
    expect(player2.pickNext(auto: true), isNull);

    player.dispose();
    player2.dispose();
  });
}
