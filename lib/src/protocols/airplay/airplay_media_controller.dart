import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:dart_cast/src/core/cast_exceptions.dart';
import 'package:dart_cast/src/protocols/airplay/airplay_features.dart';
import 'package:dart_cast/src/protocols/airplay/auth/binary_plist.dart';
import 'package:dart_cast/src/protocols/airplay/auth/hap_session.dart';
import 'package:dart_cast/src/protocols/airplay/plist_codec.dart';
import 'package:dart_cast/src/protocols/airplay/timing_server.dart';
import 'package:dart_cast/src/utils/logger.dart';

/// Controls AirPlay video playback (play, pause, seek, stop, etc.) over an
/// existing [HapSession].
///
/// The protocol version is chosen **from the device's advertised feature
/// bits**, never by probing:
///
/// - bit 38 or bit 48 set → AirPlay 2. Requires bit 49 (`SupportsAirPlayVideoV2`),
///   an RTSP `SETUP`/`RECORD` handshake with a live UDP timing server, and a
///   `/rate` command after `/play`.
/// - otherwise → AirPlay 1. Requires bit 0 (`SupportsAirPlayVideoV1`) and needs
///   no RTSP setup.
///
/// A device that advertises neither video bit is rejected before a single byte
/// goes out. The package used to send a V1 `/play` first and walk a 404/415
/// fallback ladder; every AirPlay 2–only receiver answers that first request
/// with 404, which is the device correctly refusing a request it never claimed
/// to support.
class AirPlayMediaController {
  /// The encrypted HAP session used for all communication.
  final HapSession session;

  /// Feature flags for the target AirPlay device.
  final AirPlayFeatures features;

  /// The UDP timing server used for AirPlay 2 playback.
  final AirPlayTimingServer timingServer;

  /// Whether playback runs over unified media control (the play queue on
  /// `POST /command`) rather than `/play` and `/rate`.
  bool _unified = false;

  /// The `uuid` of the queue item [play] inserted, on the unified path.
  String? _itemUuid;

  int _nextMessageId = 1;
  int _nextSeekId = 1;

  /// The rate last asked for on the unified path (1 playing, 0 paused).
  double _rate = 0.0;

  /// Creates an [AirPlayMediaController].
  AirPlayMediaController({
    required this.session,
    required this.features,
    AirPlayTimingServer? timingServer,
  }) : timingServer = timingServer ?? AirPlayTimingServer();

  // ---------------------------------------------------------------------------
  // Play commands
  // ---------------------------------------------------------------------------

  /// Sends a V1 binary plist `/play` request.
  ///
  /// [startPositionFraction] is a 0.0–1.0 *fraction* of the media, which is
  /// what the AirPlay 1 `Start-Position` parameter means. AirPlay 2's
  /// `Start-Position-Seconds` is absolute instead — see [playV2].
  ///
  /// Does NOT set up an RTSP session first — V1 works over plain HTTP/1.1.
  Future<HapHttpResponse> playV1(
    String url,
    double startPositionFraction,
  ) async {
    CastLogger.debug('AirPlayMediaController: playV1 url=$url');
    final body = BinaryPlistEncoder.encode({
      'Content-Location': url,
      'Start-Position': startPositionFraction,
      'X-Apple-Session-ID': session.sessionId,
    });
    return session.sendRequest(
      'POST',
      '/play',
      headers: {
        'Content-Type': 'application/x-apple-binary-plist',
        'User-Agent': 'MediaControl/1.0',
      },
      body: body,
    );
  }

  /// Sends a V1 text/parameters `/play` request.
  ///
  /// Uses the legacy plain-text body format. Does NOT set up an RTSP session.
  /// [startPositionFraction] carries the same 0.0–1.0 meaning as in [playV1].
  ///
  /// Kept for receivers that reject the binary plist body; it is never used
  /// automatically, because a receiver's feature bits already say which major
  /// version it speaks.
  Future<HapHttpResponse> playV1Text(
    String url,
    double startPositionFraction,
  ) async {
    CastLogger.debug('AirPlayMediaController: playV1Text url=$url');
    final bodyStr =
        'Content-Location: $url\nStart-Position: $startPositionFraction\n';
    return session.sendRequest(
      'POST',
      '/play',
      headers: {
        'Content-Type': 'text/parameters',
        'User-Agent': 'MediaControl/1.0',
        'X-Apple-Session-ID': session.sessionId,
      },
      body: utf8.encode(bodyStr),
    );
  }

