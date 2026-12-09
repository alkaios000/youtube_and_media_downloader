import 'dart:convert';
import 'dart:io';

import '../models/media_info.dart';
import '../models/media_platform.dart';
import 'direct_extractors.dart';
import 'native_bridge.dart';

class MediaExtractorService {
  final NativeBridge bridge;
  final DirectExtractors _direct;

  MediaExtractorService({
    required this.bridge,
    DirectExtractors? directExtractors,
  }) : _direct = directExtractors ?? DirectExtractors();

  DirectExtractors get directExtractors => _direct;

  Future<MediaInfo> analyzeLink({
    required String rawInput,
    String? cookiesPath,
  }) async {
    var detection = UrlParser.inspect(rawInput);
    if (detection == null) {
      throw Exception(
        'Link tidak valid. Tempelkan tautan media atau profil (YouTube, TikTok, Douyin, Instagram, X, Pixiv, Facebook).',
      );
    }

    // Resolve TikTok & Douyin short links (vt.tiktok.com / v.douyin.com / share/user/)
    // first so shared profile links are detected accurately as Bulk Profile!
    if (detection.platform == MediaPlatform.tiktok) {
      final resolved = await _direct.resolveTikTokUrl(detection.cleanUrl);
      if (resolved != detection.cleanUrl) {
        final reinspected = UrlParser.inspect(resolved);
        if (reinspected != null) {
          detection = reinspected;
        }
      }
    } else if (detection.platform == MediaPlatform.douyin) {
      final resolved = await _direct.resolveDouyinUrl(detection.cleanUrl);
      if (resolved != detection.cleanUrl) {
        final reinspected = UrlParser.inspect(resolved);
        if (reinspected != null) {
          detection = reinspected;
        }
      }
    }

    final cleanUrl = detection.cleanUrl;
    final platform = detection.platform;

    // 1. Pixiv (single artwork, R-18, Ugoira OR user profile / bookmarks / username bulk!)
    if (platform == MediaPlatform.pixiv) {
      final cookieHeader = await _safeCookieHeader('https://www.pixiv.net/');
      String customCookies = '';
      if (cookiesPath != null && cookiesPath.isNotEmpty) {
        try {
          final f = File(cookiesPath);
          if (await f.exists()) {
            customCookies = await f.readAsString();
          }
        } catch (_) {}
      }
      final pixivInfo = await _direct.extractPixiv(
        cleanUrl,
        cookieHeader: cookieHeader,
        customCookies: customCookies,
      );
      if (pixivInfo != null) return pixivInfo;
      throw Exception(
        'Gagal memuat karya/profil Pixiv. Untuk karya R-18 / khusus member, login dulu lewat Login Browser Pixiv (dan pastikan opsi R-18 aktif di akun Pixiv).',
      );
    }

    // 2. Profile / Playlist Bulk Extraction (YouTube, TikTok, Instagram, X, Facebook, Douyin)
    if (detection.isBulk) {
      return _analyzeProfileOrPlaylist(detection, cookiesPath: cookiesPath);
    }

    // 3. Douyin single post (v.douyin.com / douyin.com / iesdouyin.com)
    if (platform == MediaPlatform.douyin) {
      final directDouyin = await _direct.extractDouyin(cleanUrl);
      if (directDouyin != null && directDouyin.options.isNotEmpty) {
        return directDouyin;
      }

      try {
        final sniffed = await bridge.sniffMedia(
          url: cleanUrl,
          platform: 'douyin',
          timeoutMs: 16000,
        );
        final fromSniffer = _buildMediaInfoFromSniff(
          originalUrl: cleanUrl,
          platform: MediaPlatform.douyin,
          sniffed: sniffed,
          extractorLabel: 'Douyin Browser Engine',
          strictVideoOnly: false,
        );
        if (fromSniffer != null) return fromSniffer;
      } catch (_) {}

      try {
        return await _extractWithYtDlp(cleanUrl, platform, cookiesPath);
      } catch (e) {
        throw Exception(
          'Gagal mengambil video Douyin. Coba login singkat lewat Pengaturan -> Login Browser (Douyin), lalu ulangi.\n(${_friendlyError(e)})',
        );
      }
    }

    // 4. Instagram single Reel / Post / Carousel / Highlight
    if (platform == MediaPlatform.instagram) {
      final canonicalUrl = await _direct.resolveInstagramUrl(cleanUrl);
      final lowerCanon = canonicalUrl.toLowerCase();
      final isHighlightUrl = lowerCanon.contains('/stories/highlights/');
      final isReelUrl = lowerCanon.contains('/reel/') ||
          lowerCanon.contains('/reels/') ||
          lowerCanon.contains('/tv/');

      // For Highlights, call read-only Highlight API first (never sends /seen/!)
      if (isHighlightUrl) {
        final igCookie = await _safeCookieHeader('https://www.instagram.com/');
        final directHl = await _direct.extractInstagramDirect(
          canonicalUrl,
          cookieHeader: igCookie,
        );
        if (directHl != null && directHl.options.isNotEmpty) {
          return directHl;
        }
        throw Exception(
          'Sorotan Instagram memerlukan login akun. Tekan "Login Browser Instagram" sekali saja, lalu ulangi.',
        );
      }

      final igCookie = await _safeCookieHeader('https://www.instagram.com/');

      // Attempt A (when logged in): Direct Media v1 API + GraphQL (10x faster than yt-dlp
      // and reliably extracts Reels MP4 + Carousels + Posts!)
      if (igCookie.contains('sessionid=')) {
        final directIgFirst = await _direct.extractInstagramDirect(
          canonicalUrl,
          cookieHeader: igCookie,
        );
        if (directIgFirst != null && directIgFirst.options.isNotEmpty) {
          final hasVideo =
              directIgFirst.options.any((o) => o.kind == MediaKind.video);
          if (!isReelUrl || hasVideo) {
            return directIgFirst;
          }
        }
      }

      // Attempt B: yt-dlp (returns real MP4 video+audio for Reels when accessible / logged in)
      try {
        final ytInfo = await _extractWithYtDlp(canonicalUrl, platform, cookiesPath);
        if (ytInfo.options.isNotEmpty) return ytInfo;
      } catch (_) {}

      // Attempt C: Direct GraphQL + Embed (anonymous / fallback; strictly rejects cover-only photo for Reels!)
      if (!igCookie.contains('sessionid=')) {
        final directIg = await _direct.extractInstagramDirect(
          canonicalUrl,
          cookieHeader: igCookie,
        );
        if (directIg != null && directIg.options.isNotEmpty) {
          final hasVideo = directIg.options.any((o) => o.kind == MediaKind.video);
          if (!isReelUrl || hasVideo) {
            return directIg;
          }
        }
      }

      // Attempt C: Native Android Chromium WebView Sniffer (extracts embedded `video_versions` JSON for Reels!)
      try {
        final sniffed = await bridge.sniffMedia(
          url: canonicalUrl,
          platform: 'instagram',
          timeoutMs: 16000,
        );
        final fromSniffer = _buildMediaInfoFromSniff(
          originalUrl: canonicalUrl,
          platform: MediaPlatform.instagram,
          sniffed: sniffed,
          extractorLabel: 'Instagram Browser Engine',
          strictVideoOnly: isReelUrl,
        );
        if (fromSniffer != null) return fromSniffer;
      } catch (_) {}

      throw Exception(
        isReelUrl
            ? 'Instagram membatasi stream video Reel ini tanpa login. Tekan tombol Login Browser Instagram sekali saja, lalu coba lagi.'
            : 'Instagram membatasi akses anonim untuk post ini. Login lewat Pengaturan -> Login Browser (Instagram) sekali saja, lalu ulangi.',
      );
    }

    // 5. Facebook Reel / Watch / Video / Photo
    if (platform == MediaPlatform.facebook) {
      final canonicalUrl = await _direct.resolveFacebookUrl(cleanUrl);
      try {
        final ytInfo = await _extractWithYtDlp(canonicalUrl, platform, cookiesPath);
        if (ytInfo.options.isNotEmpty) return ytInfo;
      } catch (_) {}

      try {
        final sniffed = await bridge.sniffMedia(
          url: canonicalUrl,
          platform: 'facebook',
          timeoutMs: 16000,
        );
        final fromSniffer = _buildMediaInfoFromSniff(
          originalUrl: canonicalUrl,
          platform: MediaPlatform.facebook,
          sniffed: sniffed,
          extractorLabel: 'Facebook Browser Engine',
          strictVideoOnly: false,
        );
        if (fromSniffer != null) return fromSniffer;
      } catch (_) {}

      throw Exception(
        'Gagal mengambil media Facebook. Pastikan postingan bersifat publik, atau login sekali di Pengaturan -> Login Browser (Facebook).',
      );
    }

    // 6. TikTok — yt-dlp first, fallback to TikWM (great for photo slideshows & rate-limits)
    if (platform == MediaPlatform.tiktok) {
      try {
        final info = await _extractWithYtDlp(cleanUrl, platform, cookiesPath);
        if (info.options.isNotEmpty) return info;
      } catch (_) {}
      final fallback = await _direct.extractTikTokFallback(cleanUrl);
      if (fallback != null && fallback.options.isNotEmpty) {
        return fallback;
      }
      throw Exception(
        'Gagal mengambil media TikTok. Pastikan tautan publik dan coba lagi.',
      );
    }

    // 7. X (Twitter) — yt-dlp first, fallback to vxtwitter/fxtwitter (videos + multi-photo picker!)
    if (platform == MediaPlatform.x) {
      try {
        final info = await _extractWithYtDlp(cleanUrl, platform, cookiesPath);
        if (info.options.isNotEmpty) return info;
      } catch (_) {}
      final fallback = await _direct.extractXFallback(cleanUrl);
      if (fallback != null && fallback.options.isNotEmpty) {
        return fallback;
      }
      throw Exception(
        'Tidak ditemukan video atau foto pada post X ini, atau post bersifat privat.',
      );
    }

    // 8. YouTube and other supported sites via native yt-dlp engine
    try {
      return await _extractWithYtDlp(cleanUrl, platform, cookiesPath);
    } catch (e) {
      throw Exception(_friendlyError(e));
    }
  }

