// /api/image：服务端代取 Bangumi 图片并落盘缓存。
// 覆盖：地址白名单、首次取图后命中缓存、并发去重、上游异常时退回镜像跳转。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shelf/shelf.dart' as shelf;

import 'package:kazumi_web/proxy/image_cache_handler.dart';

// 最小的合法 PNG 文件头即可，处理器不解析图片内容。
const _png = <int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3, 4];

shelf.Request _imageRequest(String target) => shelf.Request(
      'GET',
      Uri.parse('http://localhost/api/image')
          .replace(queryParameters: {'url': target}),
    );

Future<List<int>> _body(shelf.Response response) async {
  final bytes = <int>[];
  await for (final chunk in response.read()) {
    bytes.addAll(chunk);
  }
  return bytes;
}

void main() {
  group('allowedTarget', () {
    test('accepts Bangumi image hosts only', () {
      expect(
          ImageCacheHandler.allowedTarget(
              'https://lain.bgm.tv/r/400/pic/cover/l/17/c7/1_x.jpg'),
          isNotNull);
      expect(
          ImageCacheHandler.allowedTarget(
              'https://api.bgm.tv/v0/subjects/554779/image?type=large'),
          isNotNull);
      expect(
          ImageCacheHandler.allowedTarget(
              'https://api.bgm.tv/v0/characters/12/image'),
          isNotNull);
    });

    test('rejects everything else', () {
      for (final url in [
        '',
        'not a url',
        'ftp://lain.bgm.tv/a.jpg',
        'https://example.com/a.jpg',
        'https://lain.bgm.tv.evil.example/a.jpg',
        'https://user@lain.bgm.tv/a.jpg',
        'https://lain.bgm.tv:8443/a.jpg',
        'https://api.bgm.tv/v0/subjects/554779',
        'https://api.bgm.tv/v0/users/1/image',
        'https://api.bgm.tv/v0/subjects/abc/image',
        'http://127.0.0.1:8333/api/settings',
      ]) {
        expect(ImageCacheHandler.allowedTarget(url), isNull, reason: url);
      }
    });
  });

  test('mirrorUrl matches the web client format', () {
    final jpg = ImageCacheHandler.mirrorUrl(
        Uri.parse('https://lain.bgm.tv/pic/cover/l/a.jpg'));
    expect(jpg.host, 'wsrv.nl');
    expect(jpg.queryParameters['url'], 'lain.bgm.tv/pic/cover/l/a.jpg');
    expect(jpg.queryParameters.containsKey('n'), isFalse);

    final gif = ImageCacheHandler.mirrorUrl(
        Uri.parse('https://lain.bgm.tv/pic/a.GIF?x=1'));
    expect(gif.queryParameters['url'], 'lain.bgm.tv/pic/a.GIF?x=1');
    expect(gif.queryParameters['n'], '-1');
  });

  group('handle', () {
    late HttpServer upstream;
    late Directory cacheDir;
    late ImageCacheHandler handler;
    late int upstreamHits;
    late int upstreamStatus;
    late String upstreamType;
    late int dropFirst;

    setUp(() async {
      upstreamHits = 0;
      upstreamStatus = HttpStatus.ok;
      upstreamType = 'image/png';
      dropFirst = 0;
      upstream = await HttpServer.bind('127.0.0.1', 0);
      upstream.listen((req) async {
        upstreamHits++;
        if (upstreamHits <= dropFirst) {
          // 模拟连接被中途掐断：不回任何响应直接断开
          final socket = await req.response.detachSocket(writeHeaders: false);
          socket.destroy();
          return;
        }
        // 留出时间让并发请求在首个响应返回前到达
        await Future<void>.delayed(const Duration(milliseconds: 50));
        req.response.statusCode = upstreamStatus;
        req.response.headers.set('content-type', upstreamType);
        req.response.add(_png);
        await req.response.close();
      });
      cacheDir = await Directory.systemTemp.createTemp('kazumi_img_test');
      handler = ImageCacheHandler(
        cacheDir: cacheDir,
        upstreamBuilder: (target) => Uri.parse(
            'http://127.0.0.1:${upstream.port}/${target.host}${target.path}'),
      );
    });

    tearDown(() async {
      handler.close();
      await upstream.close(force: true);
      await cacheDir.delete(recursive: true);
    });

    test('rejects a non-Bangumi url without touching upstream', () async {
      final res = await handler.handle(_imageRequest('https://example.com/a.png'));
      expect(res.statusCode, 400);
      expect(upstreamHits, 0);
    });

    test('fetches once, then serves from the disk cache', () async {
      const target = 'https://lain.bgm.tv/pic/cover/l/a.png';

      final first = await handler.handle(_imageRequest(target));
      expect(first.statusCode, 200);
      expect(first.headers['content-type'], 'image/png');
      expect(first.headers['cache-control'], contains('max-age='));
      expect(await _body(first), _png);
      expect(upstreamHits, 1);

      final second = await handler.handle(_imageRequest(target));
      expect(second.statusCode, 200);
      expect(await _body(second), _png);
      expect(upstreamHits, 1);

      // 换一个处理器实例（模拟重启）仍然命中磁盘缓存
      final restarted = ImageCacheHandler(
        cacheDir: cacheDir,
        upstreamBuilder: (target) =>
            Uri.parse('http://127.0.0.1:${upstream.port}/unused'),
      );
      addTearDown(restarted.close);
      final third = await restarted.handle(_imageRequest(target));
      expect(third.statusCode, 200);
      expect(await _body(third), _png);
      expect(upstreamHits, 1);
    });

    test('concurrent requests for one image share a single fetch', () async {
      const target = 'https://lain.bgm.tv/pic/cover/l/b.png';
      final results = await Future.wait(
          List.generate(5, (_) => handler.handle(_imageRequest(target))));
      expect(results.map((r) => r.statusCode), everyElement(200));
      expect(upstreamHits, 1);
    });

    test('falls back to a mirror redirect when upstream fails', () async {
      upstreamStatus = HttpStatus.badGateway;
      const target = 'https://lain.bgm.tv/pic/cover/l/c.png';
      final res = await handler.handle(_imageRequest(target));
      expect(res.statusCode, 302);
      expect(res.headers['location'], startsWith('https://wsrv.nl/?url='));
      expect(res.headers['cache-control'], 'no-store');

      // 失败不落盘：上游恢复后能重新取到
      upstreamStatus = HttpStatus.ok;
      final retry = await handler.handle(_imageRequest(target));
      expect(retry.statusCode, 200);
      expect(upstreamHits, 2);
    });

    test('retries once when the connection is dropped', () async {
      dropFirst = 1;
      final res = await handler
          .handle(_imageRequest('https://lain.bgm.tv/pic/cover/l/f.png'));
      expect(res.statusCode, 200);
      expect(await _body(res), _png);
      expect(upstreamHits, 2);
    });

    test('gives up after the second dropped connection', () async {
      dropFirst = 2;
      final res = await handler
          .handle(_imageRequest('https://lain.bgm.tv/pic/cover/l/g.png'));
      expect(res.statusCode, 302);
      expect(upstreamHits, 2);
    });

    test('does not cache a non-image response', () async {
      upstreamType = 'text/html';
      final res = await handler
          .handle(_imageRequest('https://lain.bgm.tv/pic/cover/l/d.png'));
      expect(res.statusCode, 302);
      expect(cacheDir.listSync().where((e) => e.path.endsWith('.img')), isEmpty);
    });

    test('prune removes expired and stray temp files', () async {
      const target = 'https://lain.bgm.tv/pic/cover/l/e.png';
      await handler.handle(_imageRequest(target));
      final img = cacheDir
          .listSync()
          .whereType<File>()
          .firstWhere((f) => f.path.endsWith('.img'));
      final stray = File('${cacheDir.path}${Platform.pathSeparator}x.img.tmp')
        ..writeAsBytesSync(_png);

      await handler.prune();
      expect(img.existsSync(), isTrue);
      expect(stray.existsSync(), isFalse);

      img.setLastModifiedSync(DateTime.now()
          .subtract(ImageCacheHandler.cacheTtl + const Duration(days: 1)));
      await handler.prune();
      expect(img.existsSync(), isFalse);
      expect(cacheDir.listSync().where((e) => e.path.endsWith('.type')), isEmpty);
    });
  });
}
