import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:apexduanju/player/episode_head_cache.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late HttpServer origin;
  late Uint8List media;
  late List<String?> upstreamRanges;
  late bool supportsRanges;
  late bool validMp4;
  late bool changeRepresentation;
  Completer<void>? gate;

  setUp(() async {
    upstreamRanges = <String?>[];
    supportsRanges = true;
    validMp4 = true;
    changeRepresentation = false;
    gate = null;
    media = Uint8List(EpisodeHeadCache.maxBytes + 128)
      ..setRange(4, 8, 'ftyp'.codeUnits)
      ..setRange(EpisodeHeadCache.maxBytes - 2, EpisodeHeadCache.maxBytes + 2, [
        1,
        2,
        3,
        4,
      ]);
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      upstreamRanges.add(range);
      await gate?.future;
      if (!supportsRanges) {
        await request.response.close();
        return;
      }
      final parts = range!.substring(6).split('-');
      final start = int.parse(parts[0]);
      final end = int.parse(parts[1]);
      final response = request.response;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.etagHeader,
        changeRepresentation ? '"new"' : '"test"',
      );
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${media.length}',
      );
      if (!validMp4) media[4] = 0;
      response.add(Uint8List.sublistView(media, start, end + 1));
      await response.close();
    });
  });

  tearDown(() async => origin.close(force: true));

  EpisodeHeadCache createCache() {
    final cache = EpisodeHeadCache(
      Uri.parse('http://127.0.0.1:${origin.port}/episode'),
    );
    addTearDown(cache.close);
    return cache;
  }

  test(
    'serves the downloaded bytes and requests only the missing tail',
    () async {
      final cache = createCache();
      await cache.prepare();
      final uri = cache.playableUri!;
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final head = await (await client.headUrl(uri)).close();
      expect(head.contentLength, media.length);
      await head.drain<void>();

      final prefix = await client.getUrl(uri);
      prefix.headers.set(HttpHeaders.rangeHeader, 'bytes=4-7');
      final prefixResponse = await prefix.close();
      expect(prefixResponse.statusCode, HttpStatus.partialContent);
      expect(
        await prefixResponse.expand((part) => part).toList(),
        'ftyp'.codeUnits,
      );
      expect(upstreamRanges, hasLength(1));

      const boundary = EpisodeHeadCache.maxBytes;
      final request = await client.getUrl(uri);
      request.headers.set(
        HttpHeaders.rangeHeader,
        'bytes=${boundary - 2}-${boundary + 1}',
      );
      final response = await request.close();
      expect(await response.expand((part) => part).toList(), [1, 2, 3, 4]);
      expect(upstreamRanges, [
        'bytes=0-${boundary - 1}',
        'bytes=$boundary-${boundary + 1}',
      ]);

      changeRepresentation = true;
      final changed = await client.getUrl(uri);
      changed.headers.set(
        HttpHeaders.rangeHeader,
        'bytes=${boundary - 2}-${boundary + 1}',
      );
      final changedResponse = await changed.close();
      await expectLater(
        changedResponse.drain<void>(),
        throwsA(isA<HttpException>()),
      );
    },
  );

  test('falls back when the origin does not support byte ranges', () async {
    supportsRanges = false;
    final cache = createCache();
    await cache.prepare();
    expect(cache.playableUri, isNull);
  });

  test('does not serve a non-MP4 payload', () async {
    validMp4 = false;
    final cache = createCache();
    await cache.prepare();
    expect(cache.playableUri, isNull);
  });

  test('closing during a download does not leave a listener', () async {
    gate = Completer<void>();
    final cache = createCache();
    final preparing = cache.prepare();
    await cache.close();
    gate!.complete();
    await preparing;
    expect(cache.playableUri, isNull);
  });
}
