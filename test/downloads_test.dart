import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:srb2_autonomi_launcher/services/antd_daemon.dart';
import 'package:srb2_autonomi_launcher/services/downloads.dart';

void main() {
  test('queued downloads are active but do not count in the progress ring', () {
    final center = DownloadCenter.instance;
    center.items.clear();
    final running = center.start('a.pk3', 'Repo — A');
    center.update(running, progress: 0.5);
    final queued = center.start('b.pk3', 'Repo — B', queued: true);

    expect(queued.state, DownloadState.queued);
    expect(queued.active, isTrue);
    expect(center.activeCount, 2);
    expect(center.activeProgress, 0.5);

    center.finish(running, DownloadState.failed);
    expect(center.activeProgress, isNull);
    center.begin(queued);
    expect(queued.state, DownloadState.running);
    expect(center.activeProgress, 0.0);

    center.finish(queued, DownloadState.done);
    expect(center.activeCount, 0);
    center.items.clear();
  });

  test('chunk progress calculates progress and updates item chunks', () {
    final center = DownloadCenter.instance;
    center.items.clear();
    final item = center.start('mod.pk3', 'Repo — Mod');
    center.update(item, progress: 0.0);
    expect(item.progress, 0.0);

    center.update(item, chunksDone: 3, chunksTotal: 10);
    expect(item.chunksDone, 3);
    expect(item.chunksTotal, 10);
    expect(item.progress, closeTo(0.3, 0.001));
    expect(center.activeProgress, closeTo(0.3, 0.001));

    // Subsequent byte progress call does not overwrite chunk progress
    center.update(item, progress: 0.0);
    expect(item.progress, closeTo(0.3, 0.001));

    // Stage update
    center.update(item, stage: 'verifying');
    expect(item.stage, 'verifying');

    // Finish sets progress to 1 and chunksDone to chunksTotal
    center.finish(item, DownloadState.done);
    expect(item.progress, 1.0);
    expect(item.chunksDone, 10);
    expect(item.state, DownloadState.done);
    center.items.clear();
  });

  test('antd downloadFromSources closes partial file and falls back to mirror on stream drop', () async {
    final dir = await Directory.systemTemp.createTemp('antd_fallback_');
    addTearDown(() => dir.delete(recursive: true));

    final badServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => badServer.close(force: true));
    badServer.listen((req) async {
      final socket = await req.response.detachSocket(writeHeaders: false);
      socket.write('HTTP/1.1 200 OK\r\nContent-Length: 10000\r\n\r\npartial');
      await socket.flush();
      socket.destroy();
    });

    const payload = 'antd-binary-ok';
    final sum = sha256.convert(utf8.encode(payload)).toString();
    final goodServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => goodServer.close(force: true));
    goodServer.listen((req) async {
      if (req.uri.path == '/antd.exe') {
        req.response.write(payload);
      } else if (req.uri.path == '/SHA256SUMS') {
        req.response.write('$sum  antd.exe\n');
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });

    final tmp = File(p.join(dir.path, 'antd.exe.part'));
    await AntdDaemon.downloadFromSources(
      tmp,
      sources: [
        'http://127.0.0.1:${badServer.port}',
        'http://127.0.0.1:${goodServer.port}',
      ],
      asset: 'antd.exe',
    );
    expect(await tmp.readAsString(), payload);
  });
}