  Future<MediaInfo> _analyzeProfileOrPlaylist(
    LinkDetection detection, {
    String? cookiesPath,
  }) async {
    final cleanUrl = detection.cleanUrl;
    final platform = detection.platform;

    // 1. Instagram Profile: ALWAYS use full profile extractors FIRST (Sorotan +
    //    photos + multi-slide carousels + Reels!). If the Reels API returned 0
    //    Reels, automatically supplement from WebView `/reels/` tab and merge!
    if (platform == MediaPlatform.instagram) {
      final handle = detection.usernameHint?.replaceFirst('@', '').trim() ?? '';
      if (handle.isNotEmpty) {
        final igCookie = await _safeCookieHeader('https://www.instagram.com/');
        final directProfile = await _direct.extractInstagramProfile(
          cleanUrl,
          handle,
          cookieHeader: igCookie,
        );
        if (directProfile != null && directProfile.selectableItems.isNotEmpty) {
          final hasReels = directProfile.selectableItems.any(
            (e) =>
                e.badgeLabel.toLowerCase().startsWith('reel') ||
                (e.sourcePostUrl?.toLowerCase().contains('/reel/') ?? false),
          );
          if (!hasReels) {
            try {
              final reelsSniff = await bridge.sniffProfileItems(
                url: 'https://www.instagram.com/$handle/reels/',
                platform: 'instagram',
                timeoutMs: 32000,
              );
              final reelsProfile = _buildProfileFromSniff(
                originalUrl: 'https://www.instagram.com/$handle/reels/',
                platform: MediaPlatform.instagram,
                sniffed: reelsSniff,
                usernameHint: handle,
              );
              if (reelsProfile != null &&
                  reelsProfile.selectableItems.isNotEmpty) {
                return _mergeInstagramProfileResults(
                  directProfile,
                  reelsProfile.selectableItems,
                  handle,
                );
              }
            } catch (_) {}
          }
          return directProfile;
        }
      }

      var igLoginRequired = false;
      MediaInfo? mainSniffProfile;
      try {
        final sniffed = await bridge.sniffProfileItems(
          url: cleanUrl,
          platform: 'instagram',
          timeoutMs: 42000,
        );
        igLoginRequired = sniffed.loginRequired;
        mainSniffProfile = _buildProfileFromSniff(
          originalUrl: cleanUrl,
          platform: MediaPlatform.instagram,
          sniffed: sniffed,
          usernameHint: detection.usernameHint,
        );
      } catch (_) {}

      if (handle.isNotEmpty && !igLoginRequired) {
        try {
          final reelsSniff = await bridge.sniffProfileItems(
            url: 'https://www.instagram.com/$handle/reels/',
            platform: 'instagram',
            timeoutMs: 32000,
          );
          final reelsProfile = _buildProfileFromSniff(
            originalUrl: 'https://www.instagram.com/$handle/reels/',
            platform: MediaPlatform.instagram,
            sniffed: reelsSniff,
            usernameHint: handle,
          );
          if (mainSniffProfile != null &&
              reelsProfile != null &&
              reelsProfile.selectableItems.isNotEmpty) {
            return _mergeInstagramProfileResults(
              mainSniffProfile,
              reelsProfile.selectableItems,
              handle,
            );
          } else if (mainSniffProfile == null &&
              reelsProfile != null &&
              reelsProfile.selectableItems.isNotEmpty) {
            return reelsProfile;
          }
        } catch (_) {}
      }

      if (mainSniffProfile != null &&
          mainSniffProfile.selectableItems.isNotEmpty) {
        return mainSniffProfile;
      }

      // Last resort only if both full-profile paths yielded nothing
      try {
        final rawJson = await bridge.extractProfileItems(
          url: cleanUrl,
          cookiesPath: cookiesPath,
        );
        final parsed = parseYtDlpFlatPlaylistJson(
          rawJson,
          cleanUrl,
          platform,
          usernameHint: detection.usernameHint,
        );
        if (parsed != null && parsed.selectableItems.isNotEmpty) {
          return parsed;
        }
      } catch (_) {}

      throw Exception(
        igLoginRequired
            ? 'Instagram memerlukan login untuk memuat seluruh postingan foto, carousel, Reel & Sorotan profil ini. Tekan "Login Browser Instagram" sekali saja, lalu ulangi.'
            : 'Gagal memuat postingan profil Instagram. Pastikan akun publik atau tekan "Login Browser Instagram" sekali saja, lalu ulangi.',
      );
    }

    // 2. Douyin Profile: ALWAYS use Chromium WebView Profile Scraper FIRST
    //    (intercepts /aweme/v1/web/aweme/post/ -> ALL mixed videos without
    //    watermark AND multi-photo notes with ZERO limit!).
    if (platform == MediaPlatform.douyin) {
      var dyLoginRequired = false;
      try {
        final sniffed = await bridge.sniffProfileItems(
          url: cleanUrl,
          platform: 'douyin',
          timeoutMs: 42000,
        );
        dyLoginRequired = sniffed.loginRequired;
        final fromSniff = _buildProfileFromSniff(
          originalUrl: cleanUrl,
          platform: MediaPlatform.douyin,
          sniffed: sniffed,
          usernameHint: detection.usernameHint,
        );
        if (fromSniff != null && fromSniff.selectableItems.isNotEmpty) {
          return fromSniff;
        }
      } catch (_) {}

      try {
        final rawJson = await bridge.extractProfileItems(
          url: cleanUrl,
          cookiesPath: cookiesPath,
        );
        final parsed = parseYtDlpFlatPlaylistJson(
          rawJson,
          cleanUrl,
          platform,
          usernameHint: detection.usernameHint,
        );
        if (parsed != null && parsed.selectableItems.isNotEmpty) {
          return parsed;
        }
      } catch (_) {}

      throw Exception(
        dyLoginRequired
            ? 'Douyin meminta login untuk memuat daftar video & foto profil ini. Tekan "Login Browser Douyin" sekali saja, lalu ulangi.'
            : 'Gagal memuat daftar video & foto profil Douyin. Tekan "Login Browser Douyin" sekali saja lalu ulangi (pastikan profil bersifat publik).',
      );
    }

    // 2. X (Twitter) Profile: open `/media` in Chromium WebView with live
    //    `UserMedia` GraphQL interception (gets ALL photos, multi-photo tweets,
    //    GIFs & videos!), with public syndication timeline fallback when logged out.
    if (platform == MediaPlatform.x) {
      final handle = detection.usernameHint?.replaceFirst('@', '').trim() ?? '';
      var xLoginRequired = false;

      try {
        final sniffed = await bridge.sniffProfileItems(
          url: cleanUrl,
          platform: 'x',
          timeoutMs: 45000,
        );
        xLoginRequired = sniffed.loginRequired;
        final fromSniff = _buildProfileFromSniff(
          originalUrl: cleanUrl,
          platform: MediaPlatform.x,
          sniffed: sniffed,
          usernameHint: detection.usernameHint,
        );
        if (fromSniff != null && fromSniff.selectableItems.isNotEmpty) {
          return fromSniff;
        }
      } catch (_) {}

      // Public timeline fallback (works for many public accounts even before logging in!)
      if (handle.isNotEmpty) {
        final pubX = await _direct.extractXProfilePublic(cleanUrl, handle);
        if (pubX != null && pubX.selectableItems.isNotEmpty) {
          return pubX;
        }
      }

      throw Exception(
        xLoginRequired
            ? 'X (Twitter) memblokir tab Media profil tanpa login. Tekan tombol "Login Browser X (Twitter)" sekali saja, lalu ulangi untuk memuat seluruh foto & video.'
            : 'Gagal memuat foto & video dari profil X (Twitter). Tekan tombol "Login Browser X (Twitter)" sekali saja (atau pastikan akun publik), lalu ulangi.',
      );
    }

    // 3. YouTube / TikTok / Facebook / Douyin: try yt-dlp --flat-playlist first
    try {
      final rawJson = await bridge.extractProfileItems(
        url: cleanUrl,
        cookiesPath: cookiesPath,
      );
      final parsed = parseYtDlpFlatPlaylistJson(
        rawJson,
        cleanUrl,
        platform,
        usernameHint: detection.usernameHint,
      );
      if (parsed != null && parsed.selectableItems.isNotEmpty) {
        return parsed;
      }
    } catch (_) {}

    // 4. TikTok profile fallback chain:
    //    (a) Native Android Chromium WebView Profile Scraper (scrolls real TikTok page -> ALL reels/videos!)
    //    (b) Direct SSR HTML hydration fallback
    //    (c) TikWM fallback (if reachable)
    if (platform == MediaPlatform.tiktok) {
      try {
        final sniffed = await bridge.sniffProfileItems(
          url: cleanUrl,
          platform: 'tiktok',
          timeoutMs: 32000,
        );
        final fromSniff = _buildProfileFromSniff(
          originalUrl: cleanUrl,
          platform: MediaPlatform.tiktok,
          sniffed: sniffed,
          usernameHint: detection.usernameHint,
        );
        if (fromSniff != null && fromSniff.selectableItems.isNotEmpty) {
          return fromSniff;
        }
      } catch (_) {}

      if (detection.usernameHint?.isNotEmpty ?? false) {
        final tkCookie = await _safeCookieHeader('https://www.tiktok.com/');
        final ssrProfile = await _direct.extractTikTokProfileDirectHtml(
          cleanUrl,
          detection.usernameHint!,
          cookieHeader: tkCookie,
        );
        if (ssrProfile != null && ssrProfile.selectableItems.isNotEmpty) {
          return ssrProfile;
        }

        final ttProfile = await _direct.extractTikTokProfileFallback(
          cleanUrl,
          detection.usernameHint!,
        );
        if (ttProfile != null && ttProfile.selectableItems.isNotEmpty) {
          return ttProfile;
        }
      }
    }

    throw Exception(
      'Gagal memuat daftar media dari profil ${platform.label}. Pastikan akun bersifat publik atau login lewat Pengaturan -> Login Browser (${platform.label}) terlebih dahulu.',
    );
  }

