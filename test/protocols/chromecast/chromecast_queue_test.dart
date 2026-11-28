import 'dart:async';
import 'dart:io';

import 'package:dart_cast/src/core/cast_device.dart';
import 'package:dart_cast/src/core/cast_media.dart';
import 'package:dart_cast/src/core/media_proxy.dart';
import 'package:dart_cast/src/protocols/chromecast/cast_media_channel.dart';
import 'package:dart_cast/src/protocols/chromecast/cast_receiver_channel.dart';
import 'package:dart_cast/src/protocols/chromecast/chromecast_session.dart';
import 'package:test/test.dart';

import 'chromecast_session_test.dart' show MockCastV2Channel, MockSentMessage;

const _media = CastMediaChannel.mediaNamespace;

void main() {
  late MockCastV2Channel channel;
  late MediaProxy proxy;
  late ChromecastSession session;

  void inject(String namespace, Map<String, dynamic> payload, {String? from}) {
    channel.injectMessage(
      namespace: namespace,
      sourceId: from ?? 'web-4',
      destinationId: 'sender-0',
      payload: payload,
    );
  }

  Map<String, dynamic> status({
    int requestId = 0,
    String playerState = 'PLAYING',
    int? currentItemId,
    List<Map<String, dynamic>>? items,
    double duration = 180,
  }) => {
    'type': 'MEDIA_STATUS',
    'requestId': requestId,
    'status': [
      {
        'mediaSessionId': 1,
        'playerState': playerState,
        'currentTime': 1.0,
        'media': {'duration': duration},
        if (currentItemId != null) 'currentItemId': currentItemId,
        if (items != null) 'items': items,
      },
    ],
  };

  List<MockSentMessage> sent(String type) => [
    for (final m in channel.sentMessages)
      if (m.namespace == _media && m.payload['type'] == type) m,
  ];

  Future<void> connectAndLoad() async {
    final connecting = session.connect();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    inject(CastReceiverChannel.receiverNamespace, {
      'type': 'RECEIVER_STATUS',
      'requestId': 0,
      'status': {
        'applications': [
          {'appId': 'CC1AD845', 'transportId': 'web-4', 'sessionId': 'sess-1'},
        ],
        'volume': {'level': 0.5, 'muted': false},
      },
    }, from: 'receiver-0');
    await connecting;

    final loading = session.loadMedia(
      const CastMedia(
        url: 'http://example.com/ep1.mp4',
        type: CastMediaType.mp4,
        title: 'Episode 1',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    inject(
      _media,
      status(
        requestId: sent('LOAD').last.payload['requestId'] as int,
        currentItemId: 1,
        items: [
          {'itemId': 1},
        ],
      ),
    );
    await loading;
  }

  setUp(() async {
    channel = MockCastV2Channel();
    proxy = MediaProxy();
    await proxy.start();
    session = ChromecastSession.withMocks(
      device: CastDevice(
        id: 'cc',
        name: 'Test Chromecast',
        protocol: CastProtocol.chromecast,
        address: InternetAddress('192.168.1.100'),
        port: 8009,
      ),
      channel: channel,
      proxy: proxy,
    );
  });

  tearDown(() async {
    session.dispose();
    await proxy.stop();
  });

  test('enqueueNext inserts an autoplaying item with a preload time', () async {
    await connectAndLoad();

    final enqueued = session.enqueueNext(
      const CastMedia(
        url: 'http://example.com/ep2.mp4',
        type: CastMediaType.mp4,
        title: 'Episode 2',
        imageUrl: 'http://example.com/ep2.jpg',
      ),
      key: 'ep2',
      preloadTime: const Duration(seconds: 15),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final insert = sent('QUEUE_INSERT').single.payload;
    expect(insert['mediaSessionId'], 1);
    final item = (insert['items'] as List).single as Map;
    expect(item['autoplay'], isTrue);
    expect(item['preloadTime'], 15.0);
    expect(item['customData'], {'dartCastKey': 'ep2'});
    final media = item['media'] as Map;
    expect(media['contentId'], contains('/stream/'), reason: 'proxied');
    expect(media['metadata'], containsPair('title', 'Episode 2'));

    // The receiver answers with the new queue; our item echoes its key.
    inject(
      _media,
      status(
        currentItemId: 1,
        items: [
          {'itemId': 1},
          {
            'itemId': 2,
            'customData': {'dartCastKey': 'ep2'},
          },
        ],
      ),
    );
    expect(await enqueued, 2);
  });

  test(
    'an item without echoed customData is matched as the new item',
    () async {
      await connectAndLoad();
      final enqueued = session.enqueueNext(
        const CastMedia(
          url: 'http://example.com/ep2.mp4',
          type: CastMediaType.mp4,
        ),
        key: 'ep2',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      inject(
        _media,
        status(
          currentItemId: 1,
          items: [
            {'itemId': 1},
            {'itemId': 2},
          ],
        ),
      );
      expect(await enqueued, 2);
    },
  );

  test('the current item key follows the receiver moving on', () async {
    await connectAndLoad();
    final keys = <String?>[];
    final sub = session.currentQueueKeyStream.listen(keys.add);

    final enqueued = session.enqueueNext(
      const CastMedia(
        url: 'http://example.com/ep2.mp4',
        type: CastMediaType.mp4,
      ),
      key: 'ep2',
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    inject(
      _media,
      status(
        currentItemId: 1,
        items: [
          {'itemId': 1},
          {
            'itemId': 2,
            'customData': {'dartCastKey': 'ep2'},
          },
        ],
      ),
    );
    await enqueued;

    // Episode 1 ends; the receiver plays item 2 on its own.
    inject(_media, status(currentItemId: 2, duration: 240));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(session.currentItemId, 2);
    expect(session.currentQueueKey, 'ep2');
    expect(keys, contains('ep2'));
    expect(session.duration, const Duration(seconds: 240));
    await sub.cancel();
  });

  test('a queued item can be removed before it starts', () async {
    await connectAndLoad();
    final enqueued = session.enqueueNext(
      const CastMedia(
        url: 'http://example.com/ep2.mp4',
        type: CastMediaType.mp4,
      ),
      key: 'ep2',
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    inject(
      _media,
      status(
        currentItemId: 1,
        items: [
          {'itemId': 1},
          {
            'itemId': 2,
            'customData': {'dartCastKey': 'ep2'},
          },
        ],
      ),
    );
    final itemId = await enqueued;

    await session.removeQueuedItem(itemId!);
    final remove = sent('QUEUE_REMOVE').single.payload;
    expect(remove['itemIds'], [2]);
    expect(remove['mediaSessionId'], 1);
  });

  test('enqueueNext with nothing playing is a state error', () async {
    expect(
      () => session.enqueueNext(
        const CastMedia(
          url: 'http://example.com/ep2.mp4',
          type: CastMediaType.mp4,
        ),
      ),
      throwsStateError,
    );
  });
}
