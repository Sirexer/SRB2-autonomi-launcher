import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:srb2_autonomi_launcher/models/game.dart';
import 'package:srb2_autonomi_launcher/models/launch_config.dart';
import 'package:srb2_autonomi_launcher/models/srb2_server.dart';
import 'package:srb2_autonomi_launcher/services/launch_settings.dart';
import 'package:srb2_autonomi_launcher/services/server_downloads.dart';
import 'package:srb2_autonomi_launcher/services/server_links.dart';
import 'package:srb2_autonomi_launcher/services/servers_store.dart';
import 'package:srb2_autonomi_launcher/services/srb2_query.dart';
import 'package:srb2_autonomi_launcher/ui/first_run_wizard.dart';
import 'package:srb2_autonomi_launcher/ui/link_join_dialog.dart';
import 'package:srb2_autonomi_launcher/ui/link_launch_screen.dart';
import 'package:srb2_autonomi_launcher/ui/settings_dialog.dart';

void main() {
  group('ServerLink parsing', () {
    test('parses game, host, port, IPv6, omitted game, and shorthand forms', () {
      final srb2 = ServerLink.parse('srb2al://join/srb2/127.0.0.1:5029');
      expect(srb2, isNotNull);
      expect(srb2!.gameId, 'srb2');
      expect(srb2.host, '127.0.0.1');
      expect(srb2.port, 5029);
      expect(srb2.address, '127.0.0.1:5029');

      final drrr = ServerLink.parse('SRB2AL://join/DRRR/play.example.com/');
      expect(drrr, isNotNull);
      expect(drrr!.gameId, 'drrr');
      expect(drrr.host, 'play.example.com');
      expect(drrr.port, 5029);

      final v6 = ServerLink.parse('srb2al://join/blankart/[2001:db8::1]:5040');
      expect(v6, isNotNull);
      expect(v6!.gameId, 'blankart');
      expect(v6.host, '2001:db8::1');
      expect(v6.port, 5040);
      expect(v6.address, '[2001:db8::1]:5040');

      final noGame = ServerLink.parse('srb2al://join/192.168.1.10:5030');
      expect(noGame, isNotNull);
      expect(noGame!.gameId, isNull);
      expect(noGame.host, '192.168.1.10');
      expect(noGame.port, 5030);

      final shorthand = ServerLink.parse('"srb2al://srb2kart/example.org:5032?foo=1"');
      expect(shorthand, isNotNull);
      expect(shorthand!.gameId, 'srb2kart');
      expect(shorthand.host, 'example.org');
      expect(shorthand.port, 5032);
    });

    test('rejects invalid links and extracts from CLI args', () {
      expect(ServerLink.parse(''), isNull);
      expect(ServerLink.parse('srb2://127.0.0.1:5029'), isNull);
      expect(ServerLink.parse('srb2al://'), isNull);
      expect(ServerLink.parse('srb2al://join'), isNull);
      expect(ServerLink.parse('srb2al://join/srb2/127.0.0.1:99999'), isNull);
      expect(ServerLink.parse('srb2al://join/bad game/127.0.0.1'), isNull);

      expect(
        ServerLink.extractFromArgs(['--skia', 'srb2al://join/srb2/1.2.3.4:5029']),
        'srb2al://join/srb2/1.2.3.4:5029',
      );
      expect(ServerLink.extractFromArgs(['srb2al://']), isNull);
      expect(ServerLink.extractFromArgs(['srb2al://join']), isNull);
      expect(ServerLink.extractAnyFromArgs(['srb2al://']), 'srb2al://');
      expect(ServerLink.extractAnyFromArgs(['"srb2al://join"']), 'srb2al://join');
      expect(ServerLink.extractAnyFromArgs(['--new-instance']), isNull);
      expect(ServerLink.extractFromArgs(['--new-instance']), isNull);

      expect(ServerLink.buildUrl('drrr', '2001:db8::1', 5030), 'srb2al://join/drrr/[2001:db8::1]:5030');
      expect(parseServerAddress('srb2al://join/drrr/play.example.com:5035'), ('play.example.com', 5035));
    });
  });

  group('ServerLinkRegistry helpers', () {
    test('parseCommandExecutable handles quoted and unquoted commands', () {
      expect(
        ServerLinkRegistry.parseCommandExecutable(r'"C:\Program Files\SRB2AL\srb2al.exe" "%1"'),
        r'C:\Program Files\SRB2AL\srb2al.exe',
      );
      expect(
        ServerLinkRegistry.parseCommandExecutable('/home/user/srb2al %u'),
        '/home/user/srb2al',
      );
      expect(ServerLinkRegistry.parseCommandExecutable(''), isNull);
    });

    test('Linux XDG registration status transitions from notRegistered to registered, otherTarget, and removed', () async {
      final dir = await Directory.systemTemp.createTemp('srb2al_desktop_');
      addTearDown(() => dir.delete(recursive: true));

      final exe1 = p.join(dir.path, 'SRB2AL.AppImage');
      final exe2 = p.join(dir.path, 'Other.AppImage');

      expect(
        ServerLinkRegistry.linuxStatusFor(dataHome: dir.path, executable: exe1).state,
        LinkRegistrationState.notRegistered,
      );

      final ok = await ServerLinkRegistry.linuxRegisterFor(
        dataHome: dir.path,
        executable: exe1,
        runXdgTools: false,
      );
      expect(ok, isTrue);

      final reg = ServerLinkRegistry.linuxStatusFor(dataHome: dir.path, executable: exe1);
      expect(reg.state, LinkRegistrationState.registered);
      expect(reg.registeredPath, exe1);

      final other = ServerLinkRegistry.linuxStatusFor(dataHome: dir.path, executable: exe2);
      expect(other.state, LinkRegistrationState.otherTarget);
      expect(other.registeredPath, exe1);

      await ServerLinkRegistry.linuxUnregisterFor(dataHome: dir.path, runXdgTools: false);
      expect(
        ServerLinkRegistry.linuxStatusFor(dataHome: dir.path, executable: exe1).state,
        LinkRegistrationState.notRegistered,
      );
    });
  });

  group('LinkJoinDialog', () {
    testWidgets('lets user pick build, toggle prompt checkbox, and join', (tester) async {
      final store = ServersStore(Games.srb2);
      addTearDown(store.dispose);

      final launch = LaunchSettings(Games.srb2);
      addTearDown(launch.dispose);
      launch.addExecutable(const LaunchExecutable(id: 'b1', name: 'SRB2 2.2.15', command: 'srb2win.exe'));
      launch.addExecutable(const LaunchExecutable(id: 'b2', name: 'SRB2 Nightly', command: 'srb2_nightly.exe'));

      var askPref = true;
      LinkJoinChoice? result;
      final fakeRes = ServerQueryResult(
        pingMs: 24,
        info: ServerInfo(
          packetVersion: 0,
          application: 'SRB2',
          version: 202,
          subversion: 15,
          players: 2,
          maxPlayers: 16,
          refuseReason: 0,
          gametype: 'Co-op',
          modified: false,
          cheats: false,
          flags: Srb2Protocol.svDedicated,
          levelTimeTics: 350,
          nameSpans: const [Srb2TextSpan('Test Server', 0)],
          name: 'Test Server',
          mapName: 'MAP01',
          mapTitle: 'Greenflower',
          actNum: 1,
          isZone: true,
          httpSource: '',
          files: const [],
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  result = await LinkJoinDialog.show(
                    context,
                    link: const ServerLink(gameId: 'srb2', host: '127.0.0.1', port: 5029),
                    game: Games.srb2,
                    store: store,
                    launch: launch,
                    gameFolder: '/fake/game',
                    repoFiles: const {},
                    askEveryTime: askPref,
                    onAskEveryTimeChanged: (v) => askPref = v,
                    queryServer: (_, _) async => fakeRes,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.text('SRB2 · 127.0.0.1:5029'), findsOneWidget);
      expect(find.text('2/16'), findsOneWidget);
      expect(find.text('24 ms'), findsOneWidget);
      await tester.tap(find.text('Show this dialog every time'));
      await tester.pump();
      expect(askPref, isFalse);

      await tester.tap(find.text('SRB2 2.2.15'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('SRB2 Nightly').last);
      await tester.pumpAndSettle();

      await tester.tap(find.text('Join'));
      await tester.pumpAndSettle();
      expect(result, isNotNull);
      expect(result!.openSettings, isFalse);
      expect(result!.executableId, 'b2');
    });

    testWidgets('shows total missing and downloadable addon sizes', (tester) async {
      final store = ServersStore(Games.srb2);
      addTearDown(store.dispose);

      final launch = LaunchSettings(Games.srb2);
      addTearDown(launch.dispose);
      launch.addExecutable(const LaunchExecutable(id: 'b1', name: 'SRB2 2.2.15', command: 'srb2win.exe'));

      const f1 = ServerFile(
        name: 'map_pack.pk3',
        size: 2 * 1024 * 1024,
        md5: '11111111111111111111111111111111',
        willSend: ServerFileSend.yes,
        isFolder: false,
      );
      const f2 = ServerFile(
        name: 'huge_music.pk3',
        size: 1024 * 1024,
        md5: '22222222222222222222222222222222',
        willSend: ServerFileSend.tooLarge,
        isFolder: false,
      );

      final fakeRes = ServerQueryResult(
        pingMs: 12,
        info: ServerInfo(
          packetVersion: 0,
          application: 'SRB2',
          version: 202,
          subversion: 15,
          players: 1,
          maxPlayers: 8,
          refuseReason: 0,
          gametype: 'Race',
          modified: true,
          cheats: false,
          flags: Srb2Protocol.svDedicated,
          levelTimeTics: 100,
          nameSpans: const [Srb2TextSpan('Addons Server', 0)],
          name: 'Addons Server',
          mapName: 'MAP01',
          mapTitle: 'Greenflower',
          actNum: 1,
          isZone: true,
          httpSource: '',
          files: const [f1, f2],
        ),
      );

      // Without game folder, total size of server addons is shown.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LinkJoinDialog(
              link: const ServerLink(gameId: 'srb2', host: '127.0.0.1', port: 5029),
              game: Games.srb2,
              store: store,
              launch: launch,
              gameFolder: null,
              repoFiles: const {},
              askEveryTime: true,
              onAskEveryTimeChanged: (_) {},
              queryServer: (_, _) async => fakeRes,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Addons: 2 (3.0 MiB)'), findsOneWidget);

      // With game folder (empty directory), both missing and auto-downloadable sizes are shown.
      final tempDir = await tester.runAsync(() => Directory.systemTemp.createTemp('srb2al_join_addons_'));
      addTearDown(() async {
        if (tempDir != null && tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: LinkJoinDialog(
              key: UniqueKey(),
              link: const ServerLink(gameId: 'srb2', host: '127.0.0.1', port: 5029),
              game: Games.srb2,
              store: store,
              launch: launch,
              gameFolder: tempDir!.path,
              repoFiles: const {},
              askEveryTime: true,
              onAskEveryTimeChanged: (_) {},
              queryServer: (_, _) async => fakeRes,
            ),
          ),
        ),
      );
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
        if (find.text('Addons: 2 (3.0 MiB)').evaluate().isEmpty) break;
      }
      await tester.pumpAndSettle();
      expect(
        find.text('2 of 2 server addon(s) are missing (3.0 MiB); 1 can be downloaded automatically (2.0 MiB).'),
        findsOneWidget,
      );
    });
  });

  group('ServerDownloads missing size summary', () {
    test('formats sizes and splits downloadable vs unavailable missing bytes', () {
      expect(ServerDownloads.formatSize(512), '512 B');
      expect(ServerDownloads.formatSize(1536), '1.5 KiB');
      expect(ServerDownloads.formatSize(3 * 1024 * 1024), '3.0 MiB');

      const fYes = ServerFile(
        name: 'a.pk3',
        size: 1024 * 1024,
        md5: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        willSend: ServerFileSend.yes,
        isFolder: false,
      );
      const fNo = ServerFile(
        name: 'b.pk3',
        size: 512 * 1024,
        md5: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        willSend: ServerFileSend.no,
        isFolder: false,
      );
      const info = ServerInfo(
        packetVersion: 0,
        application: 'SRB2',
        version: 202,
        subversion: 15,
        players: 0,
        maxPlayers: 8,
        refuseReason: 0,
        gametype: 'Co-op',
        modified: true,
        cheats: false,
        flags: 0,
        levelTimeTics: 0,
        nameSpans: [],
        name: 'S',
        mapName: '',
        mapTitle: '',
        actNum: 0,
        isZone: false,
        httpSource: '',
        files: [fYes, fNo],
      );

      final s = ServerDownloads.summarizeMissing(info, const [fYes, fNo], const {});
      expect(s.missingBytes, 1536 * 1024);
      expect(s.downloadableCount, 1);
      expect(s.downloadableBytes, 1024 * 1024);
    });
  });

  group('FirstRunWizard server link registration', () {
    Future<FirstRunChoice?> runWizard(WidgetTester tester, LinkRegistrationStatus status, {bool toggleOff = false}) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      FirstRunChoice? choice;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  choice = await FirstRunWizard.show(
                    context,
                    FirstRunWizard(
                      themeKey: 'dark_blue',
                      onThemeChanged: (_) {},
                      folderOf: (_) async => '',
                      executableOf: (_) async => '',
                      player: false,
                      progress: false,
                      saveProtection: false,
                      linkStatus: status,
                    ),
                  );
                },
                child: const Text('Start'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Start'));
      await tester.pumpAndSettle();

      if (status.state == LinkRegistrationState.unsupported) {
        expect(find.text('Register srb2al:// server links'), findsNothing);
      } else {
        expect(find.text('Register srb2al:// server links'), findsOneWidget);
        if (toggleOff) {
          await tester.tap(find.text('Register srb2al:// server links'));
          await tester.pump();
        }
      }

      // Advance: Language -> Games -> Game paths -> Experimental -> Finish
      for (final label in ['Next', 'Next', 'Next', 'Finish']) {
        await tester.tap(find.text(label));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
      }
      return choice;
    }

    testWidgets('defaults ON when not registered and can be toggled off', (tester) async {
      final onChoice = await runWizard(tester, const LinkRegistrationStatus(LinkRegistrationState.notRegistered));
      expect(onChoice?.registerServerLinks, isTrue);

      final offChoice = await runWizard(
        tester,
        const LinkRegistrationStatus(LinkRegistrationState.notRegistered),
        toggleOff: true,
      );
      expect(offChoice?.registerServerLinks, isFalse);
    });

    testWidgets('updates otherTarget when ON and keeps existing when registered or unsupported', (tester) async {
      final otherChoice = await runWizard(
        tester,
        const LinkRegistrationStatus(LinkRegistrationState.otherTarget, r'C:\Old\srb2al.exe'),
      );
      expect(otherChoice?.registerServerLinks, isTrue);

      final regChoice = await runWizard(
        tester,
        const LinkRegistrationStatus(LinkRegistrationState.registered, r'C:\New\srb2al.exe'),
        toggleOff: true,
      );
      expect(regChoice?.registerServerLinks, isFalse);

      final unsupportedChoice = await runWizard(
        tester,
        const LinkRegistrationStatus(LinkRegistrationState.unsupported),
      );
      expect(unsupportedChoice?.registerServerLinks, isFalse);
    });
  });

  group('LinkLaunchScreen compact cold-start mode', () {
    final fakeRes = ServerQueryResult(
      pingMs: 18,
      info: ServerInfo(
        packetVersion: 0,
        application: 'SRB2',
        version: 202,
        subversion: 15,
        players: 4,
        maxPlayers: 16,
        refuseReason: 0,
        gametype: 'Co-op',
        modified: false,
        cheats: false,
        flags: Srb2Protocol.svDedicated,
        levelTimeTics: 120,
        nameSpans: const [Srb2TextSpan('Compact Server', 0)],
        name: 'Compact Server',
        mapName: 'MAP01',
        mapTitle: 'Greenflower',
        actNum: 1,
        isZone: true,
        httpSource: '',
        files: const [],
      ),
    );

    testWidgets('shows embedded confirm view and launches + exits on Join', (tester) async {
      SharedPreferences.setMockInitialValues({
        ServerLink.askPrefKey: true,
        'srb2_folder_path': '/fake/srb2',
      });
      List<String>? launchedArgs;
      var exited = false;

      await tester.pumpWidget(
        MaterialApp(
          home: LinkLaunchScreen(
            initialLink: 'srb2al://join/srb2/127.0.0.1:5029',
            queryServer: (_, _) async => fakeRes,
            onOpenFullLauncher: ({settingsSection}) async {},
            startProcess: (exe, args, folder) async {
              launchedArgs = args;
            },
            exitApp: () async => exited = true,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Compact Server'), findsOneWidget);
      expect(find.text('Open launcher'), findsOneWidget);
      expect(find.text('Show this dialog every time'), findsOneWidget);

      await tester.tap(find.text('Join'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(launchedArgs, isNotNull);
      expect(launchedArgs, containsAllInOrder(['+connect', '127.0.0.1:5029']));
      expect(exited, isTrue);
    });

    testWidgets('connects and exits immediately when confirmation is turned off', (tester) async {
      SharedPreferences.setMockInitialValues({
        ServerLink.askPrefKey: false,
        'srb2_folder_path': '/fake/srb2',
      });
      List<String>? launchedArgs;
      var exited = false;

      await tester.pumpWidget(
        MaterialApp(
          home: LinkLaunchScreen(
            initialLink: 'srb2al://join/srb2/10.0.0.5:5031',
            queryServer: (_, _) async => fakeRes,
            onOpenFullLauncher: ({settingsSection}) async {},
            startProcess: (exe, args, folder) async {
              launchedArgs = args;
            },
            exitApp: () async => exited = true,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Show this dialog every time'), findsNothing);
      expect(launchedArgs, containsAllInOrder(['+connect', '10.0.0.5:5031']));
      expect(exited, isTrue);
    });

    testWidgets('Open launcher and Open Settings expand to full launcher', (tester) async {
      SharedPreferences.setMockInitialValues({ServerLink.askPrefKey: true});
      final calls = <SettingsSection?>[];

      await tester.pumpWidget(
        MaterialApp(
          home: LinkLaunchScreen(
            initialLink: 'srb2al://join/srb2/127.0.0.1:5029',
            queryServer: (_, _) async => fakeRes,
            onOpenFullLauncher: ({settingsSection}) async => calls.add(settingsSection),
            exitApp: () async {},
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.text('Open launcher'));
      await tester.pump();
      await tester.tap(find.text('Open Settings'));
      await tester.pump();

      expect(calls, [null, SettingsSection.game]);
    });

    testWidgets('links still reach the full launcher after switching from compact mode', (tester) async {
      SharedPreferences.setMockInitialValues({ServerLink.askPrefKey: true});
      ServerLinkChannel.resetForTest();
      addTearDown(ServerLinkChannel.resetForTest);
      final received = <String>[];

      await tester.pumpWidget(
        MaterialApp(
          home: _SwapHost(
            compact: (swap) => LinkLaunchScreen(
              initialLink: 'srb2al://join/srb2/127.0.0.1:5029',
              queryServer: (_, _) async => fakeRes,
              onOpenFullLauncher: ({settingsSection}) async => swap(),
              exitApp: () async {},
            ),
            full: () => _LinkListener(onLink: received.add),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.tap(find.text('Open launcher'));
      await tester.pump();
      expect(find.byType(_LinkListener), findsOneWidget);

      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      await messenger.handlePlatformMessage(
        ServerLinkChannel.channelName,
        const StandardMethodCodec().encodeMethodCall(const MethodCall('onLink', 'srb2al://join/srb2/127.0.0.1:5030')),
        (_) {},
      );
      await tester.pump();

      expect(received, ['srb2al://join/srb2/127.0.0.1:5030']);
    });
  });
}

class _SwapHost extends StatefulWidget {
  final Widget Function(VoidCallback swap) compact;
  final Widget Function() full;
  const _SwapHost({required this.compact, required this.full});

  @override
  State<_SwapHost> createState() => _SwapHostState();
}

class _SwapHostState extends State<_SwapHost> {
  bool _full = false;

  @override
  Widget build(BuildContext context) =>
      _full ? widget.full() : widget.compact(() => setState(() => _full = true));
}

class _LinkListener extends StatefulWidget {
  final ValueChanged<String> onLink;
  const _LinkListener({required this.onLink});

  @override
  State<_LinkListener> createState() => _LinkListenerState();
}

class _LinkListenerState extends State<_LinkListener> {
  void _on(String raw) => widget.onLink(raw);

  @override
  void initState() {
    super.initState();
    ServerLinkChannel.addListener(_on);
  }

  @override
  void dispose() {
    ServerLinkChannel.removeListener(_on);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