  MediaInfo? _buildProfileFromSniff({
    required String originalUrl,
    required MediaPlatform platform,
    required SniffedProfileResult sniffed,
    String? usernameHint,
  }) {
    if (sniffed.items.isEmpty) return null;
    final creator = (sniffed.creator.isNotEmpty
            ? sniffed.creator
            : (usernameHint ?? platform.label))
        .replaceFirst('@', '')
        .trim();
    // Keep headers clean & ASCII-safe (NO raw session Cookie header on public CDN
    // image/video URLs — avoids Dart HttpClient FormatException & CDN 400 errors!).
    final cleanUa = sniffed.userAgent.replaceAll(RegExp(r'[^\x20-\x7E]'), '').trim();
    final sharedHeaders = <String, String>{
      if (cleanUa.isNotEmpty) 'User-Agent': cleanUa,
      if (platform == MediaPlatform.instagram)
        'Referer': 'https://www.instagram.com/'
      else if (platform == MediaPlatform.x)
        'Referer': 'https://x.com/'
      else if (platform == MediaPlatform.douyin)
        'Referer': 'https://www.douyin.com/'
      else if (platform == MediaPlatform.tiktok)
        'Referer': 'https://www.tiktok.com/',
    };

    final items = <SelectableMediaItem>[];
    for (int i = 0; i < sniffed.items.length; i++) {
      final raw = sniffed.items[i];
      final isImg = raw.kind.toLowerCase() == 'image';
      final hasDirect = raw.mediaUrls.isNotEmpty;
      final firstDirect = hasDirect ? raw.mediaUrls.first : null;
      final ext = firstDirect != null
          ? _guessExtFromDirectUrl(firstDirect, isImg ? 'jpg' : 'mp4')
          : (isImg ? 'jpg' : 'mp4');
      items.add(
        SelectableMediaItem(
          id: 'sniff_prof_${platform.name}_${raw.id.isNotEmpty ? raw.id : i}',
          title: raw.title.isNotEmpty ? raw.title : '${platform.label}_${raw.id}',
          thumbnailUrl: raw.thumbnail.startsWith('http') ? raw.thumbnail : null,
          directUrl: firstDirect,
          galleryUrls: raw.mediaUrls,
          sourcePostUrl: raw.url,
          extension: ext,
          kind: isImg ? MediaKind.image : MediaKind.video,
          engine: hasDirect ? DownloadEngine.directHttp : DownloadEngine.ytDlp,
          headers: sharedHeaders,
          badgeLabel: raw.badge.isNotEmpty ? raw.badge : '#${i + 1}',
          author: raw.author.isNotEmpty ? raw.author : creator,
        ),
      );
    }

    final profileUrl = (platform == MediaPlatform.x && creator.isNotEmpty)
        ? 'https://x.com/$creator'
        : (platform == MediaPlatform.instagram && creator.isNotEmpty)
            ? 'https://www.instagram.com/$creator/'
            : (sniffed.finalUrl.startsWith('http')
                ? sniffed.finalUrl
                : originalUrl);

    return MediaInfo(
      originalUrl: profileUrl,
      platform: platform,
      title: 'Profil ${platform.label} @$creator (${items.length} media)',
      author: creator,
      thumbnailUrl: items
          .map((e) => e.thumbnailUrl)
          .whereType<String>()
          .firstOrNull,
      thumbnailHeaders: sharedHeaders,
      extractorLabel: '${platform.label} Browser Profil',
      options: const [],
      selectableItems: items,
      isBulkProfile: true,
      creatorProfileUrl: profileUrl,
    );
  }

