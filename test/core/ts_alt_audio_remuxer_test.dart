import 'package:dart_cast/src/core/ts_alt_audio_remuxer.dart';
import 'package:test/test.dart';

import 'ts_fixtures.dart';

void main() {
  test('keeps a PCR that the source carries on its own PID', () {
    final out =
        TsAltAudioRemuxer.mux(
          videoSegment: tsVideoSegment(90000),
          audioSegment: tsAudioSegment(90000),
        ).bytes;
    // PMT is the second packet; PCR_PID sits at section offset 8-9.
    final pmt = out.sublist(188, 376);
    final pcrPid = ((pmt[5 + 8] & 0x1F) << 8) | pmt[5 + 9];
    expect(pcrPid, 0x1FF);
    final pcrPackets = [
      for (var i = 0; i < out.length ~/ 188; i++)
        if (tsPid(out, i) == 0x1FF) i,
    ];
    expect(pcrPackets, hasLength(4));
    expect(out[pcrPackets.first * 188 + 5] & 0x10, 0x10); // PCR flag kept
  });

  test('interleaves audio and video by decode time', () {
    final out =
        TsAltAudioRemuxer.mux(
          videoSegment: tsVideoSegment(90000),
          audioSegment: tsAudioSegment(90000),
        ).bytes;
    final pids = [for (var i = 2; i < out.length ~/ 188; i++) tsPid(out, i)];
    // Audio must not all trail the video.
    final firstAudio = pids.indexOf(0x101);
    final lastVideo = pids.lastIndexOf(0x100);
    expect(firstAudio, lessThan(lastVideo));
    // Audio frame at t=0 comes before the second video frame (t=3600).
    final secondVideoPes = pids.indexOf(0x100, pids.indexOf(0x100) + 2);
    expect(firstAudio, lessThan(secondVideoPes));
  });

  test('continuity counters run on across segments sharing a state', () {
    final continuity = TsMuxContinuity();
    final first =
        TsAltAudioRemuxer.mux(
          videoSegment: tsVideoSegment(90000),
          audioSegment: tsAudioSegment(90000),
          continuity: continuity,
        ).bytes;
    final second =
        TsAltAudioRemuxer.mux(
          videoSegment: tsVideoSegment(90000 + 14400),
          audioSegment: tsAudioSegment(90000 + 13440),
          continuity: continuity,
        ).bytes;

    int lastCc(List<int> bytes, int pid) {
      var cc = -1;
      for (var i = 0; i < bytes.length ~/ 188; i++) {
        if (tsPid(bytes, i) == pid) cc = tsCc(bytes, i);
      }
      return cc;
    }

    int firstCc(List<int> bytes, int pid) {
      for (var i = 0; i < bytes.length ~/ 188; i++) {
        if (tsPid(bytes, i) == pid) return tsCc(bytes, i);
      }
      return -1;
    }

    for (final pid in [0x000, tsPmtPid, 0x100, 0x101]) {
      expect(
        firstCc(second, pid),
        (lastCc(first, pid) + 1) & 0x0F,
        reason: 'PID 0x${pid.toRadixString(16)}',
      );
    }
  });

  group('trimAudioToVideo', () {
    // PES start times of one PID in a muxed output, in order.
    List<int> pesTimes(List<int> out, int pid) => [
      for (var i = 0; i < out.length ~/ 188; i++)
        if (tsPid(out, i) == pid && (out[i * 188 + 1] & 0x40) != 0)
          tsPesTime(out, i),
    ];

    test('keeps only audio inside the video segment window', () {
      // Video frames 90000..104400 (4 x 3600); audio from 80000, every
      // 1920, 20 frames → 80000..116480.
      final out =
          TsAltAudioRemuxer.mux(
            videoSegment: tsVideoSegment(90000),
            audioSegment: tsAudioSegment(80000, frames: 20),
            trimAudioToVideo: true,
            videoDurationSec: 14400 / 90000,
          ).bytes;
      final audio = pesTimes(out, 0x101);
      expect(audio, isNotEmpty);
      expect(audio.first, greaterThanOrEqualTo(90000));
      expect(audio.last, lessThan(90000 + 14400));
    });

    test('consecutive windows emit each audio frame exactly once', () {
      // Two 0.16 s video segments; one audio segment covering both, and
      // beyond, handed to each (as overlap pairing does).
      final audioSource = tsAudioSegment(90000, frames: 20);
      final first =
          TsAltAudioRemuxer.mux(
            videoSegment: tsVideoSegment(90000),
            audioSegment: audioSource,
            trimAudioToVideo: true,
            videoDurationSec: 14400 / 90000,
          ).bytes;
      final second =
          TsAltAudioRemuxer.mux(
            videoSegment: tsVideoSegment(90000 + 14400),
            audioSegment: audioSource,
            trimAudioToVideo: true,
            videoDurationSec: null, // last segment: no end bound
          ).bytes;
      final all = [...pesTimes(first, 0x101), ...pesTimes(second, 0x101)];
      expect(all.toSet().length, all.length, reason: 'no frame twice');
      expect(all, orderedEquals([...all]..sort()));
      expect(all, hasLength(20), reason: 'no frame lost');
    });

    test('without trimming every audio packet is kept (default)', () {
      final out =
          TsAltAudioRemuxer.mux(
            videoSegment: tsVideoSegment(90000),
            audioSegment: tsAudioSegment(80000, frames: 20),
          ).bytes;
      expect(pesTimes(out, 0x101), hasLength(20));
    });
  });
}