  /// Sends a V2 binary plist `/play` request.
  ///
  /// Binds the [timingServer] and calls [HapSession.setupRtspSession] first
  /// (SETUP with the timing port + feedback + RECORD), then sends the extended
  /// AirPlay 2 plist body via HTTP/1.1.
  ///
  /// [startPositionSeconds] is an absolute offset in seconds.
  ///
  /// This does NOT send the post-`/play` command sequence — [play] does that.
  Future<HapHttpResponse> playV2(
    String url,
    double startPositionSeconds,
  ) async {
    CastLogger.debug('AirPlayMediaController: playV2 url=$url');

    final timingPort = await timingServer.bind();
    await session.setupRtspSession(timingPort: timingPort);

    final body = BinaryPlistEncoder.encode({
      'Content-Location': url,
      'Start-Position-Seconds': startPositionSeconds,
      'uuid': _generateUuid(),
      'streamType': 1,
      'mediaType': 'file',
      'mightSupportStorePastisKeyRequests': true,
      'playbackRestrictions': 0,
      'volume': 1.0,
      'rate': 1.0,
      'SenderMACAddress': 'AA:BB:CC:DD:EE:FF',
      'model': 'iPhone14,3',
      'clientBundleID': 'dev.dartcast',
      'clientProcName': 'dart_cast',
      'osBuildVersion': '20F66',
    });

    return session.sendRequest(
      'POST',
      '/play',
      headers: {
        'Content-Type': 'application/x-apple-binary-plist',
        'User-Agent': 'AirPlay/550.10',
        'X-Apple-ProtocolVersion': '1',
        'X-Apple-Session-ID': session.sessionId,
        'X-Apple-Stream-ID': '1',
      },
      body: body,
    );
  }