  MediaInfo _mergeInstagramProfileResults(
    MediaInfo base,
    List<SelectableMediaItem> extraItems,
    String handle,
  ) {
    final merged = List<SelectableMediaItem>.from(base.selectableItems);
    final idxByKey = <String, int>{};
    for (int i = 0; i < merged.length; i++) {
      idxByKey[merged[i].markerKey] = i;
    }
    for (final it in extraItems) {
      final key = it.markerKey;
      final existingIdx = idxByKey[key];
      if (existingIdx == null) {
        idxByKey[key] = merged.length;
        merged.add(it);
      } else {
        final prev = merged[existingIdx];
        final betterMedia = it.galleryUrls.length > prev.galleryUrls.length ||
            (prev.directUrl == null && it.directUrl != null);
        if (betterMedia) {
          merged[existingIdx] = it;
        }
      }
    }

    final hlCount =
        merged.where((e) => e.badgeLabel.toLowerCase().startsWith('sorotan')).length;
    final reelCount =
        merged.where((e) => e.badgeLabel.toLowerCase().startsWith('reel')).length;
    final postCount = merged.length - hlCount - reelCount;
    final parts = <String>[
      if (hlCount > 0) '$hlCount Sorotan',
      if (postCount > 0) '$postCount Post',
      if (reelCount > 0) '$reelCount Reel',
    ];
    final suffix = parts.isNotEmpty
        ? ' (${parts.join(', ')})'
        : ' (${merged.length} media)';

    return MediaInfo(
      originalUrl: base.originalUrl,
      platform: MediaPlatform.instagram,
      title: 'Profil Instagram @$handle$suffix',
      author: base.author,
      thumbnailUrl: base.thumbnailUrl ??
          merged.map((e) => e.thumbnailUrl).whereType<String>().firstOrNull,
      thumbnailHeaders: base.thumbnailHeaders,
      extractorLabel: base.extractorLabel,
      options: base.options,
      selectableItems: merged,
      isBulkProfile: true,
      creatorProfileUrl: base.creatorProfileUrl,
    );
  }

