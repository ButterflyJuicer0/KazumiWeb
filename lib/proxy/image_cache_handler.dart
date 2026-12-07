import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:shelf/shelf.dart';

import 'package:kazumi_web/logger.dart';
import 'package:kazumi_web/services/network/proxy_utils.dart';
import 'package:kazumi_web/services/storage/storage.dart';

/// 处理 `/api/image?url=<Bangumi 图片地址>`：由服务端代取封面/头像并落盘缓存。
///
/// 背景：Web 端原先让浏览器自己去 wsrv.nl 取图。手机在外网（经 VPN 回家）
/// 访问时取图只能裸连境外镜像，每张约 1 秒且无法复用；改由服务端取一次、
/// 缓存到磁盘后，浏览器只和本服务通信。
///
/// 安全边界：只接受 Bangumi 图床地址（与 web 端 bangumiImageUrl 的判定
/// 一致），不是任意 URL 代理。
class ImageCacheHandler {
  ImageCacheHandler({
    required this.cacheDir,
    HttpClient? httpClient,
    Uri Function(Uri target)? upstreamBuilder,
  })  : _httpClient = httpClient ?? HttpClient(),
        _upstreamBuilder = upstreamBuilder ?? mirrorUrl {
    _httpClient.connectionTimeout = const Duration(seconds: 10);
    _httpClient.idleTimeout = const Duration(seconds: 15);
    _httpClient.findProxy = (_) => _proxyDirective();
  }

  final Directory cacheDir;
  final HttpClient _httpClient;
  final Uri Function(Uri target) _upstreamBuilder;

  /// 单张图片上限，超过视为异常响应，不缓存。
  static const int maxImageBytes = 8 * 1024 * 1024;

  /// 缓存目录总量上限，启动时按最旧优先清理到此值以下。
  static const int maxCacheBytes = 300 * 1024 * 1024;

  /// 缓存有效期。封面地址带内容哈希基本不变，api.bgm.tv 的 image 接口
  /// 可能换图，统一给一个月。
  static const Duration cacheTtl = Duration(days: 30);

  /// 浏览器侧缓存时长（秒）。
  static const int browserMaxAge = 7 * 24 * 3600;

  /// 同时向上游取图的最大并发，时间表页一次会请求上百张。
  static const int maxConcurrentFetches = 8;

  static const Duration _fetchTimeout = Duration(seconds: 20);

  final Map<String, Future<_CachedImage?>> _inFlight = {};
  final List<Completer<void>> _waiters = [];
  int _active = 0;

  static String _proxyDirective() {
    // findProxy 内抛出的异常会变成连接失败，设置不可用时按直连兜底。
    try {
      final bool enable = GStorage.getSetting(SettingsKeys.proxyEnable);
      if (!enable) return 'DIRECT';
      final parsed =
          ProxyUtils.parseProxyUrl(GStorage.getSetting(SettingsKeys.proxyUrl));
      if (parsed == null) return 'DIRECT';
      return 'PROXY ${parsed.$1}:${parsed.$2}';
    } catch (_) {
      return 'DIRECT';
    }
  }