  /// Starts video playback, choosing the protocol version from [features].
  ///
  /// [startPositionSeconds] is an absolute offset. AirPlay 1 cannot express
  /// that — its `Start-Position` is a fraction of a duration the sender does
  /// not know yet — so a non-zero value is dropped with a warning on the V1
  /// path rather than being silently reinterpreted as "99% of the way in".
  ///
  /// Throws [UnsupportedFeatureException] if the device advertises no usable
  /// video bit, and [PlaybackException] if the receiver rejects `/play` or the
  /// mandatory `/rate` that follows it.
  ///
  /// [isHls] says [url] is an HLS playlist. Only the unified-media-control
  /// path uses it: the receiver's web app plays HLS with its hls.js player
  /// and anything else with the platform player, and picks by item field.
  ///
  /// [subtitle] names the HLS subtitle rendition to show (its playlist
  /// `NAME` and `LANGUAGE`, and its position among the renditions). On the
  /// unified path the receiver's player lists subtitle tracks but shows
  /// none until the sender selects one.
  Future<void> play(
    String url, {
    double startPositionSeconds = 0.0,
    bool isHls = false,
    ({String name, String language, int index})? subtitle,
  }) async {
    if (features.isV2Protocol) {
      if (!features.supportsVideoV2) {
        throw UnsupportedFeatureException(
          'AirPlay 2 receiver does not advertise video URL playback '
          '(bit 49 clear, features=$features). It is most likely a '
          'mirroring-only or audio-only receiver — try Chromecast or DLNA.',
        );
      }
      CastLogger.info('AirPlayMediaController: play via AirPlay 2 (bit 49)');
      final resp = await playV2(url, startPositionSeconds);
      CastLogger.debug(
        'AirPlayMediaController: playV2 response: ${resp.statusCode}',
      );
      if (resp.statusCode == 404) {
        // A receiver that advertises AirPlay 1 video as well gets one attempt
        // at it. This is NOT the old fallback ladder: that probed V1 first on
        // every device, including ones whose bits said they do not speak it,
        // and read the resulting 404 as "cannot cast video". This fires only
        // when bit 0 is actually set, so the request is one the device said it
        // accepts. Apple TVs and the macOS receiver advertise both versions.
        if (features.supportsVideoV1) {
          CastLogger.info(
            'AirPlayMediaController: AirPlay 2 /play returned 404 and this '
            'device also advertises AirPlay 1 video (bit 0) — retrying on V1',
          );
          return _playV1AfterV2Fallback(url, startPositionSeconds);
        }

        // Receivers built on Apple's AirPlay receiver SDK (seen on a TCL
        // Google TV, SDK 3.5.0.244) export only /command, /feedback, /info
        // and /server-info: no /play, /playback-info, /rate or /scrub. They
        // play through unified media control (bit 38) — a play queue driven
        // by POST /command on a type-130 stream — into an hls.js web app.
        if (features.supportsUnifiedMediaControl) {
          CastLogger.info(
            'AirPlayMediaController: no /play (404) — using unified media '
            'control (bit 38)',
          );
          return _playUnified(
            url,
            startPositionSeconds,
            isHls: isHls,
            subtitle: subtitle,
          );
        }
        throw UnsupportedFeatureException(
          'Receiver completed the AirPlay 2 handshake but has no /play '
          'endpoint (404), and advertises neither AirPlay 1 video nor '
          'unified media control. Use Chromecast or DLNA for this device. '
          'See doc/AIRPLAY.md.',
        );
      }
      if (resp.statusCode != 200) {
        throw PlaybackException(
          'Device rejected AirPlay 2 /play: ${resp.statusCode}',
          statusCode: resp.statusCode,
        );
      }
      await sendPostPlaySequence();
      return;
    }

    if (!features.supportsVideoV1) {
      throw UnsupportedFeatureException(
        'Device advertises no AirPlay video support '
        '(bits 0 and 49 clear, features=$features). '
        'Try Chromecast or DLNA for this device.',
      );
    }

    if (startPositionSeconds != 0.0) {
      CastLogger.warning(
        'AirPlayMediaController: AirPlay 1 Start-Position is a 0.0-1.0 '
        'fraction, not seconds — starting from the beginning instead of '
        '${startPositionSeconds}s',
      );
    }

    CastLogger.info('AirPlayMediaController: play via AirPlay 1 (bit 0)');
    final resp = await playV1(url, 0.0);
    CastLogger.debug(
      'AirPlayMediaController: playV1 response: ${resp.statusCode}',
    );
    if (resp.statusCode != 200) {
      throw PlaybackException(
        'Device rejected AirPlay 1 /play: ${resp.statusCode}',
        statusCode: resp.statusCode,
      );
    }
  }

  /// Plays [url] through unified media control on the session [playV2] set
  /// up: a media-control stream, then `insertPlayQueueItem`, the two
  /// `setProperty` calls a sender makes, and `setRate 1`. The command names
  /// and fields are the ones the receiver's own web app reads
  /// (`insertPlayQueueItem` with `uuid`, `mediaType`, `Content-Location`).
  Future<void> _playUnified(
    String url,
    double startPositionSeconds, {
    required bool isHls,
    ({String name, String language, int index})? subtitle,
  }) async {
    try {
      await session.sendRequest('GET', '/info');
    } catch (e) {
      CastLogger.debug('AirPlayMediaController: GET /info failed: $e');
    }
    final itemUuid = _generateUuid().toUpperCase();
    final insert = await session.sendMediaCommand({
      'type': 'insertPlayQueueItem',
      'item': unifiedQueueItem(
        uuid: itemUuid,
        url: url,
        isHls: isHls,
        startPositionSeconds: startPositionSeconds,
      ),
    });
    if (insert.statusCode != 200) {
      throw PlaybackException(
        'Receiver rejected insertPlayQueueItem: ${insert.statusCode}',
        statusCode: insert.statusCode,
      );
    }
    _itemUuid = itemUuid;
    _unified = true;
    await _mediaCommand({
      'type': 'setProperty',
      'property': 'isInterestedInDateRange',
      'value': true,
      'item': {'uuid': itemUuid},
    }, required: false);
    await _mediaCommand({
      'type': 'setProperty',
      'property': 'actionAtItemEnd',
      'value': 1,
    }, required: false);
    await _mediaCommand({'type': 'setRate', 'rate': 1.0});
    _rate = 1.0;
    if (isHls && subtitle != null) {
      // The web app keeps this until the playlist's tracks have loaded.
      await _mediaCommand({
        'type': 'setProperty',
        'property': 'selectedMediaArray',
        'value': [selectedSubtitleOption(subtitle)],
        'item': {'uuid': itemUuid},
      }, required: false);
    }
  }

