import 'dart:convert';
import 'package:dio/dio.dart';

import '../models/media_info.dart';
import '../models/media_platform.dart';

class PixivUgoiraMeta {
  final String zipUrl;
  final List<PixivUgoiraFrame> frames;
  final int totalDurationMs;

  const PixivUgoiraMeta({
    required this.zipUrl,
    required this.frames,
    required this.totalDurationMs,
  });
}

class DirectExtractors {
  static const String _mobileSafariUa =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_6 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 '
      'Mobile/15E148 Safari/604.1';

  static const String _desktopChromeUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  static const Map<String, String> pixivHeaders = {
    'User-Agent': _desktopChromeUa,
    'Referer': 'https://www.pixiv.net/',
  };

  final Dio _dio;

  DirectExtractors({Dio? dio})
      : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 20),
                receiveTimeout: const Duration(seconds: 45),
                sendTimeout: const Duration(seconds: 20),
                validateStatus: (status) => status != null && status < 500,
              ),
            );

  // ===========================================================================
  // PIXIV: Single Artwork (R-18, Ugoira, multi-page!) & Profile / Bookmarks Bulk
  // ===========================================================================

  /// Extracts Pixiv cookies from a Netscape `cookies.txt` string or raw `PHPSESSID=...` input
  /// and merges them with WebView's live cookie header.
  static String mergePixivCookies({
    String cookieHeader = '',
    String customCookies = '',
  }) {
    final map = <String, String>{};

    void parsePair(String raw) {
      final eq = raw.indexOf('=');
      if (eq <= 0) return;
      final k = raw.substring(0, eq).trim();
      final v = raw.substring(eq + 1).trim();
      if (k.isNotEmpty && v.isNotEmpty) {
        map[k] = v;
      }
    }

    // 1. Parse optional custom cookies (Netscape format OR raw `PHPSESSID=...` pairs)
    if (customCookies.trim().isNotEmpty) {
      for (final rawLine in customCookies.split(RegExp(r'\r?\n'))) {
        final line = rawLine.trim();
        if (line.isEmpty || line.startsWith('#')) continue;
        final cols = line.split('\t');
        if (cols.length >= 7) {
          final domain = cols[0].toLowerCase();
          if (domain.contains('pixiv.net')) {
            final name = cols[5].trim();
            final value = cols[6].trim();
            if (name.isNotEmpty && value.isNotEmpty) {
              map[name] = value;
            }
          }
        } else if (line.contains('PHPSESSID=') || line.contains('device_token=')) {
          for (final part in line.split(';')) {
            parsePair(part.trim());
          }
        }
      }
    }

    // 2. Overlay live Android WebView cookies (most recent session wins!)
    if (cookieHeader.trim().isNotEmpty) {
      for (final part in cookieHeader.split(';')) {
        parsePair(part.trim());
      }
    }

    return map.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// Builds clean headers for downloading binary media (images & Ugoira ZIPs) from `i.pximg.net`.
  static Map<String, String> buildPixivCdnHeaders({
    String cookieHeader = '',
    String customCookies = '',
  }) {
    final mergedCookie = mergePixivCookies(
      cookieHeader: cookieHeader,
      customCookies: customCookies,
    );
    return <String, String>{
      ...pixivHeaders,
      'Accept': '*/*',
      if (mergedCookie.isNotEmpty) 'Cookie': mergedCookie,
    };
  }

  /// Builds full browser-equivalent Pixiv Ajax API headers including `Cookie` and `x-user-id`.
  static Map<String, String> buildPixivHeaders({
    String cookieHeader = '',
    String customCookies = '',
  }) {
    final mergedCookie = mergePixivCookies(
      cookieHeader: cookieHeader,
      customCookies: customCookies,
    );
    final headers = <String, String>{
      ...pixivHeaders,
      'Accept': 'application/json',
      'Origin': 'https://www.pixiv.net',
    };
    if (mergedCookie.isNotEmpty) {
      headers['Cookie'] = mergedCookie;
      final uidMatch =
          RegExp(r'(?:^|;\s*)PHPSESSID=(\d+)_').firstMatch(mergedCookie);
      if (uidMatch != null) {
        headers['x-user-id'] = uidMatch.group(1)!;
      }
    }
    return headers;
  }

  Future<MediaInfo?> extractPixiv(
    String url, {
    String cookieHeader = '',
    String customCookies = '',
  }) async {
    final headers = buildPixivHeaders(
      cookieHeader: cookieHeader,
      customCookies: customCookies,
    );

    // 1. Check if artwork link
    final illustId = _extractPixivIllustId(url);
    if (illustId != null) {
      return _extractPixivArtwork(url, illustId, headers);
    }

    // 2. Check if user bookmarks or user profile link / username search
    String? userId = _extractPixivUserId(url);
    if (userId == null) {
      final uri = Uri.tryParse(url);
      final nick = uri?.queryParameters['nick']?.trim();
      if (nick != null && nick.isNotEmpty) {
        userId = await _findPixivUserIdByName(nick, headers);
      }
    }
    if (userId != null) {
      if (url.toLowerCase().contains('/bookmarks')) {
        final bmInfo = await _extractPixivUserBookmarks(url, userId, headers);
        if (bmInfo != null) return bmInfo;
      }
      return _extractPixivUserProfile(url, userId, headers);
    }

    // 3. Direct i.pximg.net image URL
    if (url.toLowerCase().contains('pximg.net')) {
      final ext = _guessImageExt(url);
      final item = SelectableMediaItem(
        id: 'pximg_0',
        title: 'Pixiv Image',
        thumbnailUrl: url,
        directUrl: url,
        extension: ext,
        kind: MediaKind.image,
        engine: DownloadEngine.directHttp,
        headers: headers,
        badgeLabel: 'Foto 1',
      );
      return MediaInfo(
        originalUrl: url,
        platform: MediaPlatform.pixiv,
        title: 'Pixiv Image',
        author: 'Pixiv',
        thumbnailUrl: url,
        thumbnailHeaders: headers,
        extractorLabel: 'Pixiv Direct',
        selectableItems: [item],
        options: [
          MediaFormatOption(
            id: 'pximg_dl',
            label: 'Foto Original',
            subtitle: ext.toUpperCase(),
            extension: ext,
            kind: MediaKind.image,
            engine: DownloadEngine.directHttp,
            directUrl: url,
            galleryUrls: [url],
            headers: headers,
          ),
        ],
      );
    }

    return null;
  }

  Future<MediaInfo?> _extractPixivArtwork(
    String originalUrl,
    String illustId,
    Map<String, String> headers,
  ) async {
    final hasSession =
        (headers['Cookie'] ?? '').contains('PHPSESSID=');
    try {
      final infoRes = await _dio.get<dynamic>(
        'https://www.pixiv.net/ajax/illust/$illustId?lang=en',
        options: Options(headers: headers),
      );
      final infoBody =
          infoRes.data is String ? jsonDecode(infoRes.data as String) : infoRes.data;
      if (infoBody is! Map) return null;
      if (infoBody['error'] == true) {
        final msg = infoBody['message']?.toString() ?? '';
        if (!hasSession) {
          throw Exception(
            'Karya Pixiv ini khusus member / R-18. Tekan "Login Browser Pixiv" dulu lalu coba lagi.',
          );
        }
        if (msg.toLowerCase().contains('r-18') ||
            msg.toLowerCase().contains('restrict') ||
            msg.toLowerCase().contains('age')) {
          throw Exception(
            'Akun Pixiv Anda belum mengaktifkan tampilan R-18. Buka Pengaturan Akun Pixiv → Viewing Restriction → aktifkan R-18, lalu ulangi.',
          );
        }
        return null;
      }

      final meta = infoBody['body'] as Map?;
      if (meta == null) return null;

      final title = (meta['illustTitle']?.toString() ??
              meta['title']?.toString() ??
              'Pixiv_$illustId')
          .trim();
      final author = (meta['userName']?.toString() ??
              meta['userAccount']?.toString() ??
              'Pixiv')
          .trim();
      final userId = meta['userId']?.toString().trim() ?? '';
      final profileUrl =
          userId.isNotEmpty ? 'https://www.pixiv.net/users/$userId' : null;
      final illustType =
          int.tryParse(meta['illustType']?.toString() ?? '') ?? 0;
      final xRestrict = int.tryParse(meta['xRestrict']?.toString() ?? '') ?? 0;
      final isR18 = xRestrict > 0;
      final r18Tag = xRestrict == 2 ? 'R-18G' : (xRestrict == 1 ? 'R-18' : '');
      final artworkTags = parsePixivTags(meta['tags']);

      // Check if Pixiv redacted original URLs because R-18 requires login / R-18 setting
      final metaUrls = meta['urls'] as Map?;
      final metaOrig = metaUrls?['original']?.toString() ?? '';
      final metaReg = metaUrls?['regular']?.toString() ?? '';
      final metaSmall = metaUrls?['small']?.toString() ??
          metaUrls?['thumb']?.toString() ??
          metaReg;

      // -----------------------------------------------------------------------
      // PIXIV UGOIRA (Animated illustration: illustType == 2)
      // -----------------------------------------------------------------------
      final cdnHeaders = <String, String>{
        ...pixivHeaders,
        'Accept': '*/*',
        if ((headers['Cookie'] ?? '').isNotEmpty) 'Cookie': headers['Cookie']!,
      };

      final isUgoiraArtwork = illustType == 2 ||
          metaOrig.toLowerCase().contains('_ugoira') ||
          metaReg.toLowerCase().contains('_ugoira');
      if (isUgoiraArtwork) {
        final ugoira = await _fetchPixivUgoiraMetaWithHeaders(illustId, headers);
        if (ugoira == null) {
          if (isR18 && !hasSession) {
            throw Exception(
              'Ugoira $r18Tag ini memerlukan login Pixiv. Tekan "Login Browser Pixiv" dulu lalu coba lagi.',
            );
          }
          if (isR18) {
            throw Exception(
              'Ugoira $r18Tag dibatasi akun Pixiv. Pastikan opsi R-18 sudah aktif di Pengaturan Akun Pixiv Anda.',
            );
          }
          throw Exception('Gagal memuat data frame animasi Ugoira Pixiv.');
        }

        final frameCount = ugoira.frames.length;
        final duration = ugoira.totalDurationMs > 0
            ? Duration(milliseconds: ugoira.totalDurationMs)
            : null;
        final ugoiraOptions = <MediaFormatOption>[
          MediaFormatOption(
            id: 'pixiv_ugoira_mp4',
            label: isR18 ? 'Video Ugoira HD ($r18Tag • MP4)' : 'Video Ugoira HD (MP4)',
            subtitle: 'MP4 • $frameCount frame • Konversi FFmpeg mulus',
            extension: 'mp4',
            kind: MediaKind.video,
            engine: DownloadEngine.directHttp,
            directUrl: ugoira.zipUrl,
            headers: cdnHeaders,
            isUgoira: true,
            ugoiraFrames: ugoira.frames,
          ),
          MediaFormatOption(
            id: 'pixiv_ugoira_gif',
            label: 'Animasi Ugoira (GIF)',
            subtitle: 'GIF Animasi • $frameCount frame',
            extension: 'gif',
            kind: MediaKind.image,
            engine: DownloadEngine.directHttp,
            directUrl: ugoira.zipUrl,
            headers: cdnHeaders,
            isUgoira: true,
            ugoiraFrames: ugoira.frames,
          ),
        ];

        final coverOrig = metaOrig.startsWith('http')
            ? metaOrig
            : (metaReg.startsWith('http') ? metaReg : '');
        if (coverOrig.isNotEmpty) {
          final coverExt = _guessImageExt(coverOrig);
          ugoiraOptions.add(
            MediaFormatOption(
              id: 'pixiv_ugoira_cover',
              label: 'Cover Statis (${coverExt.toUpperCase()})',
              subtitle: '1 gambar cover frame pertama',
              extension: coverExt,
              kind: MediaKind.image,
              engine: DownloadEngine.directHttp,
              directUrl: coverOrig,
              galleryUrls: [coverOrig],
              headers: cdnHeaders,
            ),
          );
        }

        return MediaInfo(
          originalUrl: originalUrl,
          platform: MediaPlatform.pixiv,
          title: title,
          author: author,
          thumbnailUrl: metaSmall.startsWith('http') ? metaSmall : (coverOrig.isNotEmpty ? coverOrig : null),
          thumbnailHeaders: cdnHeaders,
          duration: duration,
          extractorLabel: isR18 ? 'Pixiv Ugoira ($r18Tag)' : 'Pixiv Ugoira Engine',
          options: ugoiraOptions,
          creatorProfileUrl: profileUrl,
          tags: artworkTags,
        );
      }

      // -----------------------------------------------------------------------
      // PIXIV ILLUSTRATION / MANGA (All ages, R-18 & R-18G)
      // -----------------------------------------------------------------------
      final pagesRes = await _dio.get<dynamic>(
        'https://www.pixiv.net/ajax/illust/$illustId/pages?lang=en',
        options: Options(headers: headers),
      );
      final pagesBody = pagesRes.data is String
          ? jsonDecode(pagesRes.data as String)
          : pagesRes.data;

      final items = <SelectableMediaItem>[];
      final fullUrls = <String>[];

      if (pagesBody is Map && pagesBody['error'] != true && pagesBody['body'] is List) {
        final pages = pagesBody['body'] as List;
        for (int i = 0; i < pages.length; i++) {
          final page = pages[i];
          if (page is! Map) continue;
          final urls = page['urls'] as Map?;
          final orig = urls?['original']?.toString() ??
              urls?['regular']?.toString() ??
              '';
          final thumb = urls?['small']?.toString() ??
              urls?['thumb_mini']?.toString() ??
              orig;
          if (!orig.startsWith('http')) continue;
          fullUrls.add(orig);
          final ext = _guessImageExt(orig);
          items.add(
            SelectableMediaItem(
              id: 'pixiv_${illustId}_p$i',
              title: pages.length > 1 ? '$title (Hal ${i + 1})' : title,
              thumbnailUrl: thumb,
              directUrl: orig,
              extension: ext,
              kind: MediaKind.image,
              engine: DownloadEngine.directHttp,
              headers: headers,
              badgeLabel: isR18 && pages.length == 1
                  ? r18Tag
                  : 'Hal ${i + 1}',
              author: author,
            ),
          );
        }
      }

      // Fallback to meta.urls.original if /pages returned empty
      if (items.isEmpty) {
        final orig = metaOrig.startsWith('http')
            ? metaOrig
            : (metaReg.startsWith('http') ? metaReg : '');
        if (orig.startsWith('http')) {
          fullUrls.add(orig);
          final ext = _guessImageExt(orig);
          items.add(
            SelectableMediaItem(
              id: 'pixiv_${illustId}_p0',
              title: title,
              thumbnailUrl: metaSmall.startsWith('http') ? metaSmall : orig,
              directUrl: orig,
              extension: ext,
              kind: MediaKind.image,
              engine: DownloadEngine.directHttp,
              headers: headers,
              badgeLabel: isR18 ? r18Tag : 'Foto 1',
              author: author,
            ),
          );
        }
      }

      if (items.isEmpty) {
        if (isR18 && !hasSession) {
          throw Exception(
            'Karya $r18Tag Pixiv ini memerlukan login. Tekan "Login Browser Pixiv" di bawah lalu coba lagi.',
          );
        }
        if (isR18) {
          throw Exception(
            'Karya $r18Tag disembunyikan oleh pengaturan akun Pixiv Anda. Aktifkan "Viewing Restriction → R-18" di profil Pixiv lalu ulangi.',
          );
        }
        return null;
      }

      final firstExt = items.first.extension;
      return MediaInfo(
        originalUrl: originalUrl,
        platform: MediaPlatform.pixiv,
        title: title,
        author: author,
        thumbnailUrl: items.first.thumbnailUrl,
        thumbnailHeaders: headers,
        extractorLabel:
            isR18 ? 'Pixiv Original ($r18Tag)' : 'Pixiv Original Engine',
        selectableItems: items,
        creatorProfileUrl: profileUrl,
        tags: artworkTags,
        options: [
          MediaFormatOption(
            id: 'pixiv_all',
            label: items.length > 1
                ? 'Semua Halaman (${items.length} foto${isR18 ? ' • $r18Tag' : ''})'
                : (isR18 ? 'Gambar Original HD ($r18Tag)' : 'Gambar Original HD'),
            subtitle: '${firstExt.toUpperCase()} • Resolusi Asli Pixiv',
            extension: firstExt,
            kind: MediaKind.image,
            engine: DownloadEngine.directHttp,
            directUrl: fullUrls.first,
            galleryUrls: fullUrls,
            headers: headers,
          ),
        ],
      );
    } on Exception {
      rethrow;
    } catch (_) {
      return null;
    }
  }

  Future<MediaInfo?> _extractPixivUserProfile(
    String originalUrl,
    String userId,
    Map<String, String> headers,
  ) async {
    try {
      final profileRes = await _dio.get<dynamic>(
        'https://www.pixiv.net/ajax/user/$userId/profile/all?lang=en',
        options: Options(headers: headers),
      );
      final profileBody = profileRes.data is String
          ? jsonDecode(profileRes.data as String)
          : profileRes.data;
      if (profileBody is! Map || profileBody['error'] == true) return null;
      final body = profileBody['body'] as Map?;
      if (body == null) return null;

      final ids = <String>[];
      if (body['illusts'] is Map) {
        ids.addAll((body['illusts'] as Map).keys.map((e) => e.toString()));
      }
      if (body['manga'] is Map) {
        ids.addAll((body['manga'] as Map).keys.map((e) => e.toString()));
      }

      // Sort newest artwork ID first — ZERO limit anywhere!
      ids.sort((a, b) => (int.tryParse(b) ?? 0).compareTo(int.tryParse(a) ?? 0));
      if (ids.isEmpty) return null;

      const batchSize = 100;
      final batches = <List<String>>[];
      for (int start = 0; start < ids.length; start += batchSize) {
        final end = (start + batchSize > ids.length) ? ids.length : start + batchSize;
        batches.add(ids.sublist(start, end));
      }

      final allWorksMap = <String, Map>{};
      const concurrency = 3;
      for (int i = 0; i < batches.length; i += concurrency) {
        final group = batches.sublist(
          i,
          (i + concurrency > batches.length) ? batches.length : i + concurrency,
        );
        final groupResults = await Future.wait(
          group.map((batch) => _fetchPixivWorksBatch(userId, batch, headers)),
        );
        for (final wMap in groupResults) {
          allWorksMap.addAll(wMap);
        }
        if (i + concurrency < batches.length) {
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
      }

      String creatorName = 'Pixiv_$userId';
      for (final work in allWorksMap.values) {
        final uName = work['userName']?.toString().trim() ?? '';
        if (uName.isNotEmpty) {
          creatorName = uName;
          break;
        }
      }

      // Build items for 100% of IDs — includes normal, R-18, R-18G, AND Ugoira!
      final items = <SelectableMediaItem>[];
      for (final id in ids) {
        final work = allWorksMap[id];
        final workTitle =
            (work?['title']?.toString() ?? 'Pixiv_$id').trim();
        final thumb = work?['url']?.toString() ?? '';
        final pageCount = int.tryParse(work?['pageCount']?.toString() ?? '') ?? 0;
        final illustType =
            int.tryParse(work?['illustType']?.toString() ?? '') ?? 0;
        final xRestrict = int.tryParse(work?['xRestrict']?.toString() ?? '') ?? 0;
        final isUgoira = illustType == 2 ||
            thumb.toLowerCase().contains('_ugoira');
        final isR18 = xRestrict > 0;
        final workTags = parsePixivTags(work?['tags']);

        String badge;
        if (isUgoira) {
          badge = isR18 ? 'R-18 Ugoira' : 'Ugoira';
        } else if (isR18) {
          badge = pageCount > 1 ? 'R-18 • $pageCount Hal' : 'R-18';
        } else {
          badge = pageCount > 1
              ? '$pageCount Hal'
              : (pageCount == 1 ? '1 Hal' : 'Pixiv');
        }

        items.add(
          SelectableMediaItem(
            id: 'pixiv_work_$id',
            title: workTitle.isNotEmpty ? workTitle : 'Pixiv_$id',
            thumbnailUrl: thumb.startsWith('http') ? thumb : null,
            sourcePostUrl: 'https://www.pixiv.net/artworks/$id',
            extension: isUgoira ? 'mp4' : 'jpg',
            kind: isUgoira ? MediaKind.video : MediaKind.image,
            engine: DownloadEngine.directHttp,
            headers: headers,
            badgeLabel: badge,
            author: creatorName,
            pixivIllustId: id,
            isPixivUgoira: isUgoira,
            tags: workTags,
          ),
        );
      }

      if (items.isEmpty) return null;

      return MediaInfo(
        originalUrl: 'https://www.pixiv.net/users/$userId',
        platform: MediaPlatform.pixiv,
        title: 'Karya $creatorName (${items.length} karya)',
        author: creatorName,
        thumbnailUrl: items
            .map((e) => e.thumbnailUrl)
            .whereType<String>()
            .firstOrNull,
        thumbnailHeaders: headers,
        extractorLabel: 'Pixiv Profil Massal (R-18 & Ugoira)',
        options: const [],
        selectableItems: items,
        isBulkProfile: true,
        creatorProfileUrl: 'https://www.pixiv.net/users/$userId',
      );
    } catch (_) {
      return null;
    }
  }

  /// Fetches metadata for a batch of Pixiv work IDs with retry/backoff on 429
  /// and automatic halving if an oversized/invalid batch triggers HTTP 400.
  Future<Map<String, Map>> _fetchPixivWorksBatch(
    String userId,
    List<String> batch,
    Map<String, String> headers, {
    int depth = 0,
  }) async {
    if (batch.isEmpty) return const {};
    final queryIds = batch.map((id) => 'ids[]=$id').join('&');
    final endpoint =
        'https://www.pixiv.net/ajax/user/$userId/profile/illusts?$queryIds&work_category=illustManga&is_first_page=0&lang=en';

    for (int attempt = 0; attempt < 3; attempt++) {
      try {
        final worksRes = await _dio.get<dynamic>(
          endpoint,
          options: Options(headers: headers),
        );
        final status = worksRes.statusCode ?? 0;

        if (status == 429 || status >= 500) {
          await Future<void>.delayed(Duration(milliseconds: 500 * (attempt + 1)));
          continue;
        }

        if (status == 400 && batch.length > 10 && depth < 3) {
          final mid = batch.length ~/ 2;
          final left = await _fetchPixivWorksBatch(
            userId,
            batch.sublist(0, mid),
            headers,
            depth: depth + 1,
          );
          final right = await _fetchPixivWorksBatch(
            userId,
            batch.sublist(mid),
            headers,
            depth: depth + 1,
          );
          return {...left, ...right};
        }

        final worksBody = worksRes.data is String
            ? jsonDecode(worksRes.data as String)
            : worksRes.data;
        if (worksBody is Map && worksBody['error'] != true) {
          final works = worksBody['body']?['works'];
          if (works is Map) {
            final result = <String, Map>{};
            works.forEach((key, value) {
              if (value is Map) result[key.toString()] = value;
            });
            return result;
          }
        }
      } catch (_) {
        if (attempt < 2) {
          await Future<void>.delayed(Duration(milliseconds: 450 * (attempt + 1)));
        }
      }
    }
    return const {};
  }

  /// Loads ALL bookmarks of a Pixiv user (public OR private `?rest=hide`, including R-18 & Ugoira!).
  Future<MediaInfo?> _extractPixivUserBookmarks(
    String originalUrl,
    String userId,
    Map<String, String> headers,
  ) async {
    try {
      final restParam =
          Uri.tryParse(originalUrl)?.queryParameters['rest']?.trim();
      final rest = (restParam == 'hide') ? 'hide' : 'show';

      final items = <SelectableMediaItem>[];
      final seenIds = <String>{};
      int offset = 0;
      int pageSize = 100;
      int? total;

      while (true) {
        Response<dynamic>? res;
        for (int attempt = 0; attempt < 2; attempt++) {
          try {
            res = await _dio.get<dynamic>(
              'https://www.pixiv.net/ajax/user/$userId/illusts/bookmarks',
              queryParameters: {
                'tag': '',
                'offset': offset,
                'limit': pageSize,
                'rest': rest,
                'lang': 'en',
              },
              options: Options(headers: headers),
            );
            if ((res.statusCode ?? 0) == 429) {
              await Future<void>.delayed(const Duration(milliseconds: 700));
              continue;
            }
            break;
          } catch (_) {
            if (attempt == 0) {
              await Future<void>.delayed(const Duration(milliseconds: 500));
            }
          }
        }

        if (res == null) break;
        final body = res.data is String ? jsonDecode(res.data as String) : res.data;
        if (body is! Map || body['error'] == true) {
          if (pageSize > 48 && offset == 0) {
            pageSize = 48;
            continue;
          }
          break;
        }

        final data = body['body'] as Map?;
        final works = data?['works'] as List?;
        total ??= (data?['total'] as num?)?.toInt();
        if (works == null || works.isEmpty) break;

        int added = 0;
        for (final w in works) {
          if (w is! Map) continue;
          final id = w['id']?.toString() ?? '';
          if (id.isEmpty || !seenIds.add(id)) continue;
          final title = (w['title']?.toString() ?? 'Pixiv_$id').trim();
          final artist = (w['userName']?.toString() ?? 'Pixiv').trim();
          final thumb = w['url']?.toString() ?? '';
          final pageCount = int.tryParse(w['pageCount']?.toString() ?? '') ?? 1;
          final illustType =
              int.tryParse(w['illustType']?.toString() ?? '') ?? 0;
          final xRestrict = int.tryParse(w['xRestrict']?.toString() ?? '') ?? 0;
          final isUgoira =
              illustType == 2 || thumb.toLowerCase().contains('_ugoira');
          final isR18 = xRestrict > 0;
          final workTags = parsePixivTags(w['tags']);

          final badge = isUgoira
              ? (isR18 ? 'R-18 Ugoira' : 'Ugoira')
              : (isR18
                  ? (pageCount > 1 ? 'R-18 • $pageCount Hal' : 'R-18')
                  : (pageCount > 1 ? '$pageCount Hal' : '1 Hal'));

          items.add(
            SelectableMediaItem(
              id: 'pixiv_bm_$id',
              title: title.isNotEmpty ? title : 'Pixiv_$id',
              thumbnailUrl: thumb.startsWith('http') ? thumb : null,
              sourcePostUrl: 'https://www.pixiv.net/artworks/$id',
              extension: isUgoira ? 'mp4' : 'jpg',
              kind: isUgoira ? MediaKind.video : MediaKind.image,
              engine: DownloadEngine.directHttp,
              headers: headers,
              badgeLabel: badge,
              author: artist.isNotEmpty ? artist : 'Pixiv',
              pixivIllustId: id,
              isPixivUgoira: isUgoira,
              tags: workTags,
            ),
          );
          added++;
        }

        offset += works.length;
        if (added == 0 || (total != null && offset >= total)) break;
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }

      if (items.isEmpty) return null;

      return MediaInfo(
        originalUrl: originalUrl,
        platform: MediaPlatform.pixiv,
        title: 'Bookmark Pixiv (${items.length} karya)',
        author: 'Pixiv_Bookmarks_$userId',
        thumbnailUrl: items.first.thumbnailUrl,
        thumbnailHeaders: headers,
        extractorLabel: 'Pixiv Bookmark (R-18 & Ugoira)',
        options: const [],
        selectableItems: items,
        isBulkProfile: true,
        creatorProfileUrl: originalUrl,
      );
    } catch (_) {
      return null;
    }
  }

  /// Resolves Ugoira ZIP archive URL & exact frame delays for a Pixiv animated artwork ID.
  Future<PixivUgoiraMeta?> fetchPixivUgoiraMeta(
    String illustId, {
    String cookieHeader = '',
    String customCookies = '',
  }) {
    final headers = buildPixivHeaders(
      cookieHeader: cookieHeader,
      customCookies: customCookies,
    );
    return _fetchPixivUgoiraMetaWithHeaders(illustId, headers);
  }

  Future<PixivUgoiraMeta?> _fetchPixivUgoiraMetaWithHeaders(
    String illustId,
    Map<String, String> headers,
  ) async {
    try {
      final res = await _dio.get<dynamic>(
        'https://www.pixiv.net/ajax/illust/$illustId/ugoira_meta?lang=en',
        options: Options(headers: headers),
      );
      final body = res.data is String ? jsonDecode(res.data as String) : res.data;
      if (body is! Map || body['error'] == true) return null;
      final data = body['body'] as Map?;
      if (data == null) return null;

      final zipUrl = (data['originalSrc']?.toString().trim().isNotEmpty == true)
          ? data['originalSrc'].toString().trim()
          : (data['src']?.toString().trim() ?? '');
      if (!zipUrl.startsWith('http')) return null;

      final rawFrames = data['frames'] as List? ?? const [];
      final frames = <PixivUgoiraFrame>[];
      int totalMs = 0;
      for (final f in rawFrames) {
        if (f is! Map) continue;
        final file = f['file']?.toString().trim() ?? '';
        final delay = ((f['delay'] as num?)?.toInt() ?? 50).clamp(10, 10000);
        if (file.isNotEmpty) {
          frames.add(PixivUgoiraFrame(file: file, delayMs: delay));
          totalMs += delay;
        }
      }
      return PixivUgoiraMeta(
        zipUrl: zipUrl,
        frames: frames,
        totalDurationMs: totalMs,
      );
    } catch (_) {
      return null;
    }
  }

  /// Resolves all full-resolution page URLs for a Pixiv artwork ID (including R-18).
  Future<List<String>> fetchPixivIllustOriginalUrls(
    String illustId, {
    String cookieHeader = '',
    String customCookies = '',
  }) async {
    final headers = buildPixivHeaders(
      cookieHeader: cookieHeader,
      customCookies: customCookies,
    );
    try {
      final res = await _dio.get<dynamic>(
        'https://www.pixiv.net/ajax/illust/$illustId/pages?lang=en',
        options: Options(headers: headers),
      );
      final body = res.data is String ? jsonDecode(res.data as String) : res.data;
      if (body is Map && body['error'] != true && body['body'] is List) {
        final urls = <String>[];
        for (final p in (body['body'] as List)) {
          if (p is! Map) continue;
          final u = p['urls']?['original']?.toString() ??
              p['urls']?['regular']?.toString() ??
              '';
          if (u.startsWith('http')) urls.add(u);
        }
        if (urls.isNotEmpty) return urls;
      }

      // Fallback to single artwork metadata endpoint if /pages returned empty
      final metaRes = await _dio.get<dynamic>(
        'https://www.pixiv.net/ajax/illust/$illustId?lang=en',
        options: Options(headers: headers),
      );
      final metaBody =
          metaRes.data is String ? jsonDecode(metaRes.data as String) : metaRes.data;
      if (metaBody is Map && metaBody['error'] != true && metaBody['body'] is Map) {
        final urlsMap = metaBody['body']['urls'] as Map?;
        final orig = urlsMap?['original']?.toString() ??
            urlsMap?['regular']?.toString() ??
            '';
        if (orig.startsWith('http')) return [orig];
      }
    } catch (_) {}
    return const [];
  }

  /// Fetches artwork tags for a Pixiv illust ID (used as fallback when bulk
  /// batch metadata did not include tags or when resuming an older task).
  Future<List<String>> fetchPixivIllustTags(
    String illustId, {
    String cookieHeader = '',
    String customCookies = '',
  }) async {
    final headers = buildPixivHeaders(
      cookieHeader: cookieHeader,
      customCookies: customCookies,
    );
    try {
      final res = await _dio.get<dynamic>(
        'https://www.pixiv.net/ajax/illust/$illustId?lang=en',
        options: Options(headers: headers),
      );
      final body = res.data is String ? jsonDecode(res.data as String) : res.data;
      if (body is Map && body['error'] != true && body['body'] is Map) {
        return parsePixivTags((body['body'] as Map)['tags']);
      }
    } catch (_) {}
    return const [];
  }

  /// Parses tags from either Pixiv's `/ajax/illust/{id}` object structure
  /// (`{"tags": [{"tag": "...", "translation": {"en": "..."}}]}`) OR the
  /// flat `List<String>` returned by `/profile/illusts` and `/bookmarks`.
  static List<String> parsePixivTags(dynamic raw) {
    final out = <String>[];
    final seen = <String>{};

    void addTag(String value) {
      final clean = value.trim();
      if (clean.isEmpty) return;
      if (seen.add(clean.toLowerCase())) {
        out.add(clean);
      }
    }

    if (raw is Map && raw['tags'] is List) {
      for (final entry in raw['tags'] as List) {
        if (entry is Map) {
          final tag = entry['tag']?.toString().trim() ?? '';
          final transMap = entry['translation'];
          final en = transMap is Map
              ? (transMap['en']?.toString().trim() ?? '')
              : '';
          if (tag.isNotEmpty &&
              en.isNotEmpty &&
              en.toLowerCase() != tag.toLowerCase()) {
            addTag('$tag ($en)');
          } else if (tag.isNotEmpty) {
            addTag(tag);
          } else if (en.isNotEmpty) {
            addTag(en);
          }
        } else if (entry != null) {
          addTag(entry.toString());
        }
      }
    } else if (raw is List) {
      for (final entry in raw) {
        if (entry is Map) {
          final tag = entry['tag']?.toString().trim() ?? '';
          if (tag.isNotEmpty) addTag(tag);
        } else if (entry != null) {
          addTag(entry.toString());
        }
      }
    }
    return List<String>.unmodifiable(out);
  }

  Future<String?> _findPixivUserIdByName(
    String nickname,
    Map<String, String> headers,
  ) async {
    try {
      final res = await _dio.get<String>(
        'https://www.pixiv.net/search_user.php',
        queryParameters: {'s_mode': 's_usr', 'nick': nickname},
        options: Options(
          responseType: ResponseType.plain,
          headers: headers,
        ),
      );
      final html = res.data ?? '';
      final match = RegExp(r'/users/(\d+)').firstMatch(html);
      return match?.group(1);
    } catch (_) {
      return null;
    }
  }

  String? _extractPixivIllustId(String url) {
    final patterns = [
      RegExp(r'pixiv\.net/(?:en/)?artworks/(\d+)'),
      RegExp(r'[?&]illust_id=(\d+)'),
      RegExp(r'pixiv\.net/i/(\d+)'),
    ];
    for (final p in patterns) {
      final m = p.firstMatch(url);
      if (m != null) return m.group(1);
    }
    return null;
  }

  String? _extractPixivUserId(String url) {
    final patterns = [
      RegExp(r'pixiv\.net/(?:en/)?users/(\d+)'),
      RegExp(r'member\.php\?[^#]*id=(\d+)'),
    ];
    for (final p in patterns) {
      final m = p.firstMatch(url);
      if (m != null) return m.group(1);
    }
    return null;
  }

  // ===========================================================================
  // FACEBOOK: Share redirect resolution
  // ===========================================================================

  Future<String> resolveFacebookUrl(String url) async {
    final lower = url.toLowerCase();
    if (!lower.contains('fb.watch') && !lower.contains('/share/')) {
      return url;
    }
    try {
      return await _resolveRedirects(url, userAgent: _desktopChromeUa);
    } catch (_) {
      return url;
    }
  }

  // ===========================================================================
  // DOUYIN: Redirect resolver & direct mobile share extractor
  // ===========================================================================

  /// Resolves Douyin short links (`v.douyin.com/...`) and normalizes shared
  /// profile URLs (`/share/user/<secUid>`) to `https://www.douyin.com/user/<secUid>`
  /// so shared profile links are automatically detected as Bulk Profile!
  Future<String> resolveDouyinUrl(String url) async {
    final lower = url.toLowerCase();
    var resolved = url;
    if (lower.contains('v.douyin.com') ||
        lower.contains('iesdouyin.com/share/user/')) {
      try {
        resolved = await _resolveRedirects(url, userAgent: _mobileSafariUa);
      } catch (_) {
        resolved = url;
      }
    }
    final uri = Uri.tryParse(resolved);
    if (uri != null) {
      final pathLower = uri.path.toLowerCase();
      final secParam = uri.queryParameters['sec_uid']?.trim() ?? '';
      if (secParam.isNotEmpty &&
          !pathLower.contains('/video/') &&
          !pathLower.contains('/note/')) {
        return 'https://www.douyin.com/user/$secParam';
      }
      final m = RegExp(r'/(?:share/)?user/([^/?#]+)', caseSensitive: false)
          .firstMatch(uri.path);
      if (m != null && m.group(1)!.isNotEmpty) {
        return 'https://www.douyin.com/user/${m.group(1)!}';
      }
    }
    return resolved;
  }

  Future<MediaInfo?> extractDouyin(String url) async {
    try {
      final resolvedUrl = await _resolveRedirects(url, userAgent: _mobileSafariUa);
      final awemeId = _extractDouyinId(resolvedUrl) ?? _extractDouyinId(url);
      if (awemeId == null) return null;

      final candidatePages = [
        'https://www.iesdouyin.com/share/video/$awemeId/',
        'https://www.iesdouyin.com/share/note/$awemeId/',
      ];

      Map<String, dynamic>? item;
      for (final shareUrl in candidatePages) {
        final response = await _dio.get<String>(
          shareUrl,
          options: Options(
            responseType: ResponseType.plain,
            headers: {
              'User-Agent': _mobileSafariUa,
              'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
              'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
            },
          ),
        );

        final html = response.data ?? '';
        if (html.isEmpty) continue;

        final parsed = _parseDouyinRouterData(html);
        if (parsed != null) {
          item = parsed;
          break;
        }
      }

      if (item == null) return null;

      final desc = (item['desc']?.toString() ?? '').trim();
      final authorMap = item['author'] as Map?;
      final author = (authorMap?['nickname']?.toString() ?? 'Douyin').trim();
      final title = desc.isNotEmpty ? desc : 'Douyin_$awemeId';

      final videoMap = item['video'] as Map?;
      final durationMs = (item['duration'] as num?)?.toInt() ??
          (videoMap?['duration'] as num?)?.toInt() ??
          0;
      final duration = durationMs > 0
          ? Duration(milliseconds: durationMs > 1000 ? durationMs : durationMs * 1000)
          : null;

      String? coverUrl = _firstUrlFromMap(videoMap?['origin_cover'] as Map?) ??
          _firstUrlFromMap(videoMap?['cover'] as Map?);

      final options = <MediaFormatOption>[];
      final selectableItems = <SelectableMediaItem>[];
      const downloadHeaders = {'User-Agent': _mobileSafariUa};

      final rawImages = item['images'] as List?;
      if (rawImages != null && rawImages.isNotEmpty) {
        final imageUrls = <String>[];
        for (final img in rawImages) {
          if (img is Map) {
            final u = _pickBestImageUrl(img['url_list'] as List?);
            if (u != null) imageUrls.add(u);
          }
        }
        if (imageUrls.isNotEmpty) {
          coverUrl ??= imageUrls.first;
          for (int i = 0; i < imageUrls.length; i++) {
            final ext = _guessImageExt(imageUrls[i]);
            selectableItems.add(
              SelectableMediaItem(
                id: 'dy_img_$i',
                title: imageUrls.length > 1 ? '$title (${i + 1})' : title,
                thumbnailUrl: imageUrls[i],
                directUrl: imageUrls[i],
                extension: ext,
                kind: MediaKind.image,
                engine: DownloadEngine.directHttp,
                headers: downloadHeaders,
                badgeLabel: 'Foto ${i + 1}',
                author: author,
              ),
            );
          }
          options.add(
            MediaFormatOption(
              id: 'douyin_images_all',
              label: imageUrls.length > 1
                  ? 'Semua Foto (${imageUrls.length} gambar)'
                  : 'Foto HD',
              subtitle: 'JPG/WEBP • Tanpa Watermark',
              extension: _guessImageExt(imageUrls.first),
              kind: MediaKind.image,
              engine: DownloadEngine.directHttp,
              directUrl: imageUrls.first,
              galleryUrls: imageUrls,
              headers: downloadHeaders,
            ),
          );
        }
      }

      if (videoMap != null) {
        final seenUrls = <String>{};
        final primaryPlayUrl = _firstUrlFromMap(videoMap['play_addr'] as Map?);
        if (primaryPlayUrl != null) {
          final cleanUrl = _cleanDouyinVideoUrl(primaryPlayUrl);
          if (seenUrls.add(cleanUrl)) {
            final height = (videoMap['height'] as num?)?.toInt();
            final size = (videoMap['play_addr']?['data_size'] as num?)?.toInt();
            options.add(
              MediaFormatOption(
                id: 'douyin_hd',
                label: 'Video HD • Tanpa Watermark',
                subtitle: [
                  'MP4',
                  if (height != null && height > 0) '${height}p',
                  if (size != null && size > 0) formatBytes(size),
                ].join(' • '),
                extension: 'mp4',
                kind: MediaKind.video,
                engine: DownloadEngine.directHttp,
                height: height,
                estimatedBytes: size,
                directUrl: cleanUrl,
                headers: downloadHeaders,
              ),
            );
          }
        }
      }

      final musicMap = item['music'] as Map?;
      final musicUrl = _firstUrlFromMap(musicMap?['play_url'] as Map?);
      if (musicUrl != null) {
        options.add(
          MediaFormatOption(
            id: 'douyin_audio',
            label: 'Audio Asli (MP3)',
            subtitle: musicMap?['title']?.toString().isNotEmpty == true
                ? musicMap!['title'].toString()
                : 'Musik Latar Douyin',
            extension: 'mp3',
            kind: MediaKind.audio,
            engine: DownloadEngine.directHttp,
            directUrl: musicUrl.replaceFirst('http://', 'https://'),
            headers: downloadHeaders,
          ),
        );
      }

      if (options.isEmpty) return null;

      return MediaInfo(
        originalUrl: url,
        platform: MediaPlatform.douyin,
        title: title,
        author: author,
        thumbnailUrl: coverUrl?.replaceFirst('http://', 'https://'),
        duration: duration,
        extractorLabel: 'Douyin Direct Engine',
        options: options,
        selectableItems: selectableItems,
        thumbnailHeaders: downloadHeaders,
      );
    } catch (_) {
      return null;
    }
  }

  // ===========================================================================
  // TIKTOK: Redirect resolver, single post & profile bulk extractor
  // ===========================================================================

  Future<String> resolveTikTokUrl(String url) async {
    final lower = url.toLowerCase();
    if (!lower.contains('vt.tiktok.com') &&
        !lower.contains('vm.tiktok.com') &&
        !lower.contains('tiktok.com/t/')) {
      return url;
    }
    try {
      return await _resolveRedirects(url, userAgent: _desktopChromeUa);
    } catch (_) {
      return url;
    }
  }

  /// Fast direct HTML attempt parsing TikTok's `__UNIVERSAL_DATA_FOR_REHYDRATION__`
  /// when TikTok SSR includes initial items without requiring JS execution.
  Future<MediaInfo?> extractTikTokProfileDirectHtml(
    String originalUrl,
    String username, {
    String cookieHeader = '',
  }) async {
    final cleanUser = username.replaceFirst('@', '').trim();
    if (cleanUser.isEmpty) return null;
    try {
      final profileUrl = 'https://www.tiktok.com/@$cleanUser';
      final res = await _dio.get<String>(
        profileUrl,
        options: Options(
          responseType: ResponseType.plain,
          headers: {
            'User-Agent': _desktopChromeUa,
            'Accept':
                'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
            'Accept-Language': 'en-US,en;q=0.9',
            if (cookieHeader.isNotEmpty) 'Cookie': cookieHeader,
          },
        ),
      );
      final html = res.data ?? '';
      if (html.isEmpty) return null;

      final match = RegExp(
        r'<script[^>]+id="(?:__UNIVERSAL_DATA_FOR_REHYDRATION__|SIGI_STATE)"[^>]*>([\s\S]*?)</script>',
        caseSensitive: false,
      ).firstMatch(html);
      if (match == null) return null;

      final decoded = jsonDecode(match.group(1)!);
      final items = <SelectableMediaItem>[];
      final seenIds = <String>{};

      void walk(dynamic node, int depth) {
        if (node == null || depth > 10) return;
        if (node is List) {
          for (final child in node) {
            walk(child, depth + 1);
          }
          return;
        }
        if (node is! Map) return;

        final id = node['id']?.toString() ?? '';
        final videoMap = node['video'];
        final imagePost = node['imagePost'];
        if (id.length >= 10 &&
            RegExp(r'^\d+$').hasMatch(id) &&
            (videoMap is Map || imagePost is Map) &&
            seenIds.add(id)) {
          final isPhoto = imagePost is Map;
          final desc = (node['desc']?.toString() ?? '').trim();
          final thumb = videoMap is Map
              ? (videoMap['cover']?.toString() ??
                  videoMap['originCover']?.toString())
              : null;
          final dur = videoMap is Map
              ? ((videoMap['duration'] as num?)?.round() ?? 0)
              : 0;
          final postUrl =
              'https://www.tiktok.com/@$cleanUser/${isPhoto ? 'photo' : 'video'}/$id';
          items.add(
            SelectableMediaItem(
              id: 'tt_ssr_$id',
              title: desc.isNotEmpty ? desc : 'TikTok_$id',
              thumbnailUrl:
                  (thumb != null && thumb.startsWith('http')) ? thumb : null,
              sourcePostUrl: postUrl,
              extension: isPhoto ? 'jpg' : 'mp4',
              kind: isPhoto ? MediaKind.image : MediaKind.video,
              engine: DownloadEngine.ytDlp,
              badgeLabel: isPhoto ? 'Foto' : (dur > 0 ? '${dur}s' : 'Video'),
              author: cleanUser,
            ),
          );
        }

        for (final val in node.values) {
          if (val is Map || val is List) {
            walk(val, depth + 1);
          }
        }
      }

      walk(decoded, 0);
      if (items.isEmpty) return null;

      return MediaInfo(
        originalUrl: profileUrl,
        platform: MediaPlatform.tiktok,
        title: 'Profil TikTok @$cleanUser (${items.length} media)',
        author: cleanUser,
        thumbnailUrl: items.first.thumbnailUrl,
        extractorLabel: 'TikTok Profil Engine',
        options: const [],
        selectableItems: items,
        isBulkProfile: true,
        creatorProfileUrl: profileUrl,
      );
    } catch (_) {
      return null;
    }
  }

  Future<MediaInfo?> extractTikTokFallback(String url) async {
    try {
      final response = await _dio.get<dynamic>(
        'https://www.tikwm.com/api/',
        queryParameters: {'url': url, 'hd': 1},
        options: Options(headers: {'User-Agent': _mobileSafariUa}),
      );

      final body = response.data is String
          ? jsonDecode(response.data as String)
          : response.data;
      if (body is! Map || body['code'] != 0) return null;
      final data = body['data'] as Map?;
      if (data == null) return null;

      final title = (data['title']?.toString() ?? '').trim();
      final authorMap = data['author'] as Map?;
      final author = (authorMap?['unique_id']?.toString() ??
              authorMap?['nickname']?.toString() ??
              'TikTok')
          .trim();
      final cover = data['cover']?.toString() ?? data['origin_cover']?.toString();
      final durSec = (data['duration'] as num?)?.toInt() ?? 0;

      final options = <MediaFormatOption>[];
      final selectableItems = <SelectableMediaItem>[];

      final images = (data['images'] as List?)
          ?.map((e) => e.toString())
          .where((e) => e.startsWith('http'))
          .toList();
      if (images != null && images.isNotEmpty) {
        for (int i = 0; i < images.length; i++) {
          selectableItems.add(
            SelectableMediaItem(
              id: 'tt_img_$i',
              title: images.length > 1 ? '${title.isNotEmpty ? title : 'TikTok'} (${i + 1})' : (title.isNotEmpty ? title : 'TikTok'),
              thumbnailUrl: images[i],
              directUrl: images[i],
              extension: 'jpg',
              kind: MediaKind.image,
              engine: DownloadEngine.directHttp,
              badgeLabel: 'Foto ${i + 1}',
              author: author,
            ),
          );
        }
        options.add(
          MediaFormatOption(
            id: 'tt_images',
            label: images.length > 1
                ? 'Semua Foto (${images.length} gambar)'
                : 'Foto TikTok HD',
            subtitle: 'JPG • Tanpa Watermark',
            extension: 'jpg',
            kind: MediaKind.image,
            engine: DownloadEngine.directHttp,
            directUrl: images.first,
            galleryUrls: images,
          ),
        );
      }

      final hdPlay = data['hdplay']?.toString();
      if (hdPlay != null && hdPlay.startsWith('http')) {
        final hdSize = (data['hd_size'] as num?)?.toInt();
        options.add(
          MediaFormatOption(
            id: 'tt_hd',
            label: 'Video HD • Tanpa Watermark',
            subtitle: [
              'MP4 Full HD',
              if (hdSize != null && hdSize > 0) formatBytes(hdSize),
            ].join(' • '),
            extension: 'mp4',
            kind: MediaKind.video,
            engine: DownloadEngine.directHttp,
            height: 1080,
            estimatedBytes: hdSize,
            directUrl: hdPlay,
          ),
        );
      }

      final sdPlay = data['play']?.toString();
      if (sdPlay != null && sdPlay.startsWith('http') && sdPlay != hdPlay) {
        final sdSize = (data['size'] as num?)?.toInt();
        options.add(
          MediaFormatOption(
            id: 'tt_sd',
            label: 'Video Standar • Tanpa Watermark',
            subtitle: [
              'MP4 Hemat Kuota',
              if (sdSize != null && sdSize > 0) formatBytes(sdSize),
            ].join(' • '),
            extension: 'mp4',
            kind: MediaKind.video,
            engine: DownloadEngine.directHttp,
            height: 720,
            estimatedBytes: sdSize,
            directUrl: sdPlay,
          ),
        );
      }

      final music = data['music']?.toString();
      if (music != null && music.startsWith('http')) {
        options.add(
          MediaFormatOption(
            id: 'tt_audio',
            label: 'Audio MP3',
            subtitle: data['music_info']?['title']?.toString() ?? 'Suara Asli TikTok',
            extension: 'mp3',
            kind: MediaKind.audio,
            engine: DownloadEngine.directHttp,
            directUrl: music,
          ),
        );
      }

      if (options.isEmpty) return null;

      return MediaInfo(
        originalUrl: url,
        platform: MediaPlatform.tiktok,
        title: title.isNotEmpty ? title : 'TikTok_${data['id'] ?? 'video'}',
        author: author,
        thumbnailUrl: cover,
        duration: durSec > 0 ? Duration(seconds: durSec) : null,
        extractorLabel: 'TikTok Fast Engine',
        options: options,
        selectableItems: selectableItems,
        creatorProfileUrl:
            author.isNotEmpty && author != 'TikTok'
                ? 'https://www.tiktok.com/@$author'
                : null,
      );
    } catch (_) {
      return null;
    }
  }

  Future<MediaInfo?> extractTikTokProfileFallback(String originalUrl, String username) async {
    try {
      final cleanUser = username.replaceFirst('@', '').trim();
      if (cleanUser.isEmpty) return null;

      final items = <SelectableMediaItem>[];
      final seenIds = <String>{};
      String cursor = '0';
      bool hasMore = true;

      // Paginate through ALL pages of the TikTok profile until hasMore is false.
      while (hasMore) {
        final res = await _dio.get<dynamic>(
          'https://www.tikwm.com/api/user/posts',
          queryParameters: {
            'unique_id': cleanUser,
            'count': 33,
            'cursor': cursor,
          },
          options: Options(headers: {'User-Agent': _mobileSafariUa}),
        );
        final body = res.data is String ? jsonDecode(res.data as String) : res.data;
        if (body is! Map || body['code'] != 0) break;
        final data = body['data'] as Map?;
        if (data == null) break;

        final videos = data['videos'] as List?;
        if (videos == null || videos.isEmpty) break;

        int addedThisPage = 0;
        for (final v in videos) {
          if (v is! Map) continue;
          final vidId = v['video_id']?.toString() ?? '';
          if (vidId.isNotEmpty && !seenIds.add(vidId)) continue;
          final title = (v['title']?.toString() ?? 'TikTok_$vidId').trim();
          final cover = v['cover']?.toString();
          final dur = (v['duration'] as num?)?.toInt() ?? 0;

          final rawImgs = (v['images'] as List?)
              ?.map((e) => e?.toString() ?? '')
              .where((u) => u.startsWith('http'))
              .toList();
          if (rawImgs != null && rawImgs.isNotEmpty) {
            items.add(
              SelectableMediaItem(
                id: 'ttp_${vidId.isNotEmpty ? vidId : items.length}',
                title: title.isNotEmpty ? title : 'TikTok_$vidId',
                thumbnailUrl: (cover != null && cover.startsWith('http'))
                    ? cover
                    : rawImgs.first,
                directUrl: rawImgs.first,
                galleryUrls: rawImgs,
                sourcePostUrl: 'https://www.tiktok.com/@$cleanUser/photo/$vidId',
                extension: _guessImageExt(rawImgs.first),
                kind: MediaKind.image,
                engine: DownloadEngine.directHttp,
                badgeLabel: rawImgs.length > 1 ? '${rawImgs.length} Foto' : 'Foto',
                author: cleanUser,
              ),
            );
            addedThisPage++;
            continue;
          }

          final playUrl = v['play']?.toString() ?? '';
          if (!playUrl.startsWith('http')) continue;
          items.add(
            SelectableMediaItem(
              id: 'ttp_${vidId.isNotEmpty ? vidId : items.length}',
              title: title.isNotEmpty ? title : 'TikTok_$vidId',
              thumbnailUrl: cover,
              directUrl: playUrl,
              sourcePostUrl: 'https://www.tiktok.com/@$cleanUser/video/$vidId',
              extension: 'mp4',
              kind: MediaKind.video,
              engine: DownloadEngine.directHttp,
              badgeLabel: dur > 0 ? '${dur}s' : 'MP4',
              author: cleanUser,
            ),
          );
          addedThisPage++;
        }

        final nextHasMore = data['hasMore'] == true;
        final nextCursor = data['cursor']?.toString() ?? '';
        if (!nextHasMore ||
            nextCursor.isEmpty ||
            nextCursor == cursor ||
            addedThisPage == 0) {
          hasMore = false;
        } else {
          cursor = nextCursor;
          await Future<void>.delayed(const Duration(milliseconds: 220));
        }
      }

      if (items.isEmpty) return null;

      return MediaInfo(
        originalUrl: originalUrl,
        platform: MediaPlatform.tiktok,
        title: 'Profil TikTok @$cleanUser (${items.length} video)',
        author: cleanUser,
        thumbnailUrl: items.first.thumbnailUrl,
        extractorLabel: 'TikTok Profil Massal',
        options: const [],
        selectableItems: items,
        isBulkProfile: true,
      );
    } catch (_) {
      return null;
    }
  }

  // ===========================================================================
  // X (TWITTER): Direct fallback for videos, GIFs, multi-photo tweets & public profiles
  // ===========================================================================

  static String upgradeTwitterImageToOrig(String rawUrl) {
    if (!rawUrl.toLowerCase().contains('pbs.twimg.com/media/')) return rawUrl;
    try {
      final uri = Uri.parse(rawUrl);
      final qFmt = uri.queryParameters['format'];
      final seg = uri.pathSegments.isNotEmpty ? uri.pathSegments.last : '';
      final ext = (qFmt != null && qFmt.isNotEmpty)
          ? qFmt
          : (seg.contains('.') ? seg.split('.').last : 'jpg');
      final base = rawUrl.split('?').first;
      if (base.toLowerCase().endsWith('.${ext.toLowerCase()}')) {
        return '$base?name=orig';
      }
      return '$base?format=$ext&name=orig';
    } catch (_) {
      return rawUrl;
    }
  }

  /// Extracts public profile media (photos, multi-photo tweets, GIFs & videos)
  /// from X's syndication timeline without requiring login (used as fallback
  /// when the user has not logged into X Browser yet).
  Future<MediaInfo?> extractXProfilePublic(
    String originalUrl,
    String username,
  ) async {
    final handle = username.replaceFirst('@', '').trim();
    if (handle.isEmpty) return null;
    try {
      final res = await _dio.get<String>(
        'https://syndication.twitter.com/srv/timeline-profile/screen-name/$handle',
        options: Options(
          responseType: ResponseType.plain,
          headers: {
            'User-Agent': _desktopChromeUa,
            'Accept':
                'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
            'Accept-Language': 'en-US,en;q=0.9',
          },
        ),
      );
      final html = res.data ?? '';
      if (html.isEmpty) return null;
      final m = RegExp(
        r'<script[^>]+id="__NEXT_DATA__"[^>]*>([\s\S]*?)</script>',
        caseSensitive: false,
      ).firstMatch(html);
      if (m == null) return null;

      final decoded = jsonDecode(m.group(1)!);
      if (decoded is! Map) return null;
      final entries =
          decoded['props']?['pageProps']?['timeline']?['entries'] as List?;
      if (entries == null || entries.isEmpty) return null;

      final items = parseXSyndicationEntries(entries, fallbackHandle: handle);
      if (items.isEmpty) return null;

      final profileUrl = 'https://x.com/$handle';
      return MediaInfo(
        originalUrl: profileUrl,
        platform: MediaPlatform.x,
        title: 'Profil X @$handle (${items.length} media)',
        author: handle,
        thumbnailUrl: items
            .map((e) => e.thumbnailUrl)
            .whereType<String>()
            .firstOrNull,
        extractorLabel: 'X Profil Publik',
        options: const [],
        selectableItems: items,
        isBulkProfile: true,
        creatorProfileUrl: profileUrl,
      );
    } catch (_) {
      return null;
    }
  }

  /// Parses X syndication timeline entries into selectable media items
  /// (photos at full `name=orig` resolution, multi-photo tweets, GIFs & MP4 videos).
  static List<SelectableMediaItem> parseXSyndicationEntries(
    List<dynamic> entries, {
    required String fallbackHandle,
  }) {
    final items = <SelectableMediaItem>[];
    final seenIds = <String>{};

    for (final rawEntry in entries) {
      if (rawEntry is! Map) continue;
      final tweet = rawEntry['content']?['tweet'];
      if (tweet is! Map) continue;

      final tweetId = (tweet['id_str'] ?? tweet['id'])?.toString().trim() ?? '';
      if (tweetId.isEmpty || !seenIds.add(tweetId)) continue;

      final extEntities = tweet['extended_entities'] as Map? ??
          tweet['entities'] as Map?;
      final mediaList = extEntities?['media'] as List?;
      if (mediaList == null || mediaList.isEmpty) continue;

      final userMap = tweet['user'] as Map?;
      final screenName =
          (userMap?['screen_name']?.toString().trim().isNotEmpty == true)
              ? userMap!['screen_name'].toString().trim()
              : fallbackHandle;

      final rawText = (tweet['full_text'] ?? tweet['text'])
              ?.toString()
              .replaceAll(RegExp(r'https://t\.co/\S+'), '')
              .replaceAll(RegExp(r'\s+'), ' ')
              .trim() ??
          '';

      final mediaUrls = <String>[];
      String? thumb;
      int photoCount = 0;
      int videoCount = 0;
      int gifCount = 0;
      int durMs = 0;

      for (final m in mediaList) {
        if (m is! Map) continue;
        final type = m['type']?.toString().toLowerCase() ?? '';
        final mThumb = (m['media_url_https'] ?? m['media_url'])?.toString() ?? '';
        if (thumb == null && mThumb.startsWith('http')) thumb = mThumb;

        if (type == 'photo') {
          if (mThumb.startsWith('http')) {
            mediaUrls.add(upgradeTwitterImageToOrig(mThumb));
            photoCount++;
          }
        } else if (type == 'video' || type == 'animated_gif') {
          final variants = m['video_info']?['variants'] as List?;
          String? bestVid;
          int bestBitrate = -1;
          if (variants != null) {
            for (final v in variants) {
              if (v is! Map) continue;
              final ct = v['content_type']?.toString().toLowerCase() ?? '';
              final u = v['url']?.toString() ?? '';
              if (!u.startsWith('http') || !ct.contains('mp4')) continue;
              final br = (v['bitrate'] as num?)?.toInt() ?? 0;
              if (bestVid == null || br >= bestBitrate) {
                bestBitrate = br;
                bestVid = u;
              }
            }
          }
          if (bestVid != null) {
            mediaUrls.add(bestVid);
            if (type == 'animated_gif') {
              gifCount++;
            } else {
              videoCount++;
              final d = (m['video_info']?['duration_millis'] as num?)?.toInt() ?? 0;
              if (d > durMs) durMs = d;
            }
          }
        }
      }

      if (mediaUrls.isEmpty) continue;
      final hasVid = videoCount > 0 || gifCount > 0;
      final badge = photoCount > 0 && hasVid
          ? '${photoCount}F+${videoCount + gifCount}V'
          : (gifCount > 0 && videoCount == 0
              ? 'GIF'
              : (videoCount > 0
                  ? (durMs > 0
                      ? '${(durMs ~/ 1000) ~/ 60}:${((durMs ~/ 1000) % 60).toString().padLeft(2, '0')}'
                      : (videoCount > 1 ? '$videoCount Video' : 'Video'))
                  : (photoCount > 1 ? '$photoCount Foto' : 'Foto')));

      items.add(
        SelectableMediaItem(
          id: 'x_pub_$tweetId',
          title: rawText.isNotEmpty
              ? rawText
              : 'Post X @$screenName ($tweetId)',
          thumbnailUrl: thumb,
          directUrl: mediaUrls.first,
          galleryUrls: mediaUrls,
          sourcePostUrl: 'https://x.com/$screenName/status/$tweetId',
          extension: hasVid && photoCount == 0 ? 'mp4' : 'jpg',
          kind: hasVid && photoCount == 0 ? MediaKind.video : MediaKind.image,
          engine: DownloadEngine.directHttp,
          badgeLabel: badge,
          author: screenName,
        ),
      );
    }

    return items;
  }

  Future<MediaInfo?> extractXFallback(String url) async {
    try {
      final resolvedUrl = url.contains('t.co/')
          ? await _resolveRedirects(url, userAgent: _mobileSafariUa)
          : url;

      final statusMatch = RegExp(
        r'(?:x\.com|twitter\.com|fxtwitter\.com|vxtwitter\.com|fixupx\.com)/([^/\s]+)/status/(\d+)',
        caseSensitive: false,
      ).firstMatch(resolvedUrl);

      if (statusMatch == null) return null;
      final handle = statusMatch.group(1)!;
      final tweetId = statusMatch.group(2)!;

      final vxInfo = await _tryVxTwitter(url, handle, tweetId);
      if (vxInfo != null) return vxInfo;
      return await _tryFxTwitter(url, handle, tweetId);
    } catch (_) {
      return null;
    }
  }

  Future<MediaInfo?> _tryVxTwitter(String originalUrl, String handle, String tweetId) async {
    try {
      final res = await _dio.get<dynamic>(
        'https://api.vxtwitter.com/$handle/status/$tweetId',
        options: Options(headers: {'User-Agent': 'all_download/1.0'}),
      );
      if (res.statusCode != 200) return null;
      final data = res.data is String ? jsonDecode(res.data as String) : res.data;
      if (data is! Map) return null;

      final text = (data['text']?.toString() ?? '').trim();
      final authorName = (data['user_screen_name']?.toString() ?? handle).trim();
      final mediaExtended = data['media_extended'] as List?;
      if (mediaExtended == null || mediaExtended.isEmpty) return null;

      final options = <MediaFormatOption>[];
      final selectableItems = <SelectableMediaItem>[];
      final photoUrls = <String>[];
      String? thumb;
      Duration? duration;

      int videoIdx = 1;
      for (final item in mediaExtended) {
        if (item is! Map) continue;
        final type = item['type']?.toString().toLowerCase() ?? '';
        final mediaUrl = item['url']?.toString();
        final itemThumb = item['thumbnail_url']?.toString();
        if (mediaUrl == null || !mediaUrl.startsWith('http')) continue;

        if (type == 'video' || type == 'gif') {
          thumb ??= itemThumb;
          final durMs = (item['duration_millis'] as num?)?.toInt() ?? 0;
          if (durMs > 0) duration ??= Duration(milliseconds: durMs);

          final sizeMap = item['size'] as Map?;
          final height = (sizeMap?['height'] as num?)?.toInt();
          final width = (sizeMap?['width'] as num?)?.toInt();

          options.add(
            MediaFormatOption(
              id: 'x_vid_$videoIdx',
              label: type == 'gif'
                  ? 'GIF (MP4)'
                  : (mediaExtended.length > 1 ? 'Video #$videoIdx HD' : 'Video HD MP4'),
              subtitle: [
                'MP4',
                if (width != null && height != null) '${width}x$height',
                'X Direct',
              ].join(' • '),
              extension: 'mp4',
              kind: MediaKind.video,
              engine: DownloadEngine.directHttp,
              height: height,
              directUrl: mediaUrl,
            ),
          );
          videoIdx++;
        } else if (type == 'image') {
          thumb ??= mediaUrl;
          photoUrls.add(mediaUrl);
        }
      }

      if (photoUrls.isNotEmpty) {
        final baseTitle = text.isNotEmpty ? text : 'Post X @$authorName';
        for (int i = 0; i < photoUrls.length; i++) {
          final ext = _guessImageExt(photoUrls[i]);
          selectableItems.add(
            SelectableMediaItem(
              id: 'x_photo_$i',
              title: photoUrls.length > 1 ? '$baseTitle (${i + 1})' : baseTitle,
              thumbnailUrl: photoUrls[i],
              directUrl: photoUrls[i],
              extension: ext,
              kind: MediaKind.image,
              engine: DownloadEngine.directHttp,
              badgeLabel: 'Foto ${i + 1}',
              author: authorName,
            ),
          );
        }
        options.add(
          MediaFormatOption(
            id: 'x_photos',
            label: photoUrls.length > 1
                ? 'Semua Foto (${photoUrls.length} gambar)'
                : 'Foto HD',
            subtitle: 'JPG Resolusi Asli',
            extension: _guessImageExt(photoUrls.first),
            kind: MediaKind.image,
            engine: DownloadEngine.directHttp,
            directUrl: photoUrls.first,
            galleryUrls: photoUrls,
          ),
        );
      }

      if (options.isEmpty) return null;

      return MediaInfo(
        originalUrl: originalUrl,
        platform: MediaPlatform.x,
        title: text.isNotEmpty ? text : 'Post X @$authorName ($tweetId)',
        author: authorName,
        thumbnailUrl: thumb,
        duration: duration,
        extractorLabel: 'X Direct Engine',
        options: options,
        selectableItems: selectableItems,
        creatorProfileUrl:
            authorName.isNotEmpty ? 'https://x.com/$authorName' : null,
      );
    } catch (_) {
      return null;
    }
  }

  Future<MediaInfo?> _tryFxTwitter(String originalUrl, String handle, String tweetId) async {
    try {
      final res = await _dio.get<dynamic>(
        'https://api.fxtwitter.com/$handle/status/$tweetId',
        options: Options(headers: {'User-Agent': 'all_download/1.0'}),
      );
      if (res.statusCode != 200) return null;
      final body = res.data is String ? jsonDecode(res.data as String) : res.data;
      if (body is! Map) return null;
      final tweet = body['tweet'] as Map?;
      if (tweet == null) return null;
      final media = tweet['media'] as Map?;
      if (media == null) return null;

      final options = <MediaFormatOption>[];
      final selectableItems = <SelectableMediaItem>[];
      String? thumb;
      Duration? duration;

      final videos = media['videos'] as List?;
      if (videos != null) {
        for (int i = 0; i < videos.length; i++) {
          final v = videos[i];
          if (v is! Map) continue;
          final videoUrl = v['url']?.toString();
          if (videoUrl == null || !videoUrl.startsWith('http')) continue;
          thumb ??= v['thumbnail_url']?.toString();
          final durSec = (v['duration'] as num?)?.round() ?? 0;
          if (durSec > 0) duration ??= Duration(seconds: durSec);

          final height = (v['height'] as num?)?.toInt();
          options.add(
            MediaFormatOption(
              id: 'fx_vid_$i',
              label: videos.length > 1 ? 'Video #${i + 1} MP4' : 'Video HD MP4',
              subtitle: [
                if (height != null && height > 0) '${height}p',
                'MP4 • X Fallback',
              ].join(' • '),
              extension: 'mp4',
              kind: MediaKind.video,
              engine: DownloadEngine.directHttp,
              height: height,
              directUrl: videoUrl,
            ),
          );
        }
      }

      final text = (tweet['text']?.toString() ?? '').trim();
      final authorName =
          (tweet['author']?['screen_name']?.toString() ?? handle).trim();

      final photos = media['photos'] as List?;
      if (photos != null && photos.isNotEmpty) {
        final photoUrls = photos
            .whereType<Map>()
            .map((p) => p['url']?.toString() ?? '')
            .where((u) => u.startsWith('http'))
            .toList();
        if (photoUrls.isNotEmpty) {
          thumb ??= photoUrls.first;
          final baseTitle = text.isNotEmpty ? text : 'Post X @$authorName';
          for (int i = 0; i < photoUrls.length; i++) {
            final ext = _guessImageExt(photoUrls[i]);
            selectableItems.add(
              SelectableMediaItem(
                id: 'fx_photo_$i',
                title: photoUrls.length > 1 ? '$baseTitle (${i + 1})' : baseTitle,
                thumbnailUrl: photoUrls[i],
                directUrl: photoUrls[i],
                extension: ext,
                kind: MediaKind.image,
                engine: DownloadEngine.directHttp,
                badgeLabel: 'Foto ${i + 1}',
                author: authorName,
              ),
            );
          }
          options.add(
            MediaFormatOption(
              id: 'fx_photos',
              label: photoUrls.length > 1
                  ? 'Semua Foto (${photoUrls.length} gambar)'
                  : 'Foto HD',
              subtitle: 'JPG Resolusi Asli',
              extension: _guessImageExt(photoUrls.first),
              kind: MediaKind.image,
              engine: DownloadEngine.directHttp,
              directUrl: photoUrls.first,
              galleryUrls: photoUrls,
            ),
          );
        }
      }

      if (options.isEmpty) return null;

      return MediaInfo(
        originalUrl: originalUrl,
        platform: MediaPlatform.x,
        title: text.isNotEmpty ? text : 'Post X @$authorName ($tweetId)',
        author: authorName,
        thumbnailUrl: thumb,
        duration: duration,
        extractorLabel: 'X Direct Engine',
        options: options,
        selectableItems: selectableItems,
        creatorProfileUrl:
            authorName.isNotEmpty ? 'https://x.com/$authorName' : null,
      );
    } catch (_) {
      return null;
    }
  }

  // ===========================================================================
  // INSTAGRAM: Full Profile Feed (ALL Photos + Carousels + Reels), Canonical /share/
  //            resolver, GraphQL & Embed (NEVER photo for Reel!)
  // ===========================================================================

  /// Extracts ALL media from an Instagram profile:
  /// 1) ALL Sorotan / Highlights (read-only GET `highlights_tray` + `reels_media`
  ///    — NEVER calls `/seen/` so your account is never sent to viewer lists!)
  /// 2) ALL Feed Posts & Multi-Slide Carousels (`feed/user` + `web_profile_info`)
  /// 3) ALL Reels including Reels hidden from the main grid (`clips/user`)
  Future<MediaInfo?> extractInstagramProfile(
    String originalUrl,
    String username, {
    String cookieHeader = '',
  }) async {
    final cleanUser = username.replaceFirst('@', '').trim();
    if (cleanUser.isEmpty) return null;

    String csrf = '';
    if (cookieHeader.isNotEmpty) {
      final m = RegExp(r'(?:^|;\s*)csrftoken=([^;]+)').firstMatch(cookieHeader);
      if (m != null) csrf = m.group(1)!.trim();
    }

    final apiHeaders = <String, String>{
      'User-Agent': _desktopChromeUa,
      'Accept': '*/*',
      'Accept-Language': 'en-US,en;q=0.9',
      'Origin': 'https://www.instagram.com',
      'Referer': 'https://www.instagram.com/$cleanUser/',
      'Sec-Fetch-Dest': 'empty',
      'Sec-Fetch-Mode': 'cors',
      'Sec-Fetch-Site': 'same-origin',
      'X-IG-App-ID': '936619743392459',
      'X-ASBD-ID': '129477',
      'X-IG-WWW-Claim': '0',
      'X-Requested-With': 'XMLHttpRequest',
      if (csrf.isNotEmpty) 'X-CSRFToken': csrf,
      if (cookieHeader.isNotEmpty) 'Cookie': cookieHeader,
    };
    // CDN media/thumbnail URLs do NOT require session cookies (and sending huge
    // or non-ASCII cookies to cdninstagram.com/fbcdn.net can break previews!)
    const mediaHeaders = <String, String>{
      'User-Agent': _desktopChromeUa,
      'Referer': 'https://www.instagram.com/',
    };

    final highlightItems = <SelectableMediaItem>[];
    final feedAndReelItems = <SelectableMediaItem>[];
    final indexById = <String, int>{};
    String resolvedUserId = '';

    void appendFeedItemList(List<SelectableMediaItem> parsed) {
      for (final it in parsed) {
        final existingIdx = indexById[it.id];
        if (existingIdx == null) {
          indexById[it.id] = feedAndReelItems.length;
          feedAndReelItems.add(it);
        } else {
          // Upgrade existing entry if the newer source (e.g. clips/user) has
          // direct video URLs or better Reel metadata!
          final prev = feedAndReelItems[existingIdx];
          final betterMedia = it.galleryUrls.length > prev.galleryUrls.length ||
              (prev.directUrl == null && it.directUrl != null);
          final upgradeToReel =
              !prev.badgeLabel.toLowerCase().startsWith('reel') &&
                  it.badgeLabel.toLowerCase().startsWith('reel');
          if (betterMedia || upgradeToReel) {
            feedAndReelItems[existingIdx] = it;
          }
        }
      }
    }

    // 1. Paginated v1 username feed API (ALL photos, carousels & feed Reels — ZERO page limit!)
    try {
      String? maxId;
      final seenCursors = <String>{};
      while (true) {
        final qp = <String, dynamic>{'count': 33};
        if (maxId != null && maxId.isNotEmpty) qp['max_id'] = maxId;

        Response<dynamic> res = await _dio.get<dynamic>(
          'https://www.instagram.com/api/v1/feed/user/$cleanUser/username/',
          queryParameters: qp,
          options: Options(
            headers: apiHeaders,
            validateStatus: (s) => s != null && s < 500,
          ),
        );
        if (res.statusCode == 429) {
          await Future<void>.delayed(const Duration(milliseconds: 1600));
          res = await _dio.get<dynamic>(
            'https://www.instagram.com/api/v1/feed/user/$cleanUser/username/',
            queryParameters: qp,
            options: Options(
              headers: apiHeaders,
              validateStatus: (s) => s != null && s < 500,
            ),
          );
        }
        if (res.statusCode != 200) break;
        final body =
            res.data is String ? jsonDecode(res.data as String) : res.data;
        if (body is! Map) break;
        final rawItems = body['items'] as List?;
        if (rawItems == null || rawItems.isEmpty) break;

        if (resolvedUserId.isEmpty) {
          for (final r in rawItems) {
            if (r is Map && r['user'] is Map) {
              final pk = (r['user']['pk'] ?? r['user']['id'])?.toString().trim() ?? '';
              if (pk.isNotEmpty) {
                resolvedUserId = pk;
                break;
              }
            }
          }
        }

        final before = feedAndReelItems.length;
        appendFeedItemList(
          parseInstagramFeedV1Items(
            rawItems,
            fallbackAuthor: cleanUser,
            headers: mediaHeaders,
          ),
        );

        final moreAvailable = body['more_available'] == true;
        final nextMaxId = body['next_max_id']?.toString().trim();
        if (!moreAvailable ||
            nextMaxId == null ||
            nextMaxId.isEmpty ||
            !seenCursors.add(nextMaxId) ||
            feedAndReelItems.length == before) {
          break;
        }
        maxId = nextMaxId;
        await Future<void>.delayed(const Duration(milliseconds: 180));
      }
    } catch (_) {}

    // 2. Always resolve numeric userId via web_profile_info if still missing
    //    (needed for Reels tab `clips/user` AND Sorotan/Highlights `highlights_tray`!)
    if (resolvedUserId.isEmpty || feedAndReelItems.isEmpty) {
      try {
        final infoRes = await _dio.get<dynamic>(
          'https://www.instagram.com/api/v1/users/web_profile_info/',
          queryParameters: {'username': cleanUser},
          options: Options(
            headers: apiHeaders,
            validateStatus: (s) => s != null && s < 500,
          ),
        );
        if (infoRes.statusCode == 200) {
          final body = infoRes.data is String
              ? jsonDecode(infoRes.data as String)
              : infoRes.data;
          if (body is Map) {
            final user = body['data']?['user'] as Map?;
            if (user != null) {
              final uid = user['id']?.toString().trim() ?? '';
              if (uid.isNotEmpty) resolvedUserId = uid;

              final edges =
                  user['edge_owner_to_timeline_media']?['edges'] as List?;
              if (edges != null && edges.isNotEmpty) {
                appendFeedItemList(
                  parseInstagramTimelineEdges(
                    edges,
                    fallbackAuthor: cleanUser,
                    headers: mediaHeaders,
                  ),
                );
              }

              // Fallback numeric feed if username feed returned nothing while logged in (ZERO page limit!)
              if (feedAndReelItems.length <= 12 &&
                  resolvedUserId.isNotEmpty &&
                  cookieHeader.isNotEmpty) {
                String? maxId;
                final seenCursors = <String>{};
                while (true) {
                  final qp = <String, dynamic>{'count': 33};
                  if (maxId != null && maxId.isNotEmpty) qp['max_id'] = maxId;
                  Response<dynamic> feedRes = await _dio.get<dynamic>(
                    'https://www.instagram.com/api/v1/feed/user/$resolvedUserId/',
                    queryParameters: qp,
                    options: Options(
                      headers: apiHeaders,
                      validateStatus: (s) => s != null && s < 500,
                    ),
                  );
                  if (feedRes.statusCode == 429) {
                    await Future<void>.delayed(const Duration(milliseconds: 1600));
                    feedRes = await _dio.get<dynamic>(
                      'https://www.instagram.com/api/v1/feed/user/$resolvedUserId/',
                      queryParameters: qp,
                      options: Options(
                        headers: apiHeaders,
                        validateStatus: (s) => s != null && s < 500,
                      ),
                    );
                  }
                  if (feedRes.statusCode != 200) break;
                  final fBody = feedRes.data is String
                      ? jsonDecode(feedRes.data as String)
                      : feedRes.data;
                  if (fBody is! Map) break;
                  final rawItems = fBody['items'] as List?;
                  if (rawItems == null || rawItems.isEmpty) break;
                  final before = feedAndReelItems.length;
                  appendFeedItemList(
                    parseInstagramFeedV1Items(
                      rawItems,
                      fallbackAuthor: cleanUser,
                      headers: mediaHeaders,
                    ),
                  );
                  final more = fBody['more_available'] == true;
                  final nextId = fBody['next_max_id']?.toString().trim();
                  if (!more ||
                      nextId == null ||
                      nextId.isEmpty ||
                      !seenCursors.add(nextId) ||
                      feedAndReelItems.length == before) {
                    break;
                  }
                  maxId = nextId;
                  await Future<void>.delayed(const Duration(milliseconds: 180));
                }
              }
            }
          }
        }
      } catch (_) {}
    }

    // 3. Dedicated Reels Tab API (`api/v1/clips/user/`): captures ALL Reels
    //    including Reels NOT shared to the main profile grid — ZERO page limit!
    if (resolvedUserId.isNotEmpty && cookieHeader.isNotEmpty) {
      try {
        final reelsHeaders = <String, String>{
          ...apiHeaders,
          'Referer': 'https://www.instagram.com/$cleanUser/reels/',
        };
        String? clipsMaxId;
        final seenCursors = <String>{};
        String pageSize = '30';
        while (true) {
          final formData = <String, dynamic>{
            'target_user_id': resolvedUserId,
            'page_size': pageSize,
            'include_feed_video': 'true',
            if (clipsMaxId != null && clipsMaxId.isNotEmpty)
              'max_id': clipsMaxId,
          };
          Response<dynamic> clipsRes = await _dio.post<dynamic>(
            'https://www.instagram.com/api/v1/clips/user/',
            data: formData,
            options: Options(
              contentType: Headers.formUrlEncodedContentType,
              headers: reelsHeaders,
              validateStatus: (s) => s != null && s < 500,
            ),
          );
          if (clipsRes.statusCode == 400 && pageSize == '30' && clipsMaxId == null) {
            pageSize = '12';
            continue;
          }
          if (clipsRes.statusCode == 429) {
            await Future<void>.delayed(const Duration(milliseconds: 1600));
            clipsRes = await _dio.post<dynamic>(
              'https://www.instagram.com/api/v1/clips/user/',
              data: formData,
              options: Options(
                contentType: Headers.formUrlEncodedContentType,
                headers: reelsHeaders,
                validateStatus: (s) => s != null && s < 500,
              ),
            );
          }
          if (clipsRes.statusCode != 200) break;
          final cBody = clipsRes.data is String
              ? jsonDecode(clipsRes.data as String)
              : clipsRes.data;
          if (cBody is! Map) break;
          final rawClips = cBody['items'] as List?;
          if (rawClips == null || rawClips.isEmpty) break;

          final unwrapped = rawClips
              .whereType<Map>()
              .map((entry) => entry['media'] is Map ? entry['media'] : entry)
              .toList(growable: false);
          final parsedClips = parseInstagramFeedV1Items(
            unwrapped,
            fallbackAuthor: cleanUser,
            headers: mediaHeaders,
            forceReel: true,
          );
          appendFeedItemList(parsedClips);

          final paging = cBody['paging_info'] as Map?;
          final more = paging?['more_available'] == true;
          final nextMax = paging?['max_id']?.toString().trim();
          if (!more ||
              nextMax == null ||
              nextMax.isEmpty ||
              !seenCursors.add(nextMax)) {
            break;
          }
          clipsMaxId = nextMax;
          await Future<void>.delayed(const Duration(milliseconds: 180));
        }
      } catch (_) {}
    }

    // 4. ALL Sorotan / Highlights (STRICTLY read-only GET requests — NEVER calls
    //    `/api/v2/media/seen/` so viewer status is never sent to Instagram!)
    if (resolvedUserId.isNotEmpty && cookieHeader.isNotEmpty) {
      try {
        final trayRes = await _dio.get<dynamic>(
          'https://www.instagram.com/api/v1/highlights/$resolvedUserId/highlights_tray/',
          options: Options(
            headers: apiHeaders,
            validateStatus: (s) => s != null && s < 500,
          ),
        );
        if (trayRes.statusCode == 200) {
          final tBody = trayRes.data is String
              ? jsonDecode(trayRes.data as String)
              : trayRes.data;
          final trayList = tBody is Map ? tBody['tray'] as List? : null;
          if (trayList != null && trayList.isNotEmpty) {
            final trayMeta = <String, ({String title, String? cover})>{};
            final orderedIds = <String>[];
            for (final tr in trayList) {
              if (tr is! Map) continue;
              final rawId = tr['id']?.toString().trim() ?? '';
              if (rawId.isEmpty) continue;
              final hlId = rawId.startsWith('highlight:')
                  ? rawId
                  : 'highlight:$rawId';
              final title = tr['title']?.toString().trim() ?? 'Sorotan';
              final cover = tr['cover_media']?['cropped_image_version']?['url']
                      ?.toString() ??
                  tr['cover_media']?['full_image_version']?['url']?.toString();
              if (!trayMeta.containsKey(hlId)) {
                trayMeta[hlId] = (
                  title: title.isNotEmpty ? title : 'Sorotan',
                  cover: (cover != null && cover.startsWith('http'))
                      ? cover
                      : null,
                );
                orderedIds.add(hlId);
              }
            }

            // Fetch Highlight slides in safe batches of 8 trays
            for (int start = 0; start < orderedIds.length; start += 8) {
              final batch = orderedIds.sublist(
                start,
                start + 8 > orderedIds.length ? orderedIds.length : start + 8,
              );
              final query = batch
                  .map((id) => 'reel_ids=${Uri.encodeQueryComponent(id)}')
                  .join('&');
              final mediaRes = await _dio.get<dynamic>(
                'https://www.instagram.com/api/v1/feed/reels_media/?$query',
                options: Options(
                  headers: apiHeaders,
                  validateStatus: (s) => s != null && s < 500,
                ),
              );
              if (mediaRes.statusCode != 200) continue;
              final mBody = mediaRes.data is String
                  ? jsonDecode(mediaRes.data as String)
                  : mediaRes.data;
              if (mBody is Map) {
                highlightItems.addAll(
                  parseInstagramHighlightsPayload(
                    mBody,
                    trayMeta: trayMeta,
                    fallbackAuthor: cleanUser,
                    headers: mediaHeaders,
                  ),
                );
              }
              if (start + 8 < orderedIds.length) {
                await Future<void>.delayed(const Duration(milliseconds: 180));
              }
            }
          }
        }
      } catch (_) {}
    }

    final allItems = <SelectableMediaItem>[
      ...highlightItems,
      ...feedAndReelItems,
    ];
    if (allItems.isEmpty) return null;

    final reelsCount = feedAndReelItems
        .where((e) => e.badgeLabel.toLowerCase().startsWith('reel'))
        .length;
    final postsCount = feedAndReelItems.length - reelsCount;
    final summaryParts = <String>[
      if (highlightItems.isNotEmpty) '${highlightItems.length} Sorotan',
      if (postsCount > 0) '$postsCount Post',
      if (reelsCount > 0) '$reelsCount Reel',
    ];
    final summarySuffix = summaryParts.isNotEmpty
        ? ' (${summaryParts.join(', ')})'
        : ' (${allItems.length} media)';

    final profileUrl = 'https://www.instagram.com/$cleanUser/';
    return MediaInfo(
      originalUrl: profileUrl,
      platform: MediaPlatform.instagram,
      title: 'Profil Instagram @$cleanUser$summarySuffix',
      author: cleanUser,
      thumbnailUrl: allItems
          .map((e) => e.thumbnailUrl)
          .whereType<String>()
          .firstOrNull,
      thumbnailHeaders: mediaHeaders,
      extractorLabel: 'Instagram Profil Lengkap',
      options: const [],
      selectableItems: allItems,
      isBulkProfile: true,
      creatorProfileUrl: profileUrl,
    );
  }

  /// Parses Instagram `api/v1/feed/reels_media/?reel_ids=highlight:...` payload
  /// (handling both `reels` Map and `reels_media` List shapes) into 1 selectable
  /// Highlight album item per Sorotan containing ALL its photos & videos.
  static List<SelectableMediaItem> parseInstagramHighlightsPayload(
    Map<dynamic, dynamic> body, {
    Map<String, ({String title, String? cover})> trayMeta = const {},
    required String fallbackAuthor,
    Map<String, String> headers = const {},
  }) {
    final trays = <Map<dynamic, dynamic>>[];
    if (body['reels_media'] is List) {
      for (final r in body['reels_media'] as List) {
        if (r is Map) trays.add(r);
      }
    } else if (body['reels'] is Map) {
      for (final v in (body['reels'] as Map).values) {
        if (v is Map) trays.add(v);
      }
    }

    final out = <SelectableMediaItem>[];
    final seenIds = <String>{};

    for (final tray in trays) {
      final rawId = tray['id']?.toString().trim() ?? '';
      if (rawId.isEmpty) continue;
      final numericId = rawId.replaceFirst(RegExp(r'^highlight:'), '');
      if (numericId.isEmpty || !seenIds.add(numericId)) continue;

      final hlKey = rawId.startsWith('highlight:') ? rawId : 'highlight:$numericId';
      final meta = trayMeta[hlKey];
      final rawTitle = (tray['title']?.toString().trim().isNotEmpty == true)
          ? tray['title'].toString().trim()
          : (meta?.title ?? 'Sorotan');
      final author =
          (tray['user']?['username']?.toString().trim().isNotEmpty == true)
              ? tray['user']['username'].toString().trim()
              : fallbackAuthor;

      final coverFromTray =
          tray['cover_media']?['cropped_image_version']?['url']?.toString() ??
              tray['cover_media']?['full_image_version']?['url']?.toString();
      String? thumb = (coverFromTray != null && coverFromTray.startsWith('http'))
          ? coverFromTray
          : meta?.cover;

      final rawSlides = tray['items'] as List?;
      if (rawSlides == null || rawSlides.isEmpty) continue;

      final mediaUrls = <String>[];
      int photoCount = 0;
      int videoCount = 0;

      for (final slide in rawSlides) {
        if (slide is! Map) continue;
        final sVid = _bestIgVideoUrl(slide['video_versions']);
        final sImg = _bestIgImageUrl(slide['image_versions2']);
        thumb ??= sImg;
        if (sVid != null) {
          mediaUrls.add(sVid);
          videoCount++;
        } else if (sImg != null) {
          mediaUrls.add(sImg);
          photoCount++;
        }
      }

      if (mediaUrls.isEmpty) continue;
      final isPureVideo = videoCount > 0 && photoCount == 0;
      out.add(
        SelectableMediaItem(
          id: 'ig_hl_$numericId',
          title: 'Sorotan: $rawTitle',
          thumbnailUrl: thumb ?? mediaUrls.first,
          directUrl: mediaUrls.first,
          galleryUrls: mediaUrls,
          sourcePostUrl:
              'https://www.instagram.com/stories/highlights/$numericId/',
          extension: isPureVideo ? 'mp4' : 'jpg',
          kind: isPureVideo ? MediaKind.video : MediaKind.image,
          engine: DownloadEngine.directHttp,
          headers: headers,
          badgeLabel: 'Sorotan (${mediaUrls.length})',
          author: author,
        ),
      );
    }

    return out;
  }

  static String? _bestIgImageUrl(dynamic imageVersions2) {
    if (imageVersions2 is! Map) return null;
    final candidates = imageVersions2['candidates'] as List?;
    if (candidates == null || candidates.isEmpty) return null;
    String? best;
    int bestArea = -1;
    for (final c in candidates) {
      if (c is! Map) continue;
      final u = c['url']?.toString() ?? '';
      if (!u.startsWith('http')) continue;
      final area =
          ((c['width'] as num?)?.toInt() ?? 0) * ((c['height'] as num?)?.toInt() ?? 0);
      if (best == null || area > bestArea) {
        bestArea = area;
        best = u;
      }
    }
    return best;
  }

  static String? _bestIgVideoUrl(dynamic videoVersions) {
    if (videoVersions is! List || videoVersions.isEmpty) return null;
    String? best;
    int bestW = -1;
    for (final v in videoVersions) {
      if (v is! Map) continue;
      final u = v['url']?.toString() ?? '';
      if (!u.startsWith('http')) continue;
      final w = (v['width'] as num?)?.toInt() ?? 0;
      if (best == null || w > bestW) {
        bestW = w;
        best = u;
      }
    }
    return best;
  }

  /// Parses Instagram `/api/v1/feed/user/` or `/api/v1/clips/user/` JSON items
  /// (photos, multi-slide carousels, Reels & videos) into `SelectableMediaItem`s.
  static List<SelectableMediaItem> parseInstagramFeedV1Items(
    List<dynamic> rawItems, {
    required String fallbackAuthor,
    Map<String, String> headers = const {},
    bool forceReel = false,
  }) {
    final out = <SelectableMediaItem>[];
    final seenCodes = <String>{};

    for (final raw in rawItems) {
      if (raw is! Map) continue;
      final code = raw['code']?.toString().trim() ?? '';
      if (code.isEmpty || !seenCodes.add(code)) continue;

      final author = (raw['user']?['username']?.toString().trim().isNotEmpty == true)
          ? raw['user']['username'].toString().trim()
          : fallbackAuthor;
      final caption = raw['caption']?['text']?.toString().trim() ?? '';
      final mediaType = (raw['media_type'] as num?)?.toInt() ?? 1;
      final productType = raw['product_type']?.toString().toLowerCase() ?? '';
      final isReel = forceReel || productType == 'clips';

      final mediaUrls = <String>[];
      String? thumb = _bestIgImageUrl(raw['image_versions2']);
      int photoCount = 0;
      int videoCount = 0;

      final carousel = raw['carousel_media'] as List?;
      final inlineVideoUrl = _bestIgVideoUrl(raw['video_versions']) ??
          ((raw['video_url']?.toString().startsWith('http') ?? false)
              ? raw['video_url'].toString()
              : null);
      final isVideoEntry =
          forceReel || mediaType == 2 || productType == 'clips' || inlineVideoUrl != null;

      if (mediaType == 8 && carousel != null && carousel.isNotEmpty) {
        for (final slide in carousel) {
          if (slide is! Map) continue;
          final sVid = _bestIgVideoUrl(slide['video_versions']) ??
              ((slide['video_url']?.toString().startsWith('http') ?? false)
                  ? slide['video_url'].toString()
                  : null);
          final sImg = _bestIgImageUrl(slide['image_versions2']);
          thumb ??= sImg;
          if (sVid != null) {
            mediaUrls.add(sVid);
            videoCount++;
          } else if (sImg != null) {
            mediaUrls.add(sImg);
            photoCount++;
          }
        }
      } else if (isVideoEntry) {
        if (inlineVideoUrl != null) {
          mediaUrls.add(inlineVideoUrl);
        }
        // Always mark video/Reel as video even if video_versions wasn't inlined
        // so it downloads as MP4 via post-level extraction instead of cover JPG!
        videoCount++;
      } else {
        if (thumb != null) {
          mediaUrls.add(thumb);
          photoCount++;
        }
      }

      if (mediaUrls.isEmpty && thumb == null) continue;
      final totalSlides = photoCount + videoCount;
      final durSec = (raw['video_duration'] as num?)?.round() ?? 0;
      final badge = totalSlides > 1
          ? '$totalSlides Slide'
          : (isReel
              ? (durSec > 0
                  ? 'Reel ${durSec ~/ 60}:${(durSec % 60).toString().padLeft(2, '0')}'
                  : 'Reel')
              : (videoCount > 0 ? 'Video' : 'Foto'));

      final postSegment = isReel ? 'reel' : 'p';
      final isPureVideo = videoCount > 0 && photoCount == 0;
      out.add(
        SelectableMediaItem(
          id: 'ig_prof_$code',
          title: caption.isNotEmpty ? caption : 'Instagram_$code',
          thumbnailUrl: thumb ?? (mediaUrls.isNotEmpty ? mediaUrls.first : null),
          directUrl: mediaUrls.isNotEmpty ? mediaUrls.first : null,
          galleryUrls: mediaUrls,
          sourcePostUrl: 'https://www.instagram.com/$postSegment/$code/',
          extension: isPureVideo ? 'mp4' : 'jpg',
          kind: isPureVideo ? MediaKind.video : MediaKind.image,
          engine: mediaUrls.isNotEmpty
              ? DownloadEngine.directHttp
              : DownloadEngine.ytDlp,
          headers: headers,
          badgeLabel: badge,
          author: author,
        ),
      );
    }

    return out;
  }

  /// Parses Instagram `edge_owner_to_timeline_media.edges` (from `web_profile_info`)
  /// into `SelectableMediaItem`s supporting single photos, sidecar carousels & videos.
  static List<SelectableMediaItem> parseInstagramTimelineEdges(
    List<dynamic> edges, {
    required String fallbackAuthor,
    Map<String, String> headers = const {},
  }) {
    final out = <SelectableMediaItem>[];
    final seenCodes = <String>{};

    for (final edge in edges) {
      final node = edge is Map ? edge['node'] : null;
      if (node is! Map) continue;
      final code = node['shortcode']?.toString().trim() ?? '';
      if (code.isEmpty || !seenCodes.add(code)) continue;

      final author = (node['owner']?['username']?.toString().trim().isNotEmpty == true)
          ? node['owner']['username'].toString().trim()
          : fallbackAuthor;
      final captionEdges = node['edge_media_to_caption']?['edges'] as List?;
      final caption = (captionEdges != null && captionEdges.isNotEmpty)
          ? (captionEdges.first?['node']?['text']?.toString().trim() ?? '')
          : '';
      final thumb = (node['display_url'] ?? node['thumbnail_src'])?.toString();

      final mediaUrls = <String>[];
      int photoCount = 0;
      int videoCount = 0;

      final sidecar = node['edge_sidecar_to_children']?['edges'] as List?;
      if (sidecar != null && sidecar.isNotEmpty) {
        for (final sEdge in sidecar) {
          final sn = sEdge is Map ? sEdge['node'] : null;
          if (sn is! Map) continue;
          final sVid = sn['video_url']?.toString() ?? '';
          final sImg = sn['display_url']?.toString() ?? '';
          if (sn['is_video'] == true && sVid.startsWith('http')) {
            mediaUrls.add(sVid);
            videoCount++;
          } else if (sImg.startsWith('http')) {
            mediaUrls.add(sImg);
            photoCount++;
          }
        }
      } else if (node['is_video'] == true) {
        final vUrl = node['video_url']?.toString() ?? '';
        if (vUrl.startsWith('http')) mediaUrls.add(vUrl);
        videoCount++;
      } else if (thumb != null && thumb.startsWith('http')) {
        mediaUrls.add(thumb);
        photoCount++;
      }

      final isReel = node['product_type']?.toString().toLowerCase() == 'clips';
      final totalSlides = photoCount + videoCount;
      final badge = totalSlides > 1
          ? '$totalSlides Slide'
          : (isReel ? 'Reel' : (videoCount > 0 ? 'Video' : 'Foto'));
      final isPureVideo = videoCount > 0 && photoCount == 0;
      final seg = isReel ? 'reel' : 'p';

      out.add(
        SelectableMediaItem(
          id: 'ig_prof_$code',
          title: caption.isNotEmpty ? caption : 'Instagram_$code',
          thumbnailUrl: thumb,
          directUrl: mediaUrls.isNotEmpty ? mediaUrls.first : null,
          galleryUrls: mediaUrls,
          sourcePostUrl: 'https://www.instagram.com/$seg/$code/',
          extension: isPureVideo ? 'mp4' : 'jpg',
          kind: isPureVideo ? MediaKind.video : MediaKind.image,
          engine: mediaUrls.isNotEmpty
              ? DownloadEngine.directHttp
              : DownloadEngine.ytDlp,
          headers: headers,
          badgeLabel: badge,
          author: author,
        ),
      );
    }

    return out;
  }

  Future<String> resolveInstagramUrl(String url) async {
    final lower = url.toLowerCase();
    if (!lower.contains('/share/') &&
        !lower.contains('instagr.am') &&
        !lower.contains('ig.me')) {
      return url;
    }
    try {
      return await _resolveRedirects(url, userAgent: _desktopChromeUa);
    } catch (_) {
      return url;
    }
  }

  Future<MediaInfo?> extractInstagramDirect(
    String url, {
    String cookieHeader = '',
  }) async {
    try {
      final canonical = await resolveInstagramUrl(url);
      final lowerCanon = canonical.toLowerCase();

      // Direct Highlight link (`instagram.com/stories/highlights/<id>/`) — read-only GET!
      final hlMatch = RegExp(
        r'/stories/highlights/(\d+)',
        caseSensitive: false,
      ).firstMatch(canonical);
      if (hlMatch != null) {
        return await _extractInstagramSingleHighlight(
          canonical,
          hlMatch.group(1)!,
          cookieHeader: cookieHeader,
        );
      }

      final isReelUrl = lowerCanon.contains('/reel/') ||
          lowerCanon.contains('/reels/') ||
          lowerCanon.contains('/tv/');

      final codeMatch = RegExp(
        r'/(?:reel|reels|p|tv)/([A-Za-z0-9_-]{5,30})',
        caseSensitive: false,
      ).firstMatch(canonical);
      if (codeMatch == null) return null;
      final shortcode = codeMatch.group(1)!;

      // Attempt 1 (FASTEST & MOST RELIABLE for Reels, Carousels & Posts when logged in):
      // Convert shortcode -> numeric media_id & call authenticated /api/v1/media/{id}/info/
      if (cookieHeader.isNotEmpty) {
        final v1Info = await _tryInstagramMediaInfoV1(
          canonical,
          shortcode,
          isReelUrl: isReelUrl,
          cookieHeader: cookieHeader,
        );
        if (v1Info != null && v1Info.options.isNotEmpty) {
          return v1Info;
        }
      }

      final gqlInfo = await _tryInstagramGraphQl(
        canonical,
        shortcode,
        isReelUrl: isReelUrl,
        cookieHeader: cookieHeader,
      );
      if (gqlInfo != null && gqlInfo.options.isNotEmpty) {
        return gqlInfo;
      }

      final embedInfo = await _tryInstagramEmbed(
        canonical,
        shortcode,
        isReelUrl: isReelUrl,
      );
      if (embedInfo != null && embedInfo.options.isNotEmpty) {
        return embedInfo;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Decodes a standard Instagram shortcode (<= 11 chars) into its numeric `media_id`
  /// for direct authenticated `/api/v1/media/{id}/info/` lookup.
  static String? instagramShortcodeToMediaId(String shortcode) {
    const alphabet =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    if (shortcode.isEmpty || shortcode.length > 11) return null;
    var id = BigInt.zero;
    for (int i = 0; i < shortcode.length; i++) {
      final idx = alphabet.indexOf(shortcode[i]);
      if (idx < 0) return null;
      id = (id * BigInt.from(64)) + BigInt.from(idx);
    }
    return id.toString();
  }

  Future<MediaInfo?> _tryInstagramMediaInfoV1(
    String canonicalUrl,
    String shortcode, {
    required bool isReelUrl,
    required String cookieHeader,
  }) async {
    final mediaId = instagramShortcodeToMediaId(shortcode);
    if (mediaId == null || cookieHeader.isEmpty) return null;
    try {
      String csrf = '';
      final cm = RegExp(r'(?:^|;\s*)csrftoken=([^;]+)').firstMatch(cookieHeader);
      if (cm != null) csrf = cm.group(1)!.trim();

      final res = await _dio.get<dynamic>(
        'https://www.instagram.com/api/v1/media/$mediaId/info/',
        options: Options(
          headers: {
            'User-Agent': _desktopChromeUa,
            'Accept': '*/*',
            'Origin': 'https://www.instagram.com',
            'Referer': canonicalUrl,
            'Sec-Fetch-Dest': 'empty',
            'Sec-Fetch-Mode': 'cors',
            'Sec-Fetch-Site': 'same-origin',
            'X-IG-App-ID': '936619743392459',
            'X-ASBD-ID': '129477',
            'X-IG-WWW-Claim': '0',
            'X-Requested-With': 'XMLHttpRequest',
            if (csrf.isNotEmpty) 'X-CSRFToken': csrf,
            'Cookie': cookieHeader,
          },
          validateStatus: (s) => s != null && s < 500,
        ),
      );
      if (res.statusCode != 200) return null;
      final body = res.data is String ? jsonDecode(res.data as String) : res.data;
      if (body is! Map) return null;
      final items = body['items'] as List?;
      if (items == null || items.isEmpty || items.first is! Map) return null;

      final parsedItems = parseInstagramFeedV1Items(
        [items.first],
        fallbackAuthor: 'Instagram',
        headers: const {
          'User-Agent': _desktopChromeUa,
          'Referer': 'https://www.instagram.com/',
        },
        forceReel: isReelUrl,
      );
      if (parsedItems.isEmpty) return null;
      final item = parsedItems.first;
      final urls = item.galleryUrls;
      if (urls.isEmpty) return null;

      final options = <MediaFormatOption>[];
      final selectable = <SelectableMediaItem>[];
      final photoUrls = <String>[];
      int vidIdx = 1;

      for (int i = 0; i < urls.length; i++) {
        final u = urls[i];
        final isVid = u.toLowerCase().contains('.mp4') ||
            u.toLowerCase().contains('/v/t50.') ||
            (urls.length == 1 && item.kind == MediaKind.video);
        if (isVid) {
          options.add(
            MediaFormatOption(
              id: 'ig_v1_vid_$vidIdx',
              label: urls.length > 1 ? 'Video #$vidIdx HD MP4' : 'Video HD MP4',
              subtitle: isReelUrl ? 'MP4 • Instagram Reel' : 'MP4 • Instagram Direct',
              extension: 'mp4',
              kind: MediaKind.video,
              engine: DownloadEngine.directHttp,
              directUrl: u,
              headers: item.headers,
            ),
          );
          vidIdx++;
        } else if (!isReelUrl) {
          photoUrls.add(u);
        }
      }

      if (photoUrls.isNotEmpty) {
        for (int i = 0; i < photoUrls.length; i++) {
          selectable.add(
            SelectableMediaItem(
              id: 'ig_v1_photo_$i',
              title: photoUrls.length > 1 ? '${item.title} (${i + 1})' : item.title,
              thumbnailUrl: photoUrls[i],
              directUrl: photoUrls[i],
              extension: 'jpg',
              kind: MediaKind.image,
              engine: DownloadEngine.directHttp,
              headers: item.headers,
              badgeLabel: 'Foto ${i + 1}',
              author: item.author,
            ),
          );
        }
        options.add(
          MediaFormatOption(
            id: 'ig_v1_photos',
            label: photoUrls.length > 1
                ? 'Semua Foto (${photoUrls.length} slide)'
                : 'Foto HD',
            subtitle: 'JPG Resolusi Asli',
            extension: 'jpg',
            kind: MediaKind.image,
            engine: DownloadEngine.directHttp,
            directUrl: photoUrls.first,
            galleryUrls: photoUrls,
            headers: item.headers,
          ),
        );
      }

      if (options.isEmpty) return null;
      final author = item.author ?? 'Instagram';
      return MediaInfo(
        originalUrl: canonicalUrl,
        platform: MediaPlatform.instagram,
        title: item.title,
        author: author,
        thumbnailUrl: item.thumbnailUrl,
        thumbnailHeaders: item.headers,
        extractorLabel: 'Instagram Media API',
        options: options,
        selectableItems: selectable,
        creatorProfileUrl: author.isNotEmpty && author != 'Instagram'
            ? 'https://www.instagram.com/$author/'
            : null,
      );
    } catch (_) {
      return null;
    }
  }

  /// Extracts a single Instagram Sorotan / Highlight link directly via read-only
  /// `reels_media` GET (never calls `/seen/`!).
  Future<MediaInfo?> _extractInstagramSingleHighlight(
    String canonicalUrl,
    String highlightId, {
    String cookieHeader = '',
  }) async {
    if (cookieHeader.isEmpty) return null;
    try {
      String csrf = '';
      final m = RegExp(r'(?:^|;\s*)csrftoken=([^;]+)').firstMatch(cookieHeader);
      if (m != null) csrf = m.group(1)!.trim();
      final apiHeaders = <String, String>{
        'User-Agent': _desktopChromeUa,
        'Accept': '*/*',
        'Origin': 'https://www.instagram.com',
        'Referer': 'https://www.instagram.com/',
        'Sec-Fetch-Dest': 'empty',
        'Sec-Fetch-Mode': 'cors',
        'Sec-Fetch-Site': 'same-origin',
        'X-IG-App-ID': '936619743392459',
        'X-ASBD-ID': '129477',
        'X-IG-WWW-Claim': '0',
        'X-Requested-With': 'XMLHttpRequest',
        if (csrf.isNotEmpty) 'X-CSRFToken': csrf,
        'Cookie': cookieHeader,
      };
      const mediaHeaders = <String, String>{
        'User-Agent': _desktopChromeUa,
        'Referer': 'https://www.instagram.com/',
      };

      final hlParam = Uri.encodeQueryComponent('highlight:$highlightId');
      final res = await _dio.get<dynamic>(
        'https://www.instagram.com/api/v1/feed/reels_media/?reel_ids=$hlParam',
        options: Options(
          headers: apiHeaders,
          validateStatus: (s) => s != null && s < 500,
        ),
      );
      if (res.statusCode != 200) return null;
      final body = res.data is String ? jsonDecode(res.data as String) : res.data;
      if (body is! Map) return null;

      final parsed = parseInstagramHighlightsPayload(
        body,
        fallbackAuthor: 'Instagram',
        headers: mediaHeaders,
      );
      if (parsed.isEmpty) return null;
      final hl = parsed.first;
      final urls = hl.galleryUrls;
      if (urls.isEmpty) return null;

      final selectable = <SelectableMediaItem>[];
      for (int i = 0; i < urls.length; i++) {
        final u = urls[i];
        final isVid = u.toLowerCase().contains('.mp4') ||
            u.toLowerCase().contains('/v/t50.');
        selectable.add(
          SelectableMediaItem(
            id: 'ig_hl_${highlightId}_$i',
            title: '${hl.title} (${i + 1})',
            thumbnailUrl: isVid ? hl.thumbnailUrl : u,
            directUrl: u,
            extension: isVid ? 'mp4' : 'jpg',
            kind: isVid ? MediaKind.video : MediaKind.image,
            engine: DownloadEngine.directHttp,
            headers: mediaHeaders,
            badgeLabel: isVid ? 'Video ${i + 1}' : 'Foto ${i + 1}',
            author: hl.author,
          ),
        );
      }

      return MediaInfo(
        originalUrl: canonicalUrl,
        platform: MediaPlatform.instagram,
        title: hl.title,
        author: hl.author ?? 'Instagram',
        thumbnailUrl: hl.thumbnailUrl,
        thumbnailHeaders: mediaHeaders,
        extractorLabel: 'Instagram Sorotan',
        options: [
          MediaFormatOption(
            id: 'ig_hl_all_$highlightId',
            label: 'Semua Media Sorotan (${urls.length} file)',
            subtitle: 'Foto & Video HD • Instagram Sorotan',
            extension: hl.extension,
            kind: hl.kind,
            engine: DownloadEngine.directHttp,
            directUrl: urls.first,
            galleryUrls: urls,
            headers: mediaHeaders,
          ),
        ],
        selectableItems: selectable,
        creatorProfileUrl: (hl.author != null &&
                hl.author!.isNotEmpty &&
                hl.author != 'Instagram')
            ? 'https://www.instagram.com/${hl.author}/'
            : null,
      );
    } catch (_) {
      return null;
    }
  }

  Future<MediaInfo?> _tryInstagramGraphQl(
    String canonicalUrl,
    String shortcode, {
    required bool isReelUrl,
    String cookieHeader = '',
  }) async {
    try {
      final pathSeg = isReelUrl ? 'reel' : 'p';
      final pageRes = await _dio.get<String>(
        'https://www.instagram.com/$pathSeg/$shortcode/',
        options: Options(
          responseType: ResponseType.plain,
          headers: {
            'User-Agent': _desktopChromeUa,
            'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
            'Accept-Language': 'en-US,en;q=0.9',
            if (cookieHeader.isNotEmpty) 'Cookie': cookieHeader,
          },
        ),
      );

      final html = pageRes.data ?? '';
      final lsdMatch = RegExp(r'"LSD",\[\],\{"token":"([^"]+)"').firstMatch(html);
      final lsd = lsdMatch?.group(1) ?? 'AVqbxe3J_YA';

      final rawSetCookies = pageRes.headers['set-cookie'] ?? const <String>[];
      final cookiePairs = <String>[];
      String csrf = '';
      if (cookieHeader.isNotEmpty) {
        cookiePairs.add(cookieHeader);
        final cm = RegExp(r'(?:^|;\s*)csrftoken=([^;]+)').firstMatch(cookieHeader);
        if (cm != null) csrf = cm.group(1)!.trim();
      }
      for (final sc in rawSetCookies) {
        final pair = sc.split(';').first.trim();
        if (pair.contains('=')) {
          cookiePairs.add(pair);
          if (pair.startsWith('csrftoken=')) {
            csrf = pair.substring('csrftoken='.length);
          }
        }
      }

      const docIds = ['10015901848480474', '8845758582119845'];
      for (final docId in docIds) {
        final variables = jsonEncode({
          'shortcode': shortcode,
          'fetch_comment_count': 0,
          'fetch_related_profile_media_count': 0,
          'parent_comment_count': 0,
          'child_comment_count': 0,
          'fetch_like_count': 0,
          'fetch_tagged_user_count': null,
          'fetch_preview_comment_count': 0,
          'has_threaded_comments': false,
          'hoisted_comment_id': null,
          'hoisted_reply_id': null,
        });

        final res = await _dio.post<dynamic>(
          'https://www.instagram.com/api/graphql',
          data: {
            'av': '0',
            '__d': 'www',
            '__user': '0',
            '__a': '1',
            'lsd': lsd,
            'fb_api_caller_class': 'RelayModern',
            'fb_api_req_friendly_name': 'PolarisPostActionLoadPostQueryQuery',
            'variables': variables,
            'server_timestamps': 'true',
            'doc_id': docId,
          },
          options: Options(
            contentType: Headers.formUrlEncodedContentType,
            headers: {
              'User-Agent': _desktopChromeUa,
              'X-FB-LSD': lsd,
              'X-IG-App-ID': '936619743392459',
              'X-ASBD-ID': '129477',
              if (csrf.isNotEmpty) 'X-CSRFToken': csrf,
              if (cookiePairs.isNotEmpty) 'Cookie': cookiePairs.join('; '),
              'Origin': 'https://www.instagram.com',
              'Referer': 'https://www.instagram.com/p/$shortcode/',
              'Sec-Fetch-Site': 'same-origin',
            },
          ),
        );

        final body = res.data is String ? jsonDecode(res.data as String) : res.data;
        if (body is! Map) continue;
        final media = body['data']?['xdt_shortcode_media'];
        if (media is! Map) continue;

        final parsed = _parseInstagramMediaNode(
          canonicalUrl,
          shortcode,
          media,
          isReelUrl: isReelUrl,
        );
        if (parsed != null) return parsed;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<MediaInfo?> _tryInstagramEmbed(
    String canonicalUrl,
    String shortcode, {
    required bool isReelUrl,
  }) async {
    try {
      final pathSegment = isReelUrl ? 'reel' : 'p';
      final res = await _dio.get<String>(
        'https://www.instagram.com/$pathSegment/$shortcode/embed/captioned/',
        options: Options(
          responseType: ResponseType.plain,
          headers: {
            'User-Agent': _desktopChromeUa,
            'Accept-Language': 'en-US,en;q=0.9',
          },
        ),
      );

      final html = res.data ?? '';
      if (html.isEmpty) return null;

      final options = <MediaFormatOption>[];
      final videoMatch = RegExp(r'"video_url"\s*:\s*("(?:\\.|[^"\\])*")').firstMatch(html);
      String? thumb;
      final displayMatch = RegExp(r'"display_url"\s*:\s*("(?:\\.|[^"\\])*")').firstMatch(html);
      if (displayMatch != null) {
        thumb = jsonDecode(displayMatch.group(1)!).toString();
      }
      String author = 'Instagram';
      final userMatch = RegExp(r'"username"\s*:\s*"([^"]+)"').firstMatch(html);
      if (userMatch != null) {
        author = userMatch.group(1)!;
      }

      if (videoMatch != null) {
        final videoUrl = jsonDecode(videoMatch.group(1)!).toString();
        if (videoUrl.startsWith('http')) {
          options.add(
            MediaFormatOption(
              id: 'ig_embed_vid',
              label: 'Video HD MP4',
              subtitle: 'Instagram Direct',
              extension: 'mp4',
              kind: MediaKind.video,
              engine: DownloadEngine.directHttp,
              directUrl: videoUrl,
              headers: const {'User-Agent': _desktopChromeUa},
            ),
          );
        }
      } else if (!isReelUrl && thumb != null && thumb.startsWith('http')) {
        // CRITICAL FIX: Never return cover photo for a Reel URL when video_url is missing!
        options.add(
          MediaFormatOption(
            id: 'ig_embed_img',
            label: 'Foto HD',
            subtitle: 'JPG Resolusi Asli',
            extension: 'jpg',
            kind: MediaKind.image,
            engine: DownloadEngine.directHttp,
            directUrl: thumb,
            galleryUrls: [thumb],
            headers: const {'User-Agent': _desktopChromeUa},
          ),
        );
      }

      if (options.isEmpty) return null;

      return MediaInfo(
        originalUrl: canonicalUrl,
        platform: MediaPlatform.instagram,
        title: 'Instagram_$shortcode',
        author: author,
        thumbnailUrl: thumb,
        extractorLabel: 'Instagram Direct Engine',
        options: options,
      );
    } catch (_) {
      return null;
    }
  }

  MediaInfo? _parseInstagramMediaNode(
    String canonicalUrl,
    String shortcode,
    Map media, {
    required bool isReelUrl,
  }) {
    final owner = media['owner'] as Map?;
    final author = (owner?['username']?.toString() ??
            owner?['full_name']?.toString() ??
            'Instagram')
        .trim();

    String title = 'Instagram_$shortcode';
    final captionEdges = media['edge_media_to_caption']?['edges'] as List?;
    if (captionEdges != null && captionEdges.isNotEmpty) {
      final captionText = captionEdges.first?['node']?['text']?.toString().trim();
      if (captionText != null && captionText.isNotEmpty) {
        title = captionText;
      }
    }

    final thumb = media['display_url']?.toString();
    final options = <MediaFormatOption>[];
    final selectableItems = <SelectableMediaItem>[];
    final photoUrls = <String>[];
    int vidIndex = 1;

    final sidecar = media['edge_sidecar_to_children']?['edges'] as List?;
    if (sidecar != null && sidecar.isNotEmpty) {
      for (final edge in sidecar) {
        final node = edge?['node'];
        if (node is! Map) continue;
        final isVid = node['is_video'] == true;
        if (isVid && node['video_url'] != null) {
          options.add(
            MediaFormatOption(
              id: 'ig_sc_vid_$vidIndex',
              label: 'Video Slide #$vidIndex HD',
              subtitle: 'MP4 • Instagram Carousel',
              extension: 'mp4',
              kind: MediaKind.video,
              engine: DownloadEngine.directHttp,
              directUrl: node['video_url'].toString(),
              headers: const {'User-Agent': _desktopChromeUa},
            ),
          );
          vidIndex++;
        } else if (node['display_url'] != null) {
          photoUrls.add(node['display_url'].toString());
        }
      }
    } else {
      final resolvedVideoUrl =
          (media['video_url']?.toString().startsWith('http') ?? false)
              ? media['video_url'].toString()
              : _bestIgVideoUrl(media['video_versions']);
      final isVid = media['is_video'] == true || resolvedVideoUrl != null;
      if (isVid && resolvedVideoUrl != null) {
        final durSec = (media['video_duration'] as num?)?.round();
        options.add(
          MediaFormatOption(
            id: 'ig_vid',
            label: 'Video HD MP4',
            subtitle: 'MP4 • Instagram Direct',
            extension: 'mp4',
            kind: MediaKind.video,
            engine: DownloadEngine.directHttp,
            directUrl: resolvedVideoUrl,
            headers: const {
              'User-Agent': _desktopChromeUa,
              'Referer': 'https://www.instagram.com/',
            },
          ),
        );
        return MediaInfo(
          originalUrl: canonicalUrl,
          platform: MediaPlatform.instagram,
          title: title,
          author: author,
          thumbnailUrl: thumb,
          duration: durSec != null && durSec > 0 ? Duration(seconds: durSec) : null,
          extractorLabel: 'Instagram GraphQL',
          options: options,
          creatorProfileUrl:
              author.isNotEmpty && author != 'Instagram'
                  ? 'https://www.instagram.com/$author/'
                  : null,
        );
      } else if (!isReelUrl && thumb != null && thumb.startsWith('http')) {
        photoUrls.add(thumb);
      }
    }

    if (photoUrls.isNotEmpty) {
      for (int i = 0; i < photoUrls.length; i++) {
        selectableItems.add(
          SelectableMediaItem(
            id: 'ig_photo_$i',
            title: photoUrls.length > 1 ? '$title (${i + 1})' : title,
            thumbnailUrl: photoUrls[i],
            directUrl: photoUrls[i],
            extension: 'jpg',
            kind: MediaKind.image,
            engine: DownloadEngine.directHttp,
            headers: const {'User-Agent': _desktopChromeUa},
            badgeLabel: 'Foto ${i + 1}',
            author: author,
          ),
        );
      }
      options.add(
        MediaFormatOption(
          id: 'ig_photos',
          label: photoUrls.length > 1
              ? 'Semua Foto (${photoUrls.length} slide)'
              : 'Foto HD',
          subtitle: 'JPG Resolusi Asli',
          extension: 'jpg',
          kind: MediaKind.image,
          engine: DownloadEngine.directHttp,
          directUrl: photoUrls.first,
          galleryUrls: photoUrls,
          headers: const {'User-Agent': _desktopChromeUa},
        ),
      );
    }

    if (options.isEmpty) return null;

    return MediaInfo(
      originalUrl: canonicalUrl,
      platform: MediaPlatform.instagram,
      title: title,
      author: author,
      thumbnailUrl: thumb ?? (photoUrls.isNotEmpty ? photoUrls.first : null),
      extractorLabel: 'Instagram GraphQL',
      options: options,
      selectableItems: selectableItems,
      creatorProfileUrl:
          author.isNotEmpty && author != 'Instagram'
              ? 'https://www.instagram.com/$author/'
              : null,
    );
  }

  Future<String> _resolveRedirects(String url, {required String userAgent}) async {
    String current = url;
    for (int hop = 0; hop < 6; hop++) {
      final response = await _dio.get<dynamic>(
        current,
        options: Options(
          followRedirects: false,
          responseType: ResponseType.plain,
          headers: {'User-Agent': userAgent},
          validateStatus: (s) => s != null && s < 400,
        ),
      );
      final location = response.headers.value('location');
      if (location == null || location.isEmpty) break;
      current = Uri.parse(current).resolve(location).toString();
      if (_extractDouyinId(current) != null) break;
    }
    return current;
  }

  String? _extractDouyinId(String url) {
    final patterns = [
      RegExp(r'/(?:video|note|slides)/(\d{15,22})'),
      RegExp(r'[?&]modal_id=(\d{15,22})'),
      RegExp(r'share/(?:video|note)/(\d{15,22})'),
    ];
    for (final p in patterns) {
      final m = p.firstMatch(url);
      if (m != null) return m.group(1);
    }
    return null;
  }

  Map<String, dynamic>? _parseDouyinRouterData(String html) {
    final marker = RegExp(r'window\._ROUTER_DATA\s*=\s*');
    final match = marker.firstMatch(html);
    if (match == null) return null;

    final start = match.end;
    final endTag = html.indexOf('</script>', start);
    if (endTag == -1) return null;

    var rawJson = html.substring(start, endTag).trim();
    if (rawJson.endsWith(';')) {
      rawJson = rawJson.substring(0, rawJson.length - 1).trim();
    }

    final decoded = jsonDecode(rawJson);
    if (decoded is! Map) return null;
    final loaderData = decoded['loaderData'];
    if (loaderData is! Map) return null;

    for (final value in loaderData.values) {
      if (value is! Map) continue;
      final videoInfoRes = value['videoInfoRes'];
      if (videoInfoRes is Map) {
        final itemList = videoInfoRes['item_list'];
        if (itemList is List && itemList.isNotEmpty && itemList.first is Map) {
          return Map<String, dynamic>.from(itemList.first as Map);
        }
      }
    }
    return null;
  }

  String _cleanDouyinVideoUrl(String rawUrl) {
    return rawUrl
        .replaceAll('playwm', 'play')
        .replaceFirst('http://', 'https://');
  }

  String? _firstUrlFromMap(Map? obj) {
    if (obj == null) return null;
    final list = obj['url_list'];
    if (list is List) {
      for (final u in list) {
        final s = u?.toString() ?? '';
        if (s.startsWith('http')) return s;
      }
    }
    return null;
  }

  String? _pickBestImageUrl(List? list) {
    if (list == null || list.isEmpty) return null;
    final urls = list
        .map((e) => e?.toString() ?? '')
        .where((s) => s.startsWith('http'))
        .toList();
    if (urls.isEmpty) return null;
    final jpeg = urls.firstWhere(
      (u) => u.contains('.jpeg') || u.contains('.jpg') || u.contains('.png'),
      orElse: () => urls.first,
    );
    return jpeg.replaceFirst('http://', 'https://');
  }

  String _guessImageExt(String url) {
    final lower = url.toLowerCase();
    if (lower.contains('.png')) return 'png';
    if (lower.contains('.webp')) return 'webp';
    if (lower.contains('.gif')) return 'gif';
    return 'jpg';
  }
}