  String _guessExtFromDirectUrl(String url, String fallback) {
    final lower = url.toLowerCase();
    if (lower.contains('.mp4') || lower.contains('video.twimg.com')) return 'mp4';
    if (lower.contains('.webm')) return 'webm';
    if (lower.contains('format=png') || lower.contains('.png')) return 'png';
    if (lower.contains('format=webp') || lower.contains('.webp')) return 'webp';
    if (lower.contains('format=jpg') ||
        lower.contains('format=jpeg') ||
        lower.contains('.jpg') ||
        lower.contains('.jpeg')) {
      return 'jpg';
    }
    return fallback;
  }

  MediaInfo? parseYtDlpFlatPlaylistJson(
    String rawJson,
    String originalUrl,
    MediaPlatform platform, {
    String? usernameHint,
  }) {
    final dynamic decoded = jsonDecode(rawJson);
    if (decoded is! Map) return null;

    final entries = decoded['entries'];
    if (entries is! List || entries.isEmpty) return null;

    final creator = (decoded['uploader']?.toString() ??
            decoded['channel']?.toString() ??
            decoded['title']?.toString() ??
            usernameHint ??
            platform.label)
        .replaceFirst('@', '')
        .trim();

    final items = <SelectableMediaItem>[];
    for (int i = 0; i < entries.length; i++) {
      final entry = entries[i];
      if (entry is! Map) continue;

      final id = entry['id']?.toString() ?? '$i';
      String? entryUrl = entry['webpage_url']?.toString() ?? entry['url']?.toString();
      if (entryUrl != null && !entryUrl.startsWith('http')) {
        if (platform == MediaPlatform.youtube) {
          entryUrl = 'https://www.youtube.com/watch?v=$entryUrl';
        }
      }
      if (entryUrl == null || !entryUrl.startsWith('http')) continue;

      String? thumb = entry['thumbnail']?.toString();
      if ((thumb == null || thumb.isEmpty) && entry['thumbnails'] is List) {
        final tList = entry['thumbnails'] as List;
        if (tList.isNotEmpty && tList.last is Map) {
          thumb = (tList.last as Map)['url']?.toString();
        }
      }

      final title = (entry['title']?.toString() ?? '${platform.label}_$id').trim();
      final durSec = (entry['duration'] as num?)?.round() ?? 0;
      final badge = durSec > 0 ? _fmtSec(durSec) : '#${i + 1}';

      items.add(
        SelectableMediaItem(
          id: 'bulk_${platform.name}_$id',
          title: title,
          thumbnailUrl: thumb,
          sourcePostUrl: entryUrl,
          extension: 'mp4',
          kind: MediaKind.video,
          engine: DownloadEngine.ytDlp,
          badgeLabel: badge,
          author: creator,
        ),
      );
    }

    if (items.isEmpty) return null;

    final collectionTitle = (decoded['title']?.toString() ?? 'Profil $creator').trim();
    return MediaInfo(
      originalUrl: originalUrl,
      platform: platform,
      title: '$collectionTitle (${items.length} media)',
      author: creator,
      thumbnailUrl: items.first.thumbnailUrl,
      extractorLabel: '${platform.label} Mode Massal',
      options: const [],
      selectableItems: items,
      isBulkProfile: true,
      creatorProfileUrl: originalUrl,
    );
  }