  /// The `selectedMediaArray` entry that selects [subtitle]: the receiver's
  /// player matches it to a playlist rendition by name and language, and
  /// falls back to the persistent ID (renditions are numbered in playlist
  /// order).
  // Visible for testing.
  static Map<String, dynamic> selectedSubtitleOption(
    ({String name, String language, int index}) subtitle,
  ) => {
    'MediaSelectionOptionsMediaType': 'sbtl',
    'MediaSelectionOptionsName': subtitle.name,
    'MediaSelectionOptionsExtendedLanguageTag': subtitle.language,
    'MediaSelectionOptionsLanguageCode': subtitle.language,
    'MediaSelectionOptionsPersistentID': subtitle.index,
    'MediaSelectionOptionsTaggedMediaCharacteristics': <String>[],
  };

  /// The play-queue item for [url], in the fields the receiver's web app
  /// reads: an HLS playlist goes in `HLS-Content-Location` (its hls.js
  /// player), anything else as `mediaType: file` with `Content-Location`
  /// (the platform player, which refuses a playlist). `Start-Position` is a
  /// CMTime in the queue protocol, so a start offset goes in the item.
  // Visible for testing.
  static Map<String, dynamic> unifiedQueueItem({
    required String uuid,
    required String url,
    required bool isHls,
    double startPositionSeconds = 0.0,
  }) => {
    'uuid': uuid,
    if (isHls)
      'HLS-Content-Location': url
    else ...{
      'mediaType': 'file',
      'Content-Location': url,
    },
    if (startPositionSeconds > 0)
      'Start-Position': {
        'value': (startPositionSeconds * 1000).round(),
        'timescale': 1000,
        'flags': 1,
        'epoch': 0,
      },
  };

  Future<void> _mediaCommand(
    Map<String, dynamic> command, {
    bool required = true,
  }) async {
    final resp = await session.sendMediaCommand(command);
    if (resp.statusCode == 200) return;
    final message = 'Receiver rejected ${command['type']}: ${resp.statusCode}';
    if (required) {
      throw PlaybackException(message, statusCode: resp.statusCode);
    }
    CastLogger.warning('AirPlayMediaController: $message — continuing');
  }

  /// Reads a unified-media-control `playbackInfo` response. Times arrive
  /// as CMTime dictionaries (`value`/`timescale`, valid when bit 0 of
  /// `flags` is set) or as plain numbers.
  static PlaybackInfo parseUnifiedPlaybackInfo(Map<String, dynamic> message) {
    final info = message['info'] is Map ? message['info'] as Map : message;
    double seconds(Object? t) {
      if (t is num) return t.toDouble();
      if (t is Map) {
        final value = t['value'], scale = t['timescale'];
        final flags = t['flags'];
        final valid = flags is! num || (flags.toInt() & 1) == 1;
        if (valid && value is num && scale is num && scale > 0) {
          return value / scale;
        }
      }
      return 0.0;
    }

    final duration = seconds(info['duration']);
    final state = info['playbackState'];
    final rate = info['rate'];
    return PlaybackInfo(
      duration: duration,
      position: seconds(info['position']),
      rate: rate is num ? rate.toDouble() : 0.0,
      readyToPlay: state == 'playing' || state == 'paused',
      playbackBufferEmpty: state == 'loading',
      playbackLikelyToKeepUp: state == 'playing',
      hasDuration: duration > 0,
    );
  }