  /// 仅放行 Bangumi 图床：lain.bgm.tv 任意路径，以及
  /// `api.bgm.tv/v0/{subjects|characters|persons}/<id>/image`。
  static Uri? allowedTarget(String raw) {
    final Uri uri;
    try {
      uri = Uri.parse(raw.trim());
    } catch (_) {
      return null;
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    if (uri.userInfo.isNotEmpty || (uri.hasPort && uri.port != 443 && uri.port != 80)) {
      return null;
    }
    final host = uri.host.toLowerCase();
    if (host == 'lain.bgm.tv') return uri;
    if (host == 'api.bgm.tv') {
      final seg = uri.pathSegments.where((s) => s.isNotEmpty).toList();
      const kinds = {'subjects', 'characters', 'persons'};
      if (seg.length == 4 &&
          seg[0] == 'v0' &&
          kinds.contains(seg[1]) &&
          RegExp(r'^\d+$').hasMatch(seg[2]) &&
          seg[3] == 'image') {
        return uri;
      }
    }
    return null;
  }

  /// 与 web 端一致的 wsrv.nl 镜像地址。
  static Uri mirrorUrl(Uri target) {
    final query = <String, String>{
      'url': target.host + target.path + (target.hasQuery ? '?${target.query}' : ''),
    };
    if (target.path.toLowerCase().endsWith('.gif')) query['n'] = '-1';
    return Uri.https('wsrv.nl', '/', query);
  }

  Future<Response> handle(Request request) async {
    final raw = request.url.queryParameters['url'] ?? '';
    final target = allowedTarget(raw);
    if (target == null) {
      return Response(
        400,
        body: 'unsupported image url',
        headers: {'content-type': 'text/plain; charset=utf-8'},
      );
    }

    final key = sha1.convert(utf8.encode(target.toString())).toString();
    _CachedImage? image;
    try {
      image = await (_inFlight[key] ??= _load(key, target).whenComplete(() {
        _inFlight.remove(key);
      }));
    } catch (e) {
      logWarn('ImageCacheHandler: failed for ${target.host}${target.path}', e);
    }

    if (image == null) {
      // 取图失败时退回旧行为：让浏览器自己去镜像取，不比改动前更差。
      return Response.found(
        mirrorUrl(target).toString(),
        headers: {'cache-control': 'no-store'},
      );
    }
    return Response.ok(
      image.bytes,
      headers: {
        'content-type': image.contentType,
        'content-length': image.bytes.length.toString(),
        'cache-control': 'public, max-age=$browserMaxAge',
      },
    );
  }

  File _bodyFile(String key) =>
      File('${cacheDir.path}${Platform.pathSeparator}$key.img');
  File _typeFile(String key) =>
      File('${cacheDir.path}${Platform.pathSeparator}$key.type');

  Future<_CachedImage?> _load(String key, Uri target) async {
    final cached = await _readCache(key);
    if (cached != null) return cached;

    await _acquire();
    try {
      final fetched = await _fetch(target);
      if (fetched == null) return null;
      await _writeCache(key, fetched);
      return fetched;
    } finally {
      _release();
    }
  }

  Future<_CachedImage?> _readCache(String key) async {
    try {
      final body = _bodyFile(key);
      final type = _typeFile(key);
      if (!await body.exists() || !await type.exists()) return null;
      final age = DateTime.now().difference(await body.lastModified());
      if (age > cacheTtl) return null;
      final contentType = (await type.readAsString()).trim();
      if (!contentType.startsWith('image/')) return null;
      final bytes = await body.readAsBytes();
      if (bytes.isEmpty) return null;
      return _CachedImage(bytes, contentType);
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeCache(String key, _CachedImage image) async {
    try {
      await cacheDir.create(recursive: true);
      // 先写临时文件再改名，避免并发读到半截文件。
      final tmp = File('${_bodyFile(key).path}.tmp');
      await tmp.writeAsBytes(image.bytes, flush: true);
      await _typeFile(key).writeAsString(image.contentType, flush: true);
      await tmp.rename(_bodyFile(key).path);
    } catch (e) {
      logWarn('ImageCacheHandler: cache write failed', e);
    }
  }

  Future<_CachedImage?> _fetch(Uri target) async {
    final upstream = _upstreamBuilder(target);
    final req = await _httpClient.getUrl(upstream).timeout(_fetchTimeout);
    req.headers.set(HttpHeaders.acceptHeader, 'image/*,*/*;q=0.8');
    req.followRedirects = true;
    req.maxRedirects = 5;
    final res = await req.close().timeout(_fetchTimeout);

    final contentType = res.headers.contentType?.mimeType.toLowerCase() ?? '';
    if (res.statusCode != HttpStatus.ok || !contentType.startsWith('image/')) {
      await res.drain<void>().timeout(_fetchTimeout, onTimeout: () {});
      logWarn(
          'ImageCacheHandler: upstream ${upstream.host} answered ${res.statusCode} "$contentType"');
      return null;
    }

    final builder = BytesBuilder(copy: false);
    await for (final chunk in res.timeout(_fetchTimeout)) {
      builder.add(chunk);
      if (builder.length > maxImageBytes) {
        logWarn('ImageCacheHandler: image over $maxImageBytes bytes, dropped');
        return null;
      }
    }
    final bytes = builder.takeBytes();
    if (bytes.isEmpty) return null;
    return _CachedImage(bytes, contentType);
  }

  Future<void> _acquire() async {
    if (_active < maxConcurrentFetches) {
      _active++;
      return;
    }
    final waiter = Completer<void>();
    _waiters.add(waiter);
    await waiter.future;
  }

  void _release() {
    if (_waiters.isNotEmpty) {
      // 名额直接移交给下一个等待者，_active 不变。
      _waiters.removeAt(0).complete();
    } else {
      _active--;
    }
  }

  /// 启动时调用：删除过期文件，并把目录总量压到 [maxCacheBytes] 以下。
  Future<void> prune() async {
    try {
      if (!await cacheDir.exists()) return;
      final now = DateTime.now();
      final bodies = <({File file, DateTime modified, int size})>[];
      await for (final entity in cacheDir.list()) {
        if (entity is! File) continue;
        final path = entity.path;
        if (path.endsWith('.tmp')) {
          await _deleteQuietly(entity);
        } else if (path.endsWith('.img')) {
          final stat = await entity.stat();
          bodies.add((file: entity, modified: stat.modified, size: stat.size));
        }
      }
      bodies.sort((a, b) => a.modified.compareTo(b.modified));
      var total = bodies.fold<int>(0, (sum, e) => sum + e.size);
      for (final entry in bodies) {
        final expired = now.difference(entry.modified) > cacheTtl;
        if (!expired && total <= maxCacheBytes) break;
        await _deleteQuietly(entry.file);
        final typePath =
            '${entry.file.path.substring(0, entry.file.path.length - 4)}.type';
        await _deleteQuietly(File(typePath));
        total -= entry.size;
      }
    } catch (e) {
      logWarn('ImageCacheHandler: prune failed', e);
    }
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  void close() {
    _httpClient.close(force: true);
  }
}

class _CachedImage {
  const _CachedImage(this.bytes, this.contentType);

  final Uint8List bytes;
  final String contentType;
}
