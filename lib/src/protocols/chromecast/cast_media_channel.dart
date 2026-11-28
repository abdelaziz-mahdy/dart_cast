/// Chromecast media channel message builders and parsers.
///
/// Handles the `urn:x-cast:com.google.cast.media` namespace for
/// media playback control: load, play, pause, stop, seek, volume,
/// subtitle track selection, and status parsing.
library;

import 'dart:convert';

/// Represents a subtitle track for Chromecast LOAD commands.
class CastMediaTrack {
  /// Unique track identifier (must be > 0).
  final int trackId;

  /// URL of the track content (e.g., WebVTT file).
  final String url;

  /// Human-readable track name.
  final String name;

  /// BCP-47 language code.
  final String language;

  /// Creates a [CastMediaTrack].
  const CastMediaTrack({
    required this.trackId,
    required this.url,
    required this.name,
    required this.language,
  });

  /// Converts to a Chromecast track JSON object.
  Map<String, dynamic> toJson() => {
    'trackId': trackId,
    'type': 'TEXT',
    'subtype': 'SUBTITLES',
    'trackContentId': url,
    'trackContentType': 'text/vtt',
    'name': name,
    'language': language,
  };
}

/// Parsed media status from a MEDIA_STATUS message.
class MediaStatusInfo {
  /// The media session ID for subsequent commands.
  final int mediaSessionId;

  /// Current player state: IDLE, BUFFERING, PLAYING, PAUSED, LOADING.
  final String playerState;

  /// Current playback position in seconds.
  final double currentTime;

  /// Media duration in seconds, or null for live streams.
  final double? duration;

  /// Volume level (0.0 to 1.0).
  final double volumeLevel;

  /// Whether the media stream is muted.
  final bool isMuted;

  /// Reason for IDLE state (FINISHED, CANCELLED, INTERRUPTED, ERROR).
  final String? idleReason;

  /// The queue item playing now (`currentItemId`), when the receiver runs a
  /// queue. A plain LOAD is a queue of one.
  final int? currentItemId;

  /// The queue item the receiver has started loading ahead of time.
  final int? preloadedItemId;

  /// The queue item being loaded.
  final int? loadingItemId;

  /// The queue, when this status carries it (`items`). Receivers send it
  /// after the queue changes, not in every status.
  final List<CastQueueItemInfo>? items;

  /// Creates a [MediaStatusInfo].
  const MediaStatusInfo({
    required this.mediaSessionId,
    required this.playerState,
    required this.currentTime,
    this.duration,
    this.volumeLevel = 1.0,
    this.isMuted = false,
    this.idleReason,
    this.currentItemId,
    this.preloadedItemId,
    this.loadingItemId,
    this.items,
  });
}

/// One entry of a receiver queue as MEDIA_STATUS reports it.
class CastQueueItemInfo {
  /// The receiver-assigned item id.
  final int itemId;

  /// The item's `customData`, echoed back by the receiver.
  final Map<String, dynamic>? customData;

  /// Creates a [CastQueueItemInfo].
  const CastQueueItemInfo({required this.itemId, this.customData});
}

/// Builds and parses messages for Chromecast media control.
class CastMediaChannel {
  /// Media namespace.
  static const mediaNamespace = 'urn:x-cast:com.google.cast.media';

  /// Auto-incrementing request ID counter.
  int _requestId = 0;

  /// Returns the next request ID.
  int nextRequestId() => ++_requestId;

  // ---------------------------------------------------------------------------
  // Builders
  // ---------------------------------------------------------------------------

  /// Builds a LOAD command.
  ///
  /// [activeTrackIds] names the tracks that start active. Null or empty
  /// means playback starts with no subtitle shown. This used to default to
  /// the first subtitle track, which let the track-list order pick the
  /// language on the TV — the caller decides now.
  String buildLoad({
    required String contentId,
    required String contentType,
    String? title,
    String? imageUrl,
    double? startPosition,
    List<CastMediaTrack>? subtitles,
    List<int>? activeTrackIds,
    String streamType = 'BUFFERED',
  }) {
    final media = buildMediaInformation(
      contentId: contentId,
      contentType: contentType,
      title: title,
      imageUrl: imageUrl,
      subtitles: subtitles,
      streamType: streamType,
    );

    final payload = <String, dynamic>{
      'type': 'LOAD',
      'requestId': nextRequestId(),
      'media': media,
      'autoplay': true,
    };

    // Omitted rather than sent as 0 when no start position was asked for:
    // for live content the receiver then starts at the live edge, as the
    // LOAD spec describes, instead of at the start of the DVR window.
    if (startPosition != null) payload['currentTime'] = startPosition;

    if (activeTrackIds != null && activeTrackIds.isNotEmpty) {
      payload['activeTrackIds'] = activeTrackIds;
    }

    return jsonEncode(payload);
  }

  /// The `MediaInformation` object LOAD and queue items carry.
  static Map<String, dynamic> buildMediaInformation({
    required String contentId,
    required String contentType,
    String? title,
    String? imageUrl,
    List<CastMediaTrack>? subtitles,
    String streamType = 'BUFFERED',
  }) {
    final media = <String, dynamic>{
      'contentId': contentId,
      'contentType': contentType,
      'streamType': streamType,
    };
    final metadata = <String, dynamic>{'metadataType': 0};
    if (title != null) metadata['title'] = title;
    if (imageUrl != null) {
      metadata['images'] = [
        {'url': imageUrl},
      ];
    }
    media['metadata'] = metadata;
    if (subtitles != null && subtitles.isNotEmpty) {
      media['tracks'] = subtitles.map((t) => t.toJson()).toList();
    }
    return media;
  }