  /// Retries playback over AirPlay 1 after an AirPlay 2 `/play` returned 404.
  ///
  /// Only reachable for receivers advertising bit 0. The RTSP session stays up
  /// — it was accepted, and tearing it down gains nothing — but control
  /// commands switch to the HTTP forms, because a receiver answering the V1
  /// `/play` expects the V1 control endpoints too.
  Future<void> _playV1AfterV2Fallback(
    String url,
    double startPositionSeconds,
  ) async {
    if (startPositionSeconds != 0.0) {
      CastLogger.warning(
        'AirPlayMediaController: AirPlay 1 Start-Position is a 0.0-1.0 '
        'fraction, not seconds — starting from the beginning instead of '
        '${startPositionSeconds}s',
      );
    }

    final resp = await playV1(url, 0.0);
    CastLogger.debug(
      'AirPlayMediaController: V1 fallback response: ${resp.statusCode}',
    );
    if (resp.statusCode != 200) {
      throw PlaybackException(
        'Device rejected both the AirPlay 2 /play (404) and the AirPlay 1 '
        '/play (${resp.statusCode}), despite advertising both versions.',
        statusCode: resp.statusCode,
      );
    }

    _usingV1Fallback = true;
    CastLogger.info('AirPlayMediaController: AirPlay 1 fallback accepted');
  }

  /// Whether playback fell back to AirPlay 1 after a 404 from the V2 `/play`.
  bool _usingV1Fallback = false;

  /// Sends the commands an AirPlay 2 receiver expects after `/play`.
  ///
  /// Order and payloads follow pyatv's `AirPlayV2.play_url`
  /// (`pyatv/protocols/raop/protocols/airplayv2.py`):
  ///
  /// 1. `PUT /setProperty?isInterestedInDateRange`
  /// 2. `PUT /setProperty?actionAtItemEnd`
  /// 3. `POST /rate?value=1.000000`
  /// 4. `PUT /setProperty?forwardEndTime`
  /// 5. `PUT /setProperty?reverseEndTime`
  ///
  /// `/rate` is the one that matters: **an AirPlay 2 `/play` starts the item
  /// paused**, so a session without it shows a black screen no matter how
  /// correct the rest of the handshake is. Its failure is fatal; the
  /// `/setProperty` calls are best-effort.
  Future<void> sendPostPlaySequence() async {
    await _setProperty('isInterestedInDateRange', {'value': true});
    await _setProperty('actionAtItemEnd', {'value': 0});

    CastLogger.info('AirPlayMediaController: POST /rate?value=1.000000');
    final rateResp = await session.sendRtspRequest(
      'POST',
      '/rate?value=1.000000',
    );
    if (rateResp.statusCode != 200) {
      throw PlaybackException(
        'Device rejected /rate after /play: ${rateResp.statusCode}. '
        'AirPlay 2 playback starts paused without it.',
        statusCode: rateResp.statusCode,
      );
    }

    const zeroTime = {'flags': 0, 'value': 0, 'epoch': 0, 'timescale': 0};
    await _setProperty('forwardEndTime', {'value': zeroTime});
    await _setProperty('reverseEndTime', {'value': zeroTime});
  }