  MediaInfo? _buildMediaInfoFromSniff({
    required String originalUrl,
    required MediaPlatform platform,
    required SniffedMediaResult sniffed,
    required String extractorLabel,
    required bool strictVideoOnly,
  }) {
    final headers = <String, String>{
      if (sniffed.userAgent.isNotEmpty) 'User-Agent': sniffed.userAgent,
      if (sniffed.cookies.isNotEmpty) 'Cookie': sniffed.cookies,
      if (sniffed.finalUrl.startsWith('http')) 'Referer': sniffed.finalUrl,
    };

    final options = <MediaFormatOption>[];
    final selectableItems = <SelectableMediaItem>[];

    final rawTitle = sniffed.title.trim();
    final title = rawTitle.isNotEmpty
        ? rawTitle
        : '${platform.label}_${DateTime.now().millisecondsSinceEpoch}';
    final author = sniffed.author.trim().isNotEmpty
        ? sniffed.author.trim()
        : platform.label;

    for (int i = 0; i < sniffed.videos.length; i++) {
      final videoUrl = sniffed.videos[i];
      options.add(
        MediaFormatOption(
          id: 'sniff_vid_$i',
          label: sniffed.videos.length > 1
              ? 'Video Stream #${i + 1} (MP4)'
              : (platform == MediaPlatform.douyin
                  ? 'Video HD • Tanpa Watermark'
                  : 'Video HD MP4'),
          subtitle: 'MP4 • $extractorLabel',
          extension: 'mp4',
          kind: MediaKind.video,
          engine: DownloadEngine.directHttp,
          directUrl: videoUrl,
          headers: headers,
        ),
      );
    }

    if (!strictVideoOnly && sniffed.images.isNotEmpty) {
      final uniqueImages = sniffed.images.toList();
      for (int i = 0; i < uniqueImages.length; i++) {
        final ext = _guessImageExt(uniqueImages[i]);
        selectableItems.add(
          SelectableMediaItem(
            id: 'sniff_img_$i',
            title: uniqueImages.length > 1 ? '$title (${i + 1})' : title,
            thumbnailUrl: uniqueImages[i],
            directUrl: uniqueImages[i],
            extension: ext,
            kind: MediaKind.image,
            engine: DownloadEngine.directHttp,
            headers: headers,
            badgeLabel: 'Foto ${i + 1}',
            author: author,
          ),
        );
      }
      options.add(
        MediaFormatOption(
          id: 'sniff_images',
          label: uniqueImages.length > 1
              ? 'Semua Foto (${uniqueImages.length} gambar)'
              : 'Foto HD',
          subtitle: 'JPG • $extractorLabel',
          extension: _guessImageExt(uniqueImages.first),
          kind: MediaKind.image,
          engine: DownloadEngine.directHttp,
          directUrl: uniqueImages.first,
          galleryUrls: uniqueImages,
          headers: headers,
        ),
      );
    }

    if (options.isEmpty) return null;

    final thumb = sniffed.thumbnail.startsWith('http')
        ? sniffed.thumbnail
        : (sniffed.images.isNotEmpty ? sniffed.images.first : null);

    return MediaInfo(
      originalUrl: originalUrl,
      platform: platform,
      title: title,
      author: author,
      thumbnailUrl: thumb,
      extractorLabel: extractorLabel,
      options: options,
      selectableItems: selectableItems,
      thumbnailHeaders: headers,
    );
  }