  /// Builds a QUEUE_INSERT adding [items] (each a `QueueItem`: `media`,
  /// `autoplay`, `preloadTime`, `activeTrackIds`, `customData`) to the
  /// queue of [mediaSessionId], before [insertBefore] or at the end.
  ///
  /// With `autoplay` and `preloadTime`, the receiver starts loading an
  /// item that many seconds before the one before it ends and moves on by
  /// itself.
  String buildQueueInsert({
    required int mediaSessionId,
    required List<Map<String, dynamic>> items,
    int? insertBefore,
  }) {
    return jsonEncode({
      'type': 'QUEUE_INSERT',
      'requestId': nextRequestId(),
      'mediaSessionId': mediaSessionId,
      'items': items,
      if (insertBefore != null) 'insertBefore': insertBefore,
    });
  }

  /// Builds a QUEUE_REMOVE for [itemIds].
  String buildQueueRemove({
    required int mediaSessionId,
    required List<int> itemIds,
  }) {
    return jsonEncode({
      'type': 'QUEUE_REMOVE',
      'requestId': nextRequestId(),
      'mediaSessionId': mediaSessionId,
      'itemIds': itemIds,
    });
  }

  /// Builds a QUEUE_UPDATE that jumps [jump] items (1 = next, -1 =
  /// previous).
  String buildQueueJump({required int mediaSessionId, required int jump}) {
    return jsonEncode({
      'type': 'QUEUE_UPDATE',
      'requestId': nextRequestId(),
      'mediaSessionId': mediaSessionId,
      'jump': jump,
    });
  }

  /// Builds a PLAY command.
  String buildPlay(int mediaSessionId) {
    return jsonEncode({
      'type': 'PLAY',
      'mediaSessionId': mediaSessionId,
      'requestId': nextRequestId(),
    });
  }

  /// Builds a PAUSE command.
  String buildPause(int mediaSessionId) {
    return jsonEncode({
      'type': 'PAUSE',
      'mediaSessionId': mediaSessionId,
      'requestId': nextRequestId(),
    });
  }

  /// Builds a STOP command (stops media, does not close the app).
  String buildStop(int mediaSessionId) {
    return jsonEncode({
      'type': 'STOP',
      'mediaSessionId': mediaSessionId,
      'requestId': nextRequestId(),
    });
  }

  /// Builds a SEEK command.
  String buildSeek(int mediaSessionId, double position) {
    return jsonEncode({
      'type': 'SEEK',
      'mediaSessionId': mediaSessionId,
      'currentTime': position,
      'requestId': nextRequestId(),
    });
  }

  /// Builds a SET_VOLUME command for the media stream.
  String buildSetVolume(int mediaSessionId, {double? level, bool? muted}) {
    final volume = <String, dynamic>{};
    if (level != null) volume['level'] = level;
    if (muted != null) volume['muted'] = muted;
    return jsonEncode({
      'type': 'SET_VOLUME',
      'mediaSessionId': mediaSessionId,
      'volume': volume,
      'requestId': nextRequestId(),
    });
  }

  /// Builds a GET_STATUS command.
  String buildGetStatus() {
    return jsonEncode({'type': 'GET_STATUS', 'requestId': nextRequestId()});
  }

  /// Builds an EDIT_TRACKS_INFO command for subtitle switching.
  String buildEditTracksInfo(int mediaSessionId, List<int> activeTrackIds) {
    return jsonEncode({
      'type': 'EDIT_TRACKS_INFO',
      'mediaSessionId': mediaSessionId,
      'activeTrackIds': activeTrackIds,
      'requestId': nextRequestId(),
    });
  }

  // ---------------------------------------------------------------------------
  // Parsers
  // ---------------------------------------------------------------------------

  /// Parses a MEDIA_STATUS payload.
  ///
  /// Returns null if no status entries are present.
  static MediaStatusInfo? parseMediaStatus(Map<String, dynamic> json) {
    final statusList = json['status'] as List?;
    if (statusList == null || statusList.isEmpty) return null;

    final status = statusList[0] as Map<String, dynamic>;
    final volume = status['volume'] as Map<String, dynamic>?;
    final media = status['media'] as Map<String, dynamic>?;

    return MediaStatusInfo(
      mediaSessionId: status['mediaSessionId'] as int,
      playerState: status['playerState'] as String,
      currentTime: (status['currentTime'] as num?)?.toDouble() ?? 0.0,
      duration: (media?['duration'] as num?)?.toDouble(),
      volumeLevel: (volume?['level'] as num?)?.toDouble() ?? 1.0,
      isMuted: (volume?['muted'] as bool?) ?? false,
      idleReason: status['idleReason'] as String?,
      currentItemId: (status['currentItemId'] as num?)?.toInt(),
      preloadedItemId: (status['preloadedItemId'] as num?)?.toInt(),
      loadingItemId: (status['loadingItemId'] as num?)?.toInt(),
      items: switch (status['items']) {
        final List<dynamic> list => [
          for (final item in list)
            if (item is Map && item['itemId'] is num)
              CastQueueItemInfo(
                itemId: (item['itemId'] as num).toInt(),
                customData:
                    item['customData'] is Map
                        ? Map<String, dynamic>.from(item['customData'] as Map)
                        : null,
              ),
        ],
        _ => null,
      },
    );
  }
}
