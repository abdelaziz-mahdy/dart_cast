import 'dart:typed_data';

import 'package:dart_cast/src/protocols/airplay/airplay_features.dart';
import 'package:dart_cast/src/protocols/airplay/airplay_media_controller.dart';
import 'package:dart_cast/src/protocols/airplay/auth/binary_plist.dart';
import 'package:dart_cast/src/protocols/airplay/auth/hap_session.dart';
import 'package:test/test.dart';

import 'mock_airplay2_server.dart';

/// The TCL "Living room TV": AirPlay 2 (bits 38/48), video V2 (bit 49), no
/// AirPlay 1 video (bit 0). Its receiver answers `/play` with 404 and plays
/// through unified media control instead.
const _tclGoogleTv = AirPlayFeatures(0x000bcf46007f8ad0);

const _url = 'http://192.168.1.10:8080/media/video.mp4';

void main() {
  late MockAirPlay2Server server;
  late HapSession client;
  late AirPlayMediaController controller;

  setUp(() async {
    server = MockAirPlay2Server()..playStatus = 404;
    await server.start();
    client = await server.connectClient();
    controller = AirPlayMediaController(
      session: client,
      features: _tclGoogleTv,
    );
  });

  tearDown(() async {
    await controller.dispose();
    await client.close();
    await server.stop();
  });

  group('unified media control (no /play on the receiver)', () {
    test('plays through the play queue after /play 404s', () async {
      await controller.play(_url);

      expect(server.mediaStreamSetUp, isTrue, reason: 'type-130 SETUP');
      expect(server.queuedUrl, _url);
      expect(server.isPlaying, isTrue);
      expect(server.rate, 1.0);
      expect(server.commands.map((c) => c['type']), [
        'insertPlayQueueItem',
        'setProperty',
        'setProperty',
        'setRate',
      ]);
      final item = server.commands.first['item'] as Map;
      expect(item['mediaType'], 'file');
      expect(item['uuid'], isA<String>());
    });

    test('pause, resume, seek and stop become queue commands', () async {
      await controller.play(_url);
      final uuid = (server.commands.first['item'] as Map)['uuid'];
      server.commands.clear();

      await controller.pause();
      await controller.resume();
      await controller.seek(61.5);
      await controller.stop();

      expect(server.commands.map((c) => c['type']), [
        'setRate',
        'setRate',
        'seek',
        'setRate', // a sender re-sends the rate after a seek
        'stop',
      ]);
      expect(server.commands[0]['rate'], 0.0);
      expect(server.commands[1]['rate'], 1.0);
      // The receiver's web app reads `time` as a CMTime and dereferences
      // `item` unconditionally, so both must be there.
      final seek = server.commands[2];
      expect(seek['time'], {
        'value': 61500,
        'timescale': 1000,
        'flags': 1,
        'epoch': 0,
      });
      expect(seek['item'], {'uuid': uuid});
      expect(seek['SeekID'], isA<int>());
      expect(server.commands[3]['rate'], 1.0);
      expect(server.isPlaying, isFalse);
    });

    test(
      'a receiver that refuses the queue item is a playback error',
      () async {
        // Every /command is a 400, as on the TV when the payload is wrong.
        server.acceptCommands = false;
        await expectLater(controller.play(_url), throwsA(isA<Exception>()));
        expect(server.isPlaying, isFalse);
      },
    );
  });

  group('subtitles', () {
    test('an HLS item with a subtitle selects it after starting', () async {
      await controller.play(
        _url,
        isHls: true,
        subtitle: (name: 'English', language: 'en', index: 0),
      );
      final select = server.commands.last;
      expect(select['type'], 'setProperty');
      expect(select['property'], 'selectedMediaArray');
      expect(select['value'], [
        {
          'MediaSelectionOptionsMediaType': 'sbtl',
          'MediaSelectionOptionsName': 'English',
          'MediaSelectionOptionsExtendedLanguageTag': 'en',
          'MediaSelectionOptionsLanguageCode': 'en',
          'MediaSelectionOptionsPersistentID': 0,
          'MediaSelectionOptionsTaggedMediaCharacteristics': <String>[],
        },
      ]);
      expect(server.isPlaying, isTrue);
    });

    test('no subtitle, no selection', () async {
      await controller.play(_url, isHls: true);
      expect(
        server.commands.where((c) => c['property'] == 'selectedMediaArray'),
        isEmpty,
      );
    });
  });

  group('queue items', () {
    test('HLS goes to the hls.js player field, a file to the platform one', () {
      expect(
        AirPlayMediaController.unifiedQueueItem(
          uuid: 'U',
          url: 'http://h/a.m3u8',
          isHls: true,
        ),
        {'uuid': 'U', 'HLS-Content-Location': 'http://h/a.m3u8'},
      );
      expect(
        AirPlayMediaController.unifiedQueueItem(
          uuid: 'U',
          url: 'http://h/a.mp4',
          isHls: false,
        ),
        {
          'uuid': 'U',
          'mediaType': 'file',
          'Content-Location': 'http://h/a.mp4',
        },
      );
    });

    test('a start position is a CMTime on the item', () {
      final item = AirPlayMediaController.unifiedQueueItem(
        uuid: 'U',
        url: 'http://h/a.mp4',
        isHls: false,
        startPositionSeconds: 90.5,
      );
      expect(item['Start-Position'], {
        'value': 90500,
        'timescale': 1000,
        'flags': 1,
        'epoch': 0,
      });
    });
  });

  group('event channel messages', () {
    test('the inner plist in params.data is what gets published', () {
      final inner = BinaryPlistEncoder.encode({
        'type': 'playbackState',
        'params': {'playbackState': 'playing'},
      });
      final body = BinaryPlistEncoder.encode({
        'params': {'data': inner},
      });
      expect(HapSession.decodeEventMessage(body), {
        'type': 'playbackState',
        'params': {'playbackState': 'playing'},
      });
      expect(HapSession.decodeEventMessage(Uint8List(0)), isNull);
    });

    test('a playbackInfo response is read in seconds from CMTime', () {
      final info = AirPlayMediaController.parseUnifiedPlaybackInfo({
        'kind': 'response',
        'type': 'playbackInfo',
        'messageID': 3,
        'info': {
          'rate': 1.0,
          'playbackState': 'playing',
          'position': {
            'value': 12500,
            'timescale': 1000,
            'flags': 1,
            'epoch': 0,
          },
          'duration': {
            'value': 180000,
            'timescale': 1000,
            'flags': 1,
            'epoch': 0,
          },
        },
      });
      expect(info.position, 12.5);
      expect(info.duration, 180.0);
      expect(info.rate, 1.0);
      expect(info.hasDuration, isTrue);
      expect(info.readyToPlay, isTrue);
    });

    test('plain-number times and an invalid CMTime are handled', () {
      final info = AirPlayMediaController.parseUnifiedPlaybackInfo({
        'info': {
          'rate': 0,
          'playbackState': 'loading',
          'position': 4,
          'duration': {'value': 0, 'timescale': 0, 'flags': 0, 'epoch': 0},
        },
      });
      expect(info.position, 4.0);
      expect(info.duration, 0.0);
      expect(info.hasDuration, isFalse);
      expect(info.readyToPlay, isFalse);
    });
  });
}