  Future<void> _setProperty(String property, Map<String, dynamic> body) async {
    try {
      final resp = await session.sendRtspRequest(
        'PUT',
        '/setProperty?$property',
        headers: {'Content-Type': 'application/x-apple-binary-plist'},
        body: BinaryPlistEncoder.encode(body),
      );
      if (resp.statusCode != 200) {
        CastLogger.debug(
          'AirPlayMediaController: /setProperty?$property returned '
          '${resp.statusCode} — continuing',
        );
      }
    } catch (e) {
      CastLogger.debug(
        'AirPlayMediaController: /setProperty?$property failed: $e — '
        'continuing',
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Control commands
  // ---------------------------------------------------------------------------

  /// Pauses playback by sending `/rate?value=0`.
  Future<void> pause() async {
    CastLogger.info('AirPlayMediaController: pause');
    if (_unified) {
      _rate = 0.0;
      return _mediaCommand({'type': 'setRate', 'rate': 0.0});
    }
    await _sendControl('POST', '/rate', queryParameters: {'value': '0'});
  }

  /// Resumes playback by sending `/rate?value=1`.
  Future<void> resume() async {
    CastLogger.info('AirPlayMediaController: resume');
    if (_unified) {
      _rate = 1.0;
      return _mediaCommand({'type': 'setRate', 'rate': 1.0});
    }
    await _sendControl('POST', '/rate', queryParameters: {'value': '1'});
  }

  /// Seeks to [positionSeconds] by sending `/scrub?position=<pos>`.
  Future<void> seek(double positionSeconds) async {
    CastLogger.info('AirPlayMediaController: seek to $positionSeconds');
    if (_unified) {
      // The web app reads `time` as a CMTime, dereferences `item`, and
      // correlates the seek by `SeekID`. A sender then re-sends the rate:
      // without it the receiver's web app stays in `loading` after the
      // seek even though its player has resumed.
      await _mediaCommand({
        'type': 'seek',
        'time': {
          'value': (positionSeconds * 1000).round(),
          'timescale': 1000,
          'flags': 1,
          'epoch': 0,
        },
        'item': {'uuid': _itemUuid},
        'SeekID': _nextSeekId++,
      });
      if (_rate > 0) {
        await _mediaCommand({'type': 'setRate', 'rate': _rate});
      }
      return;
    }
    await _sendControl(
      'POST',
      '/scrub',
      queryParameters: {'position': '$positionSeconds'},
    );
  }

  /// Stops playback by sending `/stop`.
  Future<void> stop() async {
    CastLogger.info('AirPlayMediaController: stop');
    if (_unified) {
      _unified = false;
      return _mediaCommand({'type': 'stop'}, required: false);
    }
    await _sendControl('POST', '/stop');
  }

  // ---------------------------------------------------------------------------
  // Info
  // ---------------------------------------------------------------------------

  /// Fetches current playback state from the device via `GET /playback-info`.
  ///
  /// AirPlay 2 answers with a binary plist, AirPlay 1 with XML; both are
  /// handled by decoding the raw body against the response `Content-Type`.
  Future<PlaybackInfo> getPlaybackInfo() async {
    CastLogger.debug('AirPlayMediaController: getPlaybackInfo');
    if (_unified) {
      final id = _nextMessageId++;
      // Subscribe before asking: the answer arrives on the event channel.
      final answer = session.eventMessages
          .firstWhere((m) => m['kind'] == 'response' && m['messageID'] == id)
          .timeout(const Duration(seconds: 3));
      await _mediaCommand({
        'type': 'playbackInfo',
        'kind': 'request',
        'messageID': id,
      });
      return parseUnifiedPlaybackInfo(await answer);
    }
    final resp = await session.sendRequest('GET', '/playback-info');
    return PlistCodec.parsePlaybackInfoBytes(
      resp.body,
      contentType: resp.contentType,
    );
  }

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  /// Releases resources held by this controller.
  ///
  /// Closes the UDP timing server. Does NOT close the underlying [session] —
  /// that is owned by the caller and should be closed separately.
  Future<void> dispose() async {
    await timingServer.close();
  }

  // ---------------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------------

  /// Whether control commands should travel over RTSP rather than HTTP.
  ///
  /// pyatv issues `/rate` and friends as RTSP exchanges once an AirPlay 2
  /// session is up; AirPlay 1 receivers only understand the HTTP form.
  bool get _useRtspControl =>
      features.isV2Protocol && session.isRtspSessionSetUp && !_usingV1Fallback;

  Future<void> _sendControl(
    String method,
    String path, {
    Map<String, String>? queryParameters,
  }) async {
    if (_useRtspControl) {
      final query = _buildQuery(queryParameters);
      await session.sendRtspRequest(method, '$path$query');
      return;
    }
    await session.sendRequest(method, path, queryParameters: queryParameters);
  }

  static String _buildQuery(Map<String, String>? queryParameters) {
    if (queryParameters == null || queryParameters.isEmpty) return '';
    final encoded = queryParameters.entries
        .map(
          (e) =>
              '${Uri.encodeComponent(e.key)}=${Uri.encodeComponent(e.value)}',
        )
        .join('&');
    return '?$encoded';
  }

  static final _random = Random.secure();

  static String _generateUuid() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0F) | 0x40;
    bytes[8] = (bytes[8] & 0x3F) | 0x80;
    String hex(int b) => b.toRadixString(16).padLeft(2, '0');
    return '${hex(bytes[0])}${hex(bytes[1])}${hex(bytes[2])}${hex(bytes[3])}'
        '-${hex(bytes[4])}${hex(bytes[5])}'
        '-${hex(bytes[6])}${hex(bytes[7])}'
        '-${hex(bytes[8])}${hex(bytes[9])}'
        '-${hex(bytes[10])}${hex(bytes[11])}${hex(bytes[12])}${hex(bytes[13])}${hex(bytes[14])}${hex(bytes[15])}';
  }
}