  Future<String> _safeCookieHeader(String url) async {
    try {
      return await bridge.getCookieHeader(url);
    } catch (_) {
      return '';
    }
  }

  String _guessImageExt(String url) {
    final lower = url.toLowerCase();
    if (lower.contains('.png')) return 'png';
    if (lower.contains('.webp')) return 'webp';
    return 'jpg';
  }

  String _fmtSec(int sec) {
    final m = sec ~/ 60;
    final s = sec % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  Future<MediaInfo> _extractWithYtDlp(
    String url,
    MediaPlatform platform,
    String? cookiesPath,
  ) async {
    final rawJson = await bridge.extractInfo(
      url: url,
      cookiesPath: cookiesPath,
    );
    return parseYtDlpJson(rawJson, url, platform);
  }

  MediaInfo parseYtDlpJson(
    String rawJson,
    String originalUrl,
    MediaPlatform platform,
  ) {
    final dynamic decoded = jsonDecode(rawJson);
    if (decoded is! Map) {
      throw Exception('Format metadata yt-dlp tidak dikenali.');
    }

    Map<String, dynamic> data = Map<String, dynamic>.from(decoded);

    final entries = data['entries'];
    if ((data['formats'] == null || (data['formats'] as List).isEmpty) &&
        entries is List &&
        entries.isNotEmpty &&
        entries.first is Map) {
      data = Map<String, dynamic>.from(entries.first as Map);
    }

    final title = (data['title']?.toString() ??
            data['fulltitle']?.toString() ??
            data['description']?.toString() ??
            'Media ${platform.label}')
        .trim();
    final author = (data['uploader']?.toString() ??
            data['uploader_id']?.toString() ??
            data['channel']?.toString() ??
            data['creator']?.toString() ??
            platform.label)
        .replaceFirst('@', '')
        .trim();

    final durationSec = (data['duration'] as num?)?.round();
    final duration = (durationSec != null && durationSec > 0)
        ? Duration(seconds: durationSec)
        : null;

    String? thumbnailUrl = data['thumbnail']?.toString();
    if (thumbnailUrl == null || thumbnailUrl.isEmpty) {
      final thumbs = data['thumbnails'];
      if (thumbs is List && thumbs.isNotEmpty) {
        final lastThumb = thumbs.last;
        if (lastThumb is Map) {
          thumbnailUrl = lastThumb['url']?.toString();
        }
      }
    }

    final rawFormats = (data['formats'] as List?)?.whereType<Map>().toList() ?? [];

    int? bestAudioBytes;
    final heightToVideoBytes = <int, int>{};
    final detectedHeights = <int>{};

    for (final fmt in rawFormats) {
      final vcodec = fmt['vcodec']?.toString() ?? '';
      final acodec = fmt['acodec']?.toString() ?? '';
      final size = (fmt['filesize'] as num?)?.toInt() ??
          (fmt['filesize_approx'] as num?)?.toInt();

      final hasVideo = vcodec.isNotEmpty && vcodec != 'none';
      final hasAudio = acodec.isNotEmpty && acodec != 'none';

      if (!hasVideo && hasAudio && size != null) {
        if (bestAudioBytes == null || size > bestAudioBytes) {
          bestAudioBytes = size;
        }
      }

      if (hasVideo) {
        final h = (fmt['height'] as num?)?.toInt();
        if (h != null && h >= 144) {
          detectedHeights.add(h);
          if (size != null) {
            final current = heightToVideoBytes[h];
            if (current == null || size > current) {
              heightToVideoBytes[h] = size;
            }
          }
        }
      }
    }

    final options = <MediaFormatOption>[];

    final maxHeight = detectedHeights.isEmpty
        ? null
        : detectedHeights.reduce((a, b) => a > b ? a : b);
    final maxSize = maxHeight != null && heightToVideoBytes[maxHeight] != null
        ? heightToVideoBytes[maxHeight]! + (bestAudioBytes ?? 0)
        : null;

    options.add(
      MediaFormatOption(
        id: 'ytdlp_best',
        label: maxHeight != null
            ? 'Terbaik (${_qualityBadge(maxHeight)})'
            : 'Video Terbaik (Auto HD)',
        subtitle: [
          'MP4 • Kualitas Maksimal',
          if (maxSize != null && maxSize > 0) '~${formatBytes(maxSize)}',
        ].join(' • '),
        extension: 'mp4',
        kind: MediaKind.video,
        engine: DownloadEngine.ytDlp,
        height: maxHeight,
        estimatedBytes: maxSize,
        ytDlpFormatSelector:
            'bestvideo[vcodec^=avc1][ext=mp4]+bestaudio[ext=m4a]/bestvideo[ext=mp4]+bestaudio[ext=m4a]/bestvideo+bestaudio/best[ext=mp4]/best',
      ),
    );

    const standardTiers = [2160, 1440, 1080, 720, 480, 360];
    for (final tier in standardTiers) {
      final matchingHeights = detectedHeights
          .where((h) => h <= tier && h > (tier == 360 ? 240 : _lowerBound(tier)))
          .toList();
      if (matchingHeights.isEmpty) continue;
      if (maxHeight != null && tier == maxHeight && detectedHeights.length <= 1) {
        continue;
      }

      matchingHeights.sort();
      final exactH = matchingHeights.last;
      final vidBytes = heightToVideoBytes[exactH];
      final estBytes = vidBytes != null ? vidBytes + (bestAudioBytes ?? 0) : null;

      options.add(
        MediaFormatOption(
          id: 'ytdlp_${tier}p',
          label: 'Video ${_qualityBadge(tier)}',
          subtitle: [
            'MP4',
            if (estBytes != null && estBytes > 0) '~${formatBytes(estBytes)}',
          ].join(' • '),
          extension: 'mp4',
          kind: MediaKind.video,
          engine: DownloadEngine.ytDlp,
          height: tier,
          estimatedBytes: estBytes,
          ytDlpFormatSelector:
              'bestvideo[vcodec^=avc1][height<=$tier][ext=mp4]+bestaudio[ext=m4a]/bestvideo[height<=$tier][ext=mp4]+bestaudio[ext=m4a]/bestvideo[height<=$tier]+bestaudio/best[height<=$tier]/best',
        ),
      );
    }

    options.add(
      MediaFormatOption(
        id: 'ytdlp_mp3',
        label: 'Audio MP3',
        subtitle: [
          'Konversi FFmpeg Kualitas Tinggi',
          if (bestAudioBytes != null && bestAudioBytes > 0)
            '~${formatBytes(bestAudioBytes)}',
        ].join(' • '),
        extension: 'mp3',
        kind: MediaKind.audio,
        engine: DownloadEngine.ytDlp,
        estimatedBytes: bestAudioBytes,
      ),
    );

    options.add(
      MediaFormatOption(
        id: 'ytdlp_m4a',
        label: 'Audio M4A',
        subtitle: 'Format AAC Ringan',
        extension: 'm4a',
        kind: MediaKind.audio,
        engine: DownloadEngine.ytDlp,
        estimatedBytes: bestAudioBytes,
      ),
    );

    final extractor = data['extractor_key']?.toString() ?? 'yt-dlp';
    final channelUrl = (data['channel_url']?.toString() ??
            data['uploader_url']?.toString() ??
            '')
        .trim();

    return MediaInfo(
      originalUrl: originalUrl,
      platform: platform,
      title: title,
      author: author,
      thumbnailUrl: thumbnailUrl,
      duration: duration,
      extractorLabel: 'yt-dlp ($extractor)',
      options: options,
      creatorProfileUrl: channelUrl.startsWith('http') ? channelUrl : null,
    );
  }

  int _lowerBound(int tier) {
    switch (tier) {
      case 2160:
        return 1440;
      case 1440:
        return 1080;
      case 1080:
        return 720;
      case 720:
        return 480;
      case 480:
        return 360;
      default:
        return 0;
    }
  }

  String _qualityBadge(int height) {
    if (height >= 2160) return '4K 2160p';
    if (height >= 1440) return '2K 1440p';
    if (height >= 1080) return '1080p Full HD';
    if (height >= 720) return '720p HD';
    return '${height}p';
  }

  String _friendlyError(Object error) {
    final text = error.toString().replaceFirst('Exception: ', '').trim();
    if (text.contains('PlatformException')) {
      final parts = text.split(',');
      if (parts.length >= 2) {
        return parts[1].trim();
      }
    }
    return text.isEmpty
        ? 'Terjadi kesalahan jaringan atau tautan tidak didukung.'
        : text;
  }
}
