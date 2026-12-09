import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/app_settings.dart';
import '../models/creator_profile.dart';
import '../models/download_item.dart';
import '../models/managed_file.dart';
import '../models/media_info.dart';
import '../models/media_metadata.dart';
import '../models/media_platform.dart';
import 'direct_extractors.dart';
import 'media_extractor_service.dart';
import 'native_bridge.dart';
import 'storage_service.dart';

/// Dynamic async semaphore to load-balance concurrent albums & HTTP streams.
/// Supports live concurrency resizing from Settings even mid-download!
class _AsyncSemaphore {
  int _maxConcurrent;
  int _current = 0;
  final Queue<Completer<void>> _waiters = Queue<Completer<void>>();

  _AsyncSemaphore(this._maxConcurrent);

  int get maxConcurrent => _maxConcurrent;

  void setMaxConcurrent(int next) {
    final clamped = next < 1 ? 1 : next;
    _maxConcurrent = clamped;
    while (_current < _maxConcurrent && _waiters.isNotEmpty) {
      _current++;
      final waiter = _waiters.removeFirst();
      if (!waiter.isCompleted) {
        waiter.complete();
      }
    }
  }

  Future<void> acquire() {
    if (_current < _maxConcurrent) {
      _current++;
      return Future.value();
    }
    final completer = Completer<void>();
    _waiters.addLast(completer);
    return completer.future;
  }

  void release() {
    if (_current <= _maxConcurrent && _waiters.isNotEmpty) {
      final next = _waiters.removeFirst();
      if (!next.isCompleted) {
        next.complete();
      }
    } else {
      if (_current > 0) _current--;
      while (_current < _maxConcurrent && _waiters.isNotEmpty) {
        _current++;
        final next = _waiters.removeFirst();
        if (!next.isCompleted) {
          next.complete();
        }
      }
    }
  }

  Future<T> run<T>(Future<T> Function() action) async {
    await acquire();
    try {
      return await action();
    } finally {
      release();
    }
  }
}

class DownloadManager extends ChangeNotifier {
  static const int _directFileMaxConcurrency = 4;
  static const int _ytDlpMaxConcurrency = 1;

  final NativeBridge _bridge;
  final StorageService _storage;
  final MediaExtractorService _extractor;
  final Dio _dio;

  /// Separate notifier for theme so MaterialApp NEVER rebuilds during downloads.
  final ValueNotifier<ThemeMode> themeNotifier =
      ValueNotifier<ThemeMode>(ThemeMode.dark);

  final _AsyncSemaphore _albumTaskPool = _AsyncSemaphore(3);
  final _AsyncSemaphore _directFilePool =
      _AsyncSemaphore(_directFileMaxConcurrency);
  final _AsyncSemaphore _ytDlpPool = _AsyncSemaphore(_ytDlpMaxConcurrency);

  EngineStatus _engineStatus = EngineStatus.initial();
  PermissionStatusInfo _permissionStatus = PermissionStatusInfo.unknown();
  AppSettings _settings = const AppSettings();
  List<DownloadItem> _items = [];
  final Map<String, int> _itemIndexById = <String, int>{};
  int _itemsRevision = 0;
  int _activeDownloadCount = 0;
  int _pausedDownloadCount = 0;
  List<ManagedFile> _managedFiles = const [];
  final Set<String> _pendingDeletedKeys = <String>{};
  final Map<String, ManagedFile> _inMemoryUpsertedDuringScan =
      <String, ManagedFile>{};
  int _managedFilesMutationGen = 0;
  List<TrashItem> _trashItems = const [];
  bool _isLoadingTrash = false;
  Set<String> _downloadedMarkers = <String>{};
  final Map<String, CreatorProfileRecord> _creatorProfiles = {};
  final Map<String, AlbumMetadata> _albumMetadata = {};
  final Map<String, ContentRating> _photoRatings = {};
  final Map<String, CuratedWorkRecord> _curatedCatalog = {};
  final Map<String, Set<String>> _curatedKeysByAlbum = {};
  final Map<String, (CuratedWorkRecord, CuratedKeptFile)>
      _trashedCuratedSnapshots = {};
  final Map<String, List<String>> _pixivPagesCache = {};
  int _albumMetadataRevision = 0;
  int _photoRatingsRevision = 0;
  int _curatedCatalogRevision = 0;

  // Memoized visibility-filtered file list so UI screens keep O(1) identical() caches!
  List<ManagedFile>? _cachedVisibleSourceRef;
  int _cachedVisibleRatingsRev = -1;
  bool _cachedShowNormal = true;
  bool _cachedShowEcchi = true;
  bool _cachedShowNsfw = true;
  List<ManagedFile> _cachedVisibleFiles = const [];

  bool _isInitializing = false;
  bool _engineInitStarted = false;
  bool _isAnalyzing = false;
  bool _isUpdatingEngine = false;
  bool _isLoadingFiles = false;
  Future<void>? _activeFilesRefreshFuture;
  bool _permissionChecked = false;
  bool _persistentSyncCompleted = false;
  bool _isSyncingPersistent = false;
  bool _instagramLoggedIn = false;
  bool _douyinLoggedIn = false;
  bool _facebookLoggedIn = false;
  bool _pixivLoggedIn = false;
  bool _tiktokLoggedIn = false;
  bool _xLoggedIn = false;
  bool _isDisposed = false;
  String? _engineError;
  String? _analyzeError;
  MediaInfo? _currentPreview;
  int _cacheBytes = 0;

  final Map<String, CancelToken> _directCancelTokens = {};
  final Set<String> _cancelledTaskIds = {};
  final Set<String> _pausedTaskIds = {};
  StreamSubscription<NativeProgressEvent>? _progressSub;
  StreamSubscription<String>? _shareSub;
  StreamSubscription<String>? _actionSub;
  Timer? _throttleNotifyTimer;
  bool _hasPendingNotify = false;
  Timer? _postSyncTimer;
  Timer? _markersFlushTimer;
  Timer? _albumMetaFlushTimer;
  Timer? _ratingsFlushTimer;
  Timer? _curatedFlushTimer;
  Timer? _fileIndexFlushTimer;
  DateTime _lastHistoryFlush = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastManagedFilesRefresh = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastTrashRefresh = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastForegroundNotifUpdate = DateTime.fromMillisecondsSinceEpoch(0);
  bool _hydratedFileCacheOnce = false;
  bool _foregroundServiceActive = false;
  int _batchCompletedCount = 0;
  int _batchFailedCount = 0;
  int _taskSeq = 0;

  void Function(String sharedText)? _onIncomingSharedLink;
  String? _pendingSharedText;

  void Function(String sharedText)? get onIncomingSharedLink =>
      _onIncomingSharedLink;
  set onIncomingSharedLink(void Function(String sharedText)? handler) {
    _onIncomingSharedLink = handler;
    if (handler != null && _pendingSharedText != null) {
      final pending = _pendingSharedText!;
      _pendingSharedText = null;
      Future<void>.microtask(() {
        if (!_isDisposed && _onIncomingSharedLink == handler) {
          handler(pending);
        }
      });
    }
  }

  void _dispatchIncomingSharedLink(String rawText) {
    final trimmed = rawText.trim();
    if (trimmed.isEmpty) return;
    final handler = _onIncomingSharedLink;
    if (handler != null) {
      handler(trimmed);
    } else {
      _pendingSharedText = trimmed;
    }
  }

  DownloadManager({
    NativeBridge? bridge,
    StorageService? storage,
    Dio? dio,
  })  : _bridge = bridge ?? NativeBridge(),
        _storage = storage ?? StorageService(),
        _dio = dio ?? _createOptimizedDio(),
        _extractor = MediaExtractorService(
          bridge: bridge ?? NativeBridge(),
        );

  static Dio _createOptimizedDio() {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 20),
        receiveTimeout: const Duration(minutes: 10),
        persistentConnection: true,
      ),
    );
    final adapter = dio.httpClientAdapter;
    if (adapter is IOHttpClientAdapter) {
      adapter.createHttpClient = () {
        final client = HttpClient();
        client.maxConnectionsPerHost = 8;
        client.idleTimeout = const Duration(seconds: 30);
        // Binary media streams (JPEG/PNG/MP4/MP3) are already compressed.
        client.autoUncompress = false;
        return client;
      };
    }
    return dio;
  }

  EngineStatus get engineStatus => _engineStatus;
  PermissionStatusInfo get permissionStatus => _permissionStatus;
  bool get permissionChecked => _permissionChecked;
  bool get isPersistentVaultActive =>
      _permissionStatus.allFilesGranted &&
      _storage.persistentStateDirPath != null;
  AppSettings get settings => _settings;
  List<DownloadItem> get items => List.unmodifiable(_items);
  int get itemsRevision => _itemsRevision;
  int get activeDownloadCount => _activeDownloadCount;
  int get pausedDownloadCount => _pausedDownloadCount;
  List<ManagedFile> get managedFiles => _managedFiles;
  List<TrashItem> get trashItems => _trashItems;
  bool get isLoadingTrash => _isLoadingTrash;
  int get trashCount => _trashItems.length;
  int get albumMetadataRevision => _albumMetadataRevision;
  int get photoRatingsRevision => _photoRatingsRevision;
  int get curatedCatalogRevision => _curatedCatalogRevision;
  Map<String, AlbumMetadata> get albumMetadataMap =>
      Map<String, AlbumMetadata>.unmodifiable(_albumMetadata);
  Map<String, ContentRating> get photoRatingsMap =>
      Map<String, ContentRating>.unmodifiable(_photoRatings);
  Map<String, CuratedWorkRecord> get curatedCatalogMap =>
      Map<String, CuratedWorkRecord>.unmodifiable(_curatedCatalog);
  int get curatedKeptWorksCount => _curatedCatalog.length;
  int get curatedKeptFilesCount {
    var total = 0;
    for (final w in _curatedCatalog.values) {
      total += w.keptFiles.length;
    }
    return total;
  }

  /// Managed files filtered by the user's Content Visibility checklist
  /// (Biasa / Ecchi / NSFW), memoized so repeated reads remain O(1).
  List<ManagedFile> get visibleManagedFiles {
    final source = managedFiles;
    final showNormal = _settings.showNormalContent;
    final showEcchi = _settings.showEcchiContent;
    final showNsfw = _settings.showNsfwContent;
    if (showNormal && showEcchi && showNsfw) {
      return source;
    }
    if (identical(_cachedVisibleSourceRef, source) &&
        _cachedVisibleRatingsRev == _photoRatingsRevision &&
        _cachedShowNormal == showNormal &&
        _cachedShowEcchi == showEcchi &&
        _cachedShowNsfw == showNsfw) {
      return _cachedVisibleFiles;
    }
    final filtered = source
        .where((f) => _settings.isContentRatingVisible(getPhotoRating(f)))
        .toList(growable: false);
    _cachedVisibleSourceRef = source;
    _cachedVisibleRatingsRev = _photoRatingsRevision;
    _cachedShowNormal = showNormal;
    _cachedShowEcchi = showEcchi;
    _cachedShowNsfw = showNsfw;
    _cachedVisibleFiles = List<ManagedFile>.unmodifiable(filtered);
    return _cachedVisibleFiles;
  }

  // ===========================================================================
  // PER-PHOTO CONTENT RATING (BIASA / ECCHI / NSFW) & PER-ALBUM TAGS
  // ===========================================================================
  ContentRating getPhotoRating(ManagedFile file) {
    return _photoRatings[file.ratingKey] ?? ContentRating.normal;
  }

  Future<void> setPhotoRating(ManagedFile file, ContentRating rating) async {
    final key = file.ratingKey;
    if (key.isEmpty) return;
    final current = _photoRatings[key] ?? ContentRating.normal;
    if (current == rating) return;
    if (rating == ContentRating.normal) {
      _photoRatings.remove(key);
    } else {
      _photoRatings[key] = rating;
    }
    _photoRatingsRevision++;

    // Incrementally update _cachedVisibleFiles when active so changing a single
    // photo rating does ZERO 30,000-file re-filtering and preserves identical() caches!
    if (identical(_cachedVisibleSourceRef, managedFiles) &&
        _cachedShowNormal == _settings.showNormalContent &&
        _cachedShowEcchi == _settings.showEcchiContent &&
        _cachedShowNsfw == _settings.showNsfwContent) {
      final wasVisible = _settings.isContentRatingVisible(current);
      final nowVisible = _settings.isContentRatingVisible(rating);
      if (wasVisible == nowVisible) {
        _cachedVisibleRatingsRev = _photoRatingsRevision;
      } else if (wasVisible && !nowVisible) {
        _cachedVisibleFiles = List<ManagedFile>.unmodifiable(
          _cachedVisibleFiles.where((f) => f.ratingKey != key),
        );
        _cachedVisibleRatingsRev = _photoRatingsRevision;
      }
    }

    _notifyImmediate();
    // Non-blocking coalesced disk persistence (eliminates 200-800ms FUSE fsync lag!)
    _scheduleRatingsFlush();
  }

  void _scheduleRatingsFlush() {
    if (_isDisposed) return;
    _ratingsFlushTimer?.cancel();
    _ratingsFlushTimer = Timer(const Duration(milliseconds: 450), () {
      _ratingsFlushTimer = null;
      if (_isDisposed) return;
      unawaited(_storage.savePhotoRatings(_photoRatings));
    });
  }

  void _scheduleCuratedFlush({bool fast = false}) {
    if (_isDisposed) return;
    if (_curatedFlushTimer?.isActive ?? false) {
      if (!fast) return;
      _curatedFlushTimer?.cancel();
    }
    final delay = fast
        ? const Duration(milliseconds: 450)
        : (_activeDownloadCount > 0 && _items.length >= 20
            ? const Duration(milliseconds: 1400)
            : const Duration(milliseconds: 550));
    _curatedFlushTimer = Timer(delay, () {
      _curatedFlushTimer = null;
      if (_isDisposed) return;
      unawaited(_storage.saveCuratedCatalog(_curatedCatalog));
    });
  }

  void _scheduleFileIndexCacheFlush() {
    if (_isDisposed) return;
    _fileIndexFlushTimer?.cancel();
    _fileIndexFlushTimer = Timer(const Duration(seconds: 2), () {
      _fileIndexFlushTimer = null;
      if (_isDisposed) return;
      unawaited(_storage.saveManagedFilesCache(_managedFiles));
    });
  }

  /// Flushes any debounced rating / curated catalog / marker / album-tag writes.
  Future<void> flushPendingStateWrites() async {
    final tasks = <Future<void>>[];
    if (_ratingsFlushTimer != null) {
      _ratingsFlushTimer?.cancel();
      _ratingsFlushTimer = null;
      tasks.add(_storage.savePhotoRatings(_photoRatings).catchError((_) {}));
    }
    if (_curatedFlushTimer != null) {
      _curatedFlushTimer?.cancel();
      _curatedFlushTimer = null;
      tasks.add(_storage.saveCuratedCatalog(_curatedCatalog).catchError((_) {}));
    }
    if (_markersFlushTimer != null) {
      _markersFlushTimer?.cancel();
      _markersFlushTimer = null;
      tasks.add(
        _storage.saveDownloadedMarkers(_downloadedMarkers).catchError((_) {}),
      );
    }
    if (_albumMetaFlushTimer != null) {
      _albumMetaFlushTimer?.cancel();
      _albumMetaFlushTimer = null;
      tasks.add(_storage.saveAlbumMetadata(_albumMetadata).catchError((_) {}));
    }
    if (tasks.isNotEmpty) {
      await Future.wait(tasks);
    }
  }

  Map<ContentRating, int> countPhotosByRating() {
    var normal = 0;
    var ecchi = 0;
    var nsfw = 0;
    for (final file in managedFiles) {
      if (file.mediaKind != MediaKind.image) continue;
      switch (getPhotoRating(file)) {
        case ContentRating.normal:
          normal++;
          break;
        case ContentRating.ecchi:
          ecchi++;
          break;
        case ContentRating.nsfw:
          nsfw++;
          break;
      }
    }
    return {
      ContentRating.normal: normal,
      ContentRating.ecchi: ecchi,
      ContentRating.nsfw: nsfw,
    };
  }

  AlbumMetadata? getAlbumMetadata(
    String platformFolder,
    String creatorFolder,
    String albumFolder,
  ) {
    final key = AlbumMetadata.buildLookupKey(
      platformFolder,
      creatorFolder,
      albumFolder,
    );
    return _albumMetadata[key];
  }

  List<String> getAlbumTags(
    String platformFolder,
    String creatorFolder,
    String albumFolder,
  ) {
    return getAlbumMetadata(platformFolder, creatorFolder, albumFolder)?.tags ??
        const <String>[];
  }

  /// Returns all visible albums (across all artists/platforms) that carry [tag]
  /// (case-insensitive match), sorted by newest modified photo descending.
  List<TaggedAlbumMatch> findAlbumsByTag(String tag) {
    final clean = tag.trim();
    if (clean.isEmpty) return const <TaggedAlbumMatch>[];
    return findAlbumsByTags(includeTags: {clean});
  }

  /// Multi-tag filter across all visible albums:
  /// - Every album returned MUST contain ALL tags in [includeTags] (AND logic).
  /// - Every album returned MUST NOT contain ANY tag in [excludeTags] (NOT logic).
  /// - If both sets are empty, returns all visible albums that have at least one tag.
  List<TaggedAlbumMatch> findAlbumsByTags({
    Set<String> includeTags = const {},
    Set<String> excludeTags = const {},
  }) {
    final includeNeedles = includeTags
        .map((t) => t.trim().toLowerCase())
        .where((t) => t.isNotEmpty)
        .toSet();
    final excludeNeedles = excludeTags
        .map((t) => t.trim().toLowerCase())
        .where((t) => t.isNotEmpty)
        .toSet();

    final grouped = <String, List<ManagedFile>>{};
    for (final f in visibleManagedFiles) {
      grouped.putIfAbsent(f.albumLookupKey, () => []).add(f);
    }

    final matches = <TaggedAlbumMatch>[];
    grouped.forEach((key, pages) {
      if (pages.isEmpty) return;
      final meta = _albumMetadata[key];
      if (meta == null || meta.tags.isEmpty) return;
      final lowerTags =
          meta.tags.map((t) => t.trim().toLowerCase()).toSet();
      if (includeNeedles.isNotEmpty &&
          !includeNeedles.every(lowerTags.contains)) {
        return;
      }
      if (excludeNeedles.isNotEmpty &&
          excludeNeedles.any(lowerTags.contains)) {
        return;
      }

      pages.sort((a, b) => naturalCompareFileNames(a.fileName, b.fileName));
      var latest = pages.first.modifiedAt;
      var totalBytes = 0;
      for (final p in pages) {
        if (p.modifiedAt.isAfter(latest)) latest = p.modifiedAt;
        totalBytes += p.fileSize;
      }
      matches.add(
        TaggedAlbumMatch(
          platformFolder: pages.first.platformFolder,
          creatorFolder: pages.first.creatorFolder,
          albumName: pages.first.effectiveAlbumName,
          pages: List<ManagedFile>.unmodifiable(pages),
          tags: meta.tags,
          latestModified: latest,
          totalBytes: totalBytes,
        ),
      );
    });

    matches.sort((a, b) => b.latestModified.compareTo(a.latestModified));
    return matches;
  }

  /// Returns every tag present across visible albums along with its album count,
  /// sorted by most albums descending (then alphabetically).
  List<TagSummary> getAllTagSummaries() {
    final activeAlbumKeys = <String>{};
    for (final f in visibleManagedFiles) {
      activeAlbumKeys.add(f.albumLookupKey);
    }

    final counts = <String, int>{};
    final displayNames = <String, String>{};
    for (final key in activeAlbumKeys) {
      final meta = _albumMetadata[key];
      if (meta == null || meta.tags.isEmpty) continue;
      final seenInAlbum = <String>{};
      for (final raw in meta.tags) {
        final clean = raw.trim();
        final lower = clean.toLowerCase();
        if (lower.isEmpty || !seenInAlbum.add(lower)) continue;
        displayNames.putIfAbsent(lower, () => clean);
        counts[lower] = (counts[lower] ?? 0) + 1;
      }
    }

    final out = counts.entries
        .map(
          (e) => TagSummary(
            tag: displayNames[e.key] ?? e.key,
            albumCount: e.value,
          ),
        )
        .toList();
    out.sort((a, b) {
      final cmp = b.albumCount.compareTo(a.albumCount);
      if (cmp != 0) return cmp;
      return a.tag.toLowerCase().compareTo(b.tag.toLowerCase());
    });
    return out;
  }

  Future<void> saveAlbumMetadata({
    required String platformFolder,
    required String creatorFolder,
    required String albumFolder,
    String? pixivIllustId,
    required List<String> tags,
  }) async {
    final cleanAlbum = albumFolder.trim();
    final cleanIllustId = pixivIllustId?.trim();
    final hasIllustId = cleanIllustId != null && cleanIllustId.isNotEmpty;
    if (cleanAlbum.isEmpty) return;
    final seen = <String>{};
    final cleanedTags = <String>[];
    for (final t in tags) {
      final s = t.trim();
      if (s.isNotEmpty && seen.add(s.toLowerCase())) {
        cleanedTags.add(s);
      }
    }
    if (cleanedTags.isEmpty && !hasIllustId) return;

    final lookupKey = AlbumMetadata.buildLookupKey(
      platformFolder,
      creatorFolder,
      cleanAlbum,
    );
    final prev = _albumMetadata[lookupKey];
    final record = AlbumMetadata(
      platformFolder: platformFolder.trim(),
      creatorFolder: creatorFolder.trim(),
      albumFolder: cleanAlbum,
      pixivIllustId: hasIllustId ? cleanIllustId : prev?.pixivIllustId,
      tags: cleanedTags.isNotEmpty
          ? List<String>.unmodifiable(cleanedTags)
          : (prev?.tags ?? const <String>[]),
      updatedAt: DateTime.now(),
    );
    _albumMetadata[record.lookupKey] = record;
    _albumMetadataRevision++;

    // Keep matching Curated Catalog works' tags in sync for lossless JSON migration!
    final curatedKeys = _curatedKeysByAlbum[record.lookupKey];
    if (curatedKeys != null &&
        curatedKeys.isNotEmpty &&
        record.tags.isNotEmpty) {
      var syncedCurated = false;
      for (final mk in curatedKeys.toList(growable: false)) {
        final existingWork = _curatedCatalog[mk];
        if (existingWork != null) {
          _curatedCatalog[mk] = existingWork.copyWith(
            tags: record.tags,
            updatedAt: DateTime.now(),
          );
          syncedCurated = true;
        }
      }
      if (syncedCurated) {
        _curatedCatalogRevision++;
        _scheduleCuratedFlush();
      }
    }

    if (_activeDownloadCount > 0 && _items.length >= 20) {
      _notifyThrottled();
      _scheduleAlbumMetaFlush();
      return;
    }
    _notifyImmediate();
    try {
      await _storage.saveAlbumMetadata(_albumMetadata);
    } catch (_) {}
  }

  void _scheduleAlbumMetaFlush() {
    if (_isDisposed) return;
    if (_albumMetaFlushTimer?.isActive ?? false) return;
    _albumMetaFlushTimer = Timer(const Duration(milliseconds: 1400), () {
      _albumMetaFlushTimer = null;
      if (_isDisposed) return;
      unawaited(_storage.saveAlbumMetadata(_albumMetadata));
    });
  }

  String _sanitizeFolderSegmentLikeNative(String raw, String fallback) {
    final cleaned = raw
        .replaceFirst(RegExp(r'^@'), '')
        .replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]+'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .replaceAll(RegExp(r'^\.+|\.+$'), '');
    if (cleaned.isEmpty) return fallback;
    return cleaned.length > 48 ? cleaned.substring(0, 48).trim() : cleaned;
  }
  Set<String> get downloadedMarkers => Set.unmodifiable(_downloadedMarkers);
  List<CreatorProfileRecord> get creatorProfiles =>
      List.unmodifiable(_creatorProfiles.values);
  List<DownloadItem> get activeDownloads =>
      _items.where((i) => i.isActive).toList(growable: false);
  List<DownloadItem> get pausedDownloads =>
      _items.where((i) => i.isPaused).toList(growable: false);
  List<DownloadItem> get historyItems =>
      _items.where((i) => !i.isActive).toList(growable: false);
  bool get isInitializing => _isInitializing;
  bool get isAnalyzing => _isAnalyzing;
  bool get isUpdatingEngine => _isUpdatingEngine;
  bool get isLoadingFiles => _isLoadingFiles;
  bool get instagramLoggedIn => _instagramLoggedIn;
  bool get douyinLoggedIn => _douyinLoggedIn;
  bool get facebookLoggedIn => _facebookLoggedIn;
  bool get pixivLoggedIn => _pixivLoggedIn;
  bool get tiktokLoggedIn => _tiktokLoggedIn;
  bool get xLoggedIn => _xLoggedIn;
  String? get engineError => _engineError;
  String? get analyzeError => _analyzeError;
  MediaInfo? get currentPreview => _currentPreview;
  int get cacheBytes => _cacheBytes;

  DownloadItem? findItemById(String id) {
    final idx = _itemIndexById[id];
    if (idx != null && idx >= 0 && idx < _items.length && _items[idx].id == id) {
      return _items[idx];
    }
    for (final item in _items) {
      if (item.id == id) return item;
    }
    return null;
  }

  void _setItems(List<DownloadItem> next) {
    _items = next;
    _itemIndexById.clear();
    var active = 0;
    var paused = 0;
    for (int i = 0; i < _items.length; i++) {
      final it = _items[i];
      _itemIndexById[it.id] = i;
      if (it.isActive) {
        active++;
      } else if (it.isPaused) {
        paused++;
      }
    }
    _activeDownloadCount = active;
    _pausedDownloadCount = paused;
    _itemsRevision++;
  }

  // ===========================================================================
  // PER-ARTIST SAVED PROFILE LINKS ("Lanjut Unduh")
  // ===========================================================================
  CreatorProfileRecord? getCreatorProfile(
    String platformFolder,
    String creatorFolder,
  ) {
    final key = CreatorProfileRecord.buildLookupKey(platformFolder, creatorFolder);
    return _creatorProfiles[key];
  }

  Future<void> saveCreatorProfile({
    required MediaPlatform platform,
    required String creatorFolder,
    required String profileUrl,
    String? displayName,
  }) async {
    final cleanUrl = UrlParser.extractUrl(profileUrl) ?? profileUrl.trim();
    if (cleanUrl.isEmpty || creatorFolder.trim().isEmpty) return;
    final record = CreatorProfileRecord(
      platform: platform,
      creatorFolder: creatorFolder.trim(),
      displayName: (displayName?.trim().isNotEmpty ?? false)
          ? displayName!.trim()
          : creatorFolder.trim(),
      profileUrl: cleanUrl,
      lastSyncedAt: DateTime.now(),
    );
    _creatorProfiles[record.lookupKey] = record;
    _notifyImmediate();
    try {
      await _storage.saveCreatorProfiles(_creatorProfiles.values.toList());
    } catch (_) {}
  }

  Future<void> removeCreatorProfile(
    String platformFolder,
    String creatorFolder,
  ) async {
    final key = CreatorProfileRecord.buildLookupKey(platformFolder, creatorFolder);
    if (_creatorProfiles.remove(key) == null) return;
    _notifyImmediate();
    try {
      await _storage.saveCreatorProfiles(_creatorProfiles.values.toList());
    } catch (_) {}
  }

  void _autoRememberCreatorProfile(MediaInfo info) {
    final candidateUrl = info.creatorProfileUrl?.trim().isNotEmpty == true
        ? info.creatorProfileUrl!.trim()
        : (info.isBulkProfile ? info.originalUrl.trim() : '');
    if (candidateUrl.isEmpty || !candidateUrl.startsWith('http')) return;
    final author = info.author.trim();
    if (author.isEmpty ||
        author.toLowerCase() == info.platform.label.toLowerCase() ||
        author.toLowerCase() == 'umum') {
      return;
    }
    unawaited(
      saveCreatorProfile(
        platform: info.platform,
        creatorFolder: author,
        profileUrl: candidateUrl,
        displayName: author,
      ),
    );
  }

  // ===========================================================================
  // DOWNLOADED MARKERS (ALL PLATFORMS)
  // ===========================================================================
  bool isMarkedDownloaded(String markerKey) {
    return markerKey.isNotEmpty && _downloadedMarkers.contains(markerKey);
  }

  Future<void> markDownloaded(String markerKey) async {
    final key = markerKey.trim();
    if (key.isEmpty || _downloadedMarkers.contains(key)) return;
    _downloadedMarkers = {..._downloadedMarkers, key};
    _notifyImmediate();
    try {
      await _storage.saveDownloadedMarkers(_downloadedMarkers);
    } catch (_) {}
  }

  Future<void> markManyDownloaded(Iterable<String> keys) async {
    final cleaned = keys.map((k) => k.trim()).where((k) => k.isNotEmpty);
    final next = {..._downloadedMarkers, ...cleaned};
    if (next.length == _downloadedMarkers.length) return;
    _downloadedMarkers = next;
    // Coalesce UI & disk writes during active bulk downloads so finishing
    // hundreds of items rapidly never freezes the UI or hammers storage.
    if (_activeDownloadCount > 0 && _items.length >= 40) {
      _notifyThrottled();
      _scheduleMarkersFlush();
      return;
    }
    _notifyImmediate();
    try {
      await _storage.saveDownloadedMarkers(_downloadedMarkers);
    } catch (_) {}
  }

  void _scheduleMarkersFlush() {
    if (_isDisposed) return;
    if (_markersFlushTimer?.isActive ?? false) return;
    _markersFlushTimer = Timer(const Duration(milliseconds: 1200), () {
      _markersFlushTimer = null;
      if (_isDisposed) return;
      unawaited(_storage.saveDownloadedMarkers(_downloadedMarkers));
    });
  }

  Future<void> unmarkDownloaded(String markerKey) async {
    final key = markerKey.trim();
    if (key.isEmpty || !_downloadedMarkers.contains(key)) return;
    final next = Set<String>.from(_downloadedMarkers)..remove(key);
    _downloadedMarkers = next;
    _notifyImmediate();
    try {
      await _storage.saveDownloadedMarkers(_downloadedMarkers);
    } catch (_) {}
  }

  Future<void> unmarkMany(Iterable<String> keys) async {
    final toRemove =
        keys.map((k) => k.trim()).where((k) => k.isNotEmpty).toSet();
    if (toRemove.isEmpty) return;
    final next = Set<String>.from(_downloadedMarkers)..removeAll(toRemove);
    if (next.length == _downloadedMarkers.length) return;
    _downloadedMarkers = next;
    _notifyImmediate();
    try {
      await _storage.saveDownloadedMarkers(_downloadedMarkers);
    } catch (_) {}
  }

  Future<void> clearAllDownloadedMarkers() async {
    if (_downloadedMarkers.isEmpty) return;
    _downloadedMarkers = <String>{};
    _notifyImmediate();
    try {
      await _storage.saveDownloadedMarkers(_downloadedMarkers);
    } catch (_) {}
  }

  // ===========================================================================
  // EXPORT / IMPORT BACKUP (SETTINGS + MARKERS + ARTIST PROFILES + CURATED + HISTORY)
  // ===========================================================================
  String buildBackupJson() {
    return _storage.buildBackupJson(
      settings: _settings,
      downloadedMarkers: _downloadedMarkers,
      creatorProfiles: _creatorProfiles.values.toList(growable: false),
      history: _items,
      albumMetadata: _albumMetadata,
      photoRatings: _photoRatings,
      curatedCatalog: _curatedCatalog,
    );
  }

  /// Prepares a 100% up-to-date Full Migration JSON by first flushing pending
  /// writes and reconciling `curatedCatalog` against currently kept files on
  /// this device (so pre-v2.5.0 files, privacy flags, tags, and deletions are
  /// all reflected without loss).
  Future<String> prepareFullMigrationBackupJson() async {
    await flushPendingStateWrites();
    if (_managedFiles.isNotEmpty) {
      try {
        await syncCuratedCatalogWithDeviceFiles(refreshFirst: false);
      } catch (_) {}
    }
    return buildBackupJson();
  }

  Future<bool> exportBackupToFile() async {
    final now = DateTime.now();
    final stamp =
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}';
    final json = await prepareFullMigrationBackupJson();
    return _bridge.exportBackupFile(
      jsonContent: json,
      fileName: 'all_download_backup_$stamp.json',
    );
  }

  Future<BackupDataBundle?> pickAndParseBackupFile() async {
    final raw = await _bridge.importBackupFile();
    if (raw == null || raw.trim().isEmpty) return null;
    return _storage.parseBackupJson(raw);
  }

  BackupDataBundle parseBackupText(String rawJson) {
    return _storage.parseBackupJson(rawJson);
  }

  Future<void> applyBackup(
    BackupDataBundle bundle, {
    required bool merge,
  }) async {
    _settings = bundle.settings;
    themeNotifier.value = _settings.themeMode;
    _applyRateLimitSettings();

    if (merge) {
      _downloadedMarkers = {..._downloadedMarkers, ...bundle.downloadedMarkers};
      for (final rec in bundle.creatorProfiles) {
        _creatorProfiles.putIfAbsent(rec.lookupKey, () => rec);
      }
      bundle.albumMetadata.forEach((k, v) {
        _albumMetadata.putIfAbsent(k, () => v);
      });
      bundle.photoRatings.forEach((k, v) {
        _photoRatings.putIfAbsent(k, () => v);
      });
      bundle.curatedCatalog.forEach((k, v) {
        final existing = _curatedCatalog[k];
        if (existing == null) {
          _curatedCatalog[k] = v;
        } else {
          final mergedFiles = _mergeKeptFiles(existing.keptFiles, v.keptFiles);
          _curatedCatalog[k] = existing.copyWith(
            keptFiles: mergedFiles,
            totalPages: existing.totalPages > v.totalPages
                ? existing.totalPages
                : v.totalPages,
            tags: existing.tags.isNotEmpty ? existing.tags : v.tags,
            updatedAt: DateTime.now(),
          );
        }
      });
      final existingIds = _items.map((e) => e.id).toSet();
      final incoming = bundle.history
          .where((e) => !existingIds.contains(e.id))
          .toList(growable: false);
      _setItems([..._items, ...incoming]);
    } else {
      _downloadedMarkers = Set<String>.from(bundle.downloadedMarkers);
      _creatorProfiles
        ..clear()
        ..addEntries(
          bundle.creatorProfiles.map((r) => MapEntry(r.lookupKey, r)),
        );
      _albumMetadata
        ..clear()
        ..addAll(bundle.albumMetadata);
      _photoRatings
        ..clear()
        ..addAll(bundle.photoRatings);
      _curatedCatalog
        ..clear()
        ..addAll(bundle.curatedCatalog);
      final activeNow = _items.where((i) => i.isActive).toList(growable: false);
      _setItems([...activeNow, ...bundle.history]);
    }
    _rebuildCuratedAlbumIndex();
    _albumMetadataRevision++;
    _photoRatingsRevision++;
    _curatedCatalogRevision++;

    _notifyImmediate();

    await Future.wait([
      _storage.saveSettings(_settings),
      _storage.saveDownloadedMarkers(_downloadedMarkers),
      _storage.saveCreatorProfiles(_creatorProfiles.values.toList()),
      _storage.saveAlbumMetadata(_albumMetadata),
      _storage.savePhotoRatings(_photoRatings),
      _storage.saveCuratedCatalog(_curatedCatalog),
      _storage.saveHistory(_items),
    ]);
  }

  void _applyRateLimitSettings() {
    final maxAlbums = _settings.maxConcurrentAlbums.clamp(
      AppSettings.minConcurrentAlbums,
      AppSettings.maxConcurrentAlbumsLimit,
    );
    _albumTaskPool.setMaxConcurrent(maxAlbums);
    _directFilePool.setMaxConcurrent((maxAlbums + 1).clamp(2, 6));
  }

  Future<void> _applyRateLimitDelay(String taskId) async {
    final ms = _settings.downloadRateLimitMs;
    if (ms <= 0 || _isDisposed || _isTaskStopped(taskId)) return;
    await Future<void>.delayed(Duration(milliseconds: ms));
  }

  // ===========================================================================
  // BOOTSTRAP (INSTANT LAUNCH — ZERO EAGER PYTHON / WEBVIEW / MEDIASTORE BLOCK)
  // ===========================================================================
  Future<void> bootstrap() async {
    try {
      _progressSub = _bridge.progressStream.listen(
        _handleNativeProgress,
        onError: (_) {},
      );
      _shareSub = _bridge.shareStream.listen(
        _dispatchIncomingSharedLink,
        onError: (_) {},
      );
      _actionSub = _bridge.actionStream.listen(
        (action) {
          if (action == 'pause_all') {
            unawaited(pauseAllDownloads());
          }
        },
        onError: (_) {},
      );
    } catch (_) {}

    unawaited(_checkInitialSharedLink());

    // Attach uninstall-proof persistent vault dir right away if All Files Access is already granted
    try {
      final persistentDir = await _bridge.getPersistentDataDir();
      if (persistentDir != null && persistentDir.isNotEmpty) {
        _storage.setPersistentStateDir(persistentDir);
      }
    } catch (_) {}

    // Phase 1 (< 5ms): load tiny settings first so theme & Home screen render immediately!
    _settings =
        await _storage.loadSettings().catchError((_) => const AppSettings());
    themeNotifier.value = _settings.themeMode;
    _applyRateLimitSettings();
    unawaited(_bridge.setSecureScreen(_settings.secureScreenEnabled));
    _notifyImmediate();

    // Phase 2 (background): load history/markers/profiles via off-thread isolate + permissions
    unawaited(_finishBootstrapAsync());
  }

  Future<void> _finishBootstrapAsync() async {
    final localData = await Future.wait<dynamic>([
      _storage.loadHistory().catchError((_) => <DownloadItem>[]),
      _storage.loadDownloadedMarkers().catchError((_) => null),
      _storage
          .loadCreatorProfiles()
          .catchError((_) => <CreatorProfileRecord>[]),
      _storage
          .loadAlbumMetadata()
          .catchError((_) => <String, AlbumMetadata>{}),
      _storage
          .loadPhotoRatings()
          .catchError((_) => <String, ContentRating>{}),
      _storage
          .loadCuratedCatalog()
          .catchError((_) => <String, CuratedWorkRecord>{}),
    ]);
    if (_isDisposed) return;

    _setItems(localData[0] as List<DownloadItem>);

    final savedMarkers = localData[1] as Set<String>?;
    if (savedMarkers != null) {
      _downloadedMarkers = savedMarkers;
    } else {
      final seeded = <String>{};
      for (final it in _items) {
        if (it.status == DownloadStatus.completed) {
          final key = it.markerKey.isNotEmpty
              ? it.markerKey
              : canonicalMarkerKey(it.sourceUrl);
          if (key.isNotEmpty) seeded.add(key);
        }
      }
      _downloadedMarkers = seeded;
      if (seeded.isNotEmpty) {
        unawaited(_storage.saveDownloadedMarkers(_downloadedMarkers));
      }
    }

    final loadedProfiles = localData[2] as List<CreatorProfileRecord>;
    _creatorProfiles
      ..clear()
      ..addEntries(loadedProfiles.map((r) => MapEntry(r.lookupKey, r)));

    final loadedAlbumMeta = localData[3] as Map<String, AlbumMetadata>;
    _albumMetadata
      ..clear()
      ..addAll(loadedAlbumMeta);
    _albumMetadataRevision++;

    final loadedRatings = localData[4] as Map<String, ContentRating>;
    _photoRatings
      ..clear()
      ..addAll(loadedRatings);
    _photoRatingsRevision++;

    final loadedCurated = localData[5] as Map<String, CuratedWorkRecord>;
    _curatedCatalog
      ..clear()
      ..addAll(loadedCurated);
    _rebuildCuratedAlbumIndex();
    _curatedCatalogRevision++;

    _notifyImmediate();

    await refreshPermissions();
    if (_storage.persistentStateDirPath != null && !_persistentSyncCompleted) {
      unawaited(syncPersistentVaultAndState());
    }

    // Defer yt-dlp/FFmpeg native init so app startup stays completely snappy.
    // Files & Browser sessions load lazily when user opens File / Settings tabs!
    unawaited(
      Future<void>.delayed(const Duration(seconds: 2), () {
        if (_isDisposed) return;
        if (_settings.trashEnabled && _settings.trashRetentionDays > 0) {
          unawaited(_purgeExpiredTrashSilently());
        } else {
          unawaited(refreshTrashItems());
        }
      }),
    );
    unawaited(
      Future<void>.delayed(const Duration(seconds: 3), () {
        if (_isDisposed) return;
        unawaited(ensureEngineInitialized());
      }),
    );
  }

  /// Connects to the uninstall-proof `Documents/.all_download_vault/state` directory:
  /// - On a fresh reinstall / clear-data, automatically restores ALL settings,
  ///   downloaded/skipped markers, artist profile links, Pixiv album tags,
  ///   per-photo Biasa/Ecchi/NSFW ratings, and history!
  /// - On first-time activation, mirrors all local state into persistent storage
  ///   and migrates legacy `Android/data/.../private_vault` files safely!
  Future<bool> syncPersistentVaultAndState({
    String? overrideStateDir,
    bool forceResync = false,
  }) async {
    if (_isDisposed || _isSyncingPersistent) return false;
    if (_persistentSyncCompleted && !forceResync) return true;
    _isSyncingPersistent = true;
    try {
      String? dirPath = overrideStateDir?.trim();
      if (dirPath == null || dirPath.isEmpty) {
        dirPath = _storage.persistentStateDirPath;
      }
      if (dirPath == null || dirPath.isEmpty) {
        try {
          dirPath = await _bridge.getPersistentDataDir();
        } catch (_) {
          dirPath = null;
        }
      }
      if (dirPath == null || dirPath.isEmpty) return false;

      _storage.setPersistentStateDir(dirPath);
      final hasLocalSettings = await _storage.hasLocalSavedSettings();
      final snapshot = await _storage.loadPersistentSnapshot();
      if (_isDisposed) return false;

      if (snapshot != null) {
        if (!hasLocalSettings && snapshot.settings != null) {
          _settings = snapshot.settings!;
          themeNotifier.value = _settings.themeMode;
          _applyRateLimitSettings();
        }
        if (snapshot.downloadedMarkers != null &&
            snapshot.downloadedMarkers!.isNotEmpty) {
          _downloadedMarkers = {
            ...snapshot.downloadedMarkers!,
            ..._downloadedMarkers,
          };
        }
        for (final rec in snapshot.creatorProfiles) {
          _creatorProfiles.putIfAbsent(rec.lookupKey, () => rec);
        }
        snapshot.albumMetadata.forEach((k, v) {
          _albumMetadata.putIfAbsent(k, () => v);
        });
        snapshot.photoRatings.forEach((k, v) {
          _photoRatings.putIfAbsent(k, () => v);
        });
        snapshot.curatedCatalog.forEach((k, v) {
          _curatedCatalog.putIfAbsent(k, () => v);
        });
        if (snapshot.history.isNotEmpty) {
          final existingIds = _items.map((e) => e.id).toSet();
          final missing = snapshot.history
              .where((e) => !existingIds.contains(e.id))
              .toList(growable: false);
          if (missing.isNotEmpty) {
            _setItems([..._items, ...missing]);
          }
        }
        _rebuildCuratedAlbumIndex();
        _albumMetadataRevision++;
        _photoRatingsRevision++;
        _curatedCatalogRevision++;
      }

      _persistentSyncCompleted = true;
      _notifyImmediate();

      // Mirror the unified state back to BOTH local & persistent storage
      await Future.wait([
        _storage.saveSettings(_settings),
        if (_downloadedMarkers.isNotEmpty || snapshot?.downloadedMarkers != null)
          _storage.saveDownloadedMarkers(_downloadedMarkers),
        if (_creatorProfiles.isNotEmpty || snapshot?.creatorProfiles.isNotEmpty == true)
          _storage.saveCreatorProfiles(_creatorProfiles.values.toList()),
        if (_albumMetadata.isNotEmpty || snapshot?.albumMetadata.isNotEmpty == true)
          _storage.saveAlbumMetadata(_albumMetadata),
        if (_photoRatings.isNotEmpty || snapshot?.photoRatings.isNotEmpty == true)
          _storage.savePhotoRatings(_photoRatings),
        if (_curatedCatalog.isNotEmpty || snapshot?.curatedCatalog.isNotEmpty == true)
          _storage.saveCuratedCatalog(_curatedCatalog),
        if (_items.isNotEmpty || snapshot?.history.isNotEmpty == true)
          _storage.saveHistory(_items),
      ]);

      if (overrideStateDir == null) {
        unawaited(_migrateLegacyVaultAndRefresh());
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      _isSyncingPersistent = false;
    }
  }

  Future<void> _migrateLegacyVaultAndRefresh() async {
    try {
      await _bridge.migrateLegacyPrivateVault();
    } catch (_) {}
    if (!_isDisposed) {
      await refreshManagedFiles();
    }
  }

  Future<void> ensureEngineInitialized() async {
    if (_engineInitStarted || _isDisposed) return;
    _engineInitStarted = true;
    await _initEngineInBackground();
  }

  Future<void> _checkInitialSharedLink() async {
    try {
      final initialShared = await _bridge.getInitialSharedText();
      if (initialShared != null && initialShared.trim().isNotEmpty) {
        _dispatchIncomingSharedLink(initialShared);
      }
    } catch (_) {}
  }

  Future<void> _initEngineInBackground() async {
    _isInitializing = true;
    try {
      _engineStatus = await _bridge.initEngine();
      _engineError = null;
    } catch (e) {
      _engineError = e.toString();
    } finally {
      _isInitializing = false;
      _notifyImmediate();
    }
  }

  Future<PermissionStatusInfo> refreshPermissions() async {
    try {
      _permissionStatus = await _bridge.checkPermissions();
      _permissionChecked = true;
      _notifyImmediate();
      if (_permissionStatus.allFilesGranted && !_persistentSyncCompleted) {
        unawaited(syncPersistentVaultAndState());
      }
    } catch (_) {}
    return _permissionStatus;
  }

  Future<PermissionStatusInfo> requestStoragePermissions() async {
    try {
      _permissionStatus = await _bridge.requestPermissions();
      _permissionChecked = true;
      _notifyImmediate();
      if (_permissionStatus.allFilesGranted && !_persistentSyncCompleted) {
        unawaited(syncPersistentVaultAndState());
      } else {
        unawaited(refreshManagedFiles());
      }
    } catch (_) {}
    return _permissionStatus;
  }

  Future<bool> requestAllFilesAccess() async {
    try {
      return await _bridge.requestAllFilesAccess();
    } catch (_) {
      return false;
    }
  }

  Future<bool> requestNotificationPermission() async {
    try {
      final ok = await _bridge.requestNotificationPermission();
      await refreshPermissions();
      return ok;
    } catch (_) {
      return false;
    }
  }

  Future<bool> requestIgnoreBatteryOptimizations() async {
    try {
      return await _bridge.requestIgnoreBatteryOptimizations();
    } catch (_) {
      return false;
    }
  }

  Future<bool> canAuthenticateBiometric() => _bridge.canAuthenticateBiometric();

  Future<bool> authenticateBiometric({
    String title = 'Buka Kunci all_download',
    String subtitle = 'Verifikasi sidik jari atau kunci layar HP Anda',
  }) =>
      _bridge.authenticateBiometric(title: title, subtitle: subtitle);

  Future<bool> openAppSettings() async {
    try {
      return await _bridge.openAppSettings();
    } catch (_) {
      return false;
    }
  }

  Future<void> refreshBrowserSessions() async {
    try {
      final status = await _bridge.getBrowserSessionStatus();
      _instagramLoggedIn = status['instagram'] ?? false;
      _douyinLoggedIn = status['douyin'] ?? false;
      _facebookLoggedIn = status['facebook'] ?? false;
      _pixivLoggedIn = status['pixiv'] ?? false;
      _tiktokLoggedIn = status['tiktok'] ?? false;
      _xLoggedIn = status['x'] ?? false;
      _notifyImmediate();
    } catch (_) {}
  }

  Future<bool> openBrowserLogin(String platform) async {
    try {
      final saved = await _bridge.openBrowserLogin(platform);
      await refreshBrowserSessions();
      if (saved) {
        switch (platform.toLowerCase()) {
          case 'instagram':
            _instagramLoggedIn = true;
            break;
          case 'douyin':
            _douyinLoggedIn = true;
            break;
          case 'facebook':
            _facebookLoggedIn = true;
            break;
          case 'pixiv':
            _pixivLoggedIn = true;
            break;
          case 'tiktok':
            _tiktokLoggedIn = true;
            break;
          case 'x':
          case 'twitter':
            _xLoggedIn = true;
            break;
        }
        _notifyImmediate();
      }
      return saved;
    } catch (_) {
      return false;
    }
  }

  Future<void> clearBrowserSessions() async {
    try {
      await _bridge.clearBrowserSessions();
      _instagramLoggedIn = false;
      _douyinLoggedIn = false;
      _facebookLoggedIn = false;
      _pixivLoggedIn = false;
      _tiktokLoggedIn = false;
      _xLoggedIn = false;
      _notifyImmediate();
    } catch (_) {}
  }

  /// Smart tab-switch refresh:
  /// - Hydrates 10,000–50,000+ files instantaneously (<80ms via background isolate)
  ///   from the local TSV cache on first open.
  /// - Because downloads, deletes, trash restores, and privacy moves all patch
  ///   `_managedFiles` in-memory instantaneously (<1ms), skips expensive full
  ///   FUSE rescans during active downloads or within [maxAge] (default 10 min).
  ///   Manual pull-to-refresh passes `force: true`.
  Future<void> refreshManagedFilesIfStale({
    Duration maxAge = const Duration(minutes: 10),
  }) async {
    if (_isLoadingFiles) return;
    if (_managedFiles.isNotEmpty &&
        (_activeDownloadCount > 0 ||
            DateTime.now().difference(_lastManagedFilesRefresh) < maxAge)) {
      return;
    }
    await refreshManagedFiles(force: true);
  }

  ManagedFile _managedFileFromSavedResult(SavedFileResult saved) {
    final lowerMime = saved.mimeType.toLowerCase();
    final lowerName = saved.fileName.toLowerCase();
    final MediaKind kind;
    if (lowerMime.startsWith('video/') ||
        lowerName.endsWith('.mp4') ||
        lowerName.endsWith('.webm') ||
        lowerName.endsWith('.mkv') ||
        lowerName.endsWith('.m4v')) {
      kind = MediaKind.video;
    } else if (lowerMime.startsWith('audio/') ||
        lowerName.endsWith('.mp3') ||
        lowerName.endsWith('.m4a') ||
        lowerName.endsWith('.ogg') ||
        lowerName.endsWith('.flac') ||
        lowerName.endsWith('.wav')) {
      kind = MediaKind.audio;
    } else {
      kind = MediaKind.image;
    }
    return ManagedFile(
      fileName: saved.fileName,
      mimeType: saved.mimeType,
      mediaKind: kind,
      fileSize: saved.fileSize,
      modifiedAt: DateTime.now(),
      relativePath: saved.folderLabel,
      savedPath: saved.savedPath,
      contentUri: saved.contentUri,
      platformFolder: saved.platformFolder,
      creatorFolder: saved.creatorFolder,
      albumFolder: saved.albumFolder,
      isPrivate: saved.isPrivate,
    );
  }

  /// Injects newly downloaded or restored files directly into `_managedFiles`
  /// in **< 1ms** (zero 40,000-file FUSE rescan!), marks the in-memory index
  /// fresh, persists the local TSV cache debounced in background, and survives
  /// any concurrent in-flight disk scan.
  void _upsertManagedFilesInMemory(
    List<ManagedFile> incoming, {
    bool notifyNow = true,
  }) {
    if (_isDisposed || incoming.isEmpty) return;
    final incomingByKey = <String, ManagedFile>{};
    for (final f in incoming) {
      final key = f.uniqueKey;
      if (key.isEmpty) continue;
      _pendingDeletedKeys.remove(key);
      incomingByKey[key] = f;
      if (_isLoadingFiles) {
        _inMemoryUpsertedDuringScan[key] = f;
      }
    }
    if (incomingByKey.isEmpty) return;

    final next = <ManagedFile>[
      ...incomingByKey.values,
      for (final existing in _managedFiles)
        if (!incomingByKey.containsKey(existing.uniqueKey)) existing,
    ];
    _managedFiles = List<ManagedFile>.unmodifiable(next);
    _cachedVisibleSourceRef = null;
    _lastManagedFilesRefresh = DateTime.now();
    _managedFilesMutationGen++;
    _scheduleFileIndexCacheFlush();
    if (notifyNow) {
      if (_activeDownloadCount > 1 && _items.length >= 40) {
        _notifyThrottled();
      } else {
        _notifyImmediate();
      }
    }
  }

  List<ManagedFile> _finalizeScannedManagedFiles(List<ManagedFile> scanned) {
    final pendingUpserts = Map<String, ManagedFile>.from(
      _inMemoryUpsertedDuringScan,
    );
    _inMemoryUpsertedDuringScan.clear();

    if (pendingUpserts.isEmpty && _pendingDeletedKeys.isEmpty) {
      return List<ManagedFile>.unmodifiable(scanned);
    }

    final scannedKeys = <String>{};
    final filtered = <ManagedFile>[];
    for (final f in scanned) {
      final key = f.uniqueKey;
      if (_pendingDeletedKeys.contains(key)) continue;
      scannedKeys.add(key);
      filtered.add(f);
    }
    final extras = <ManagedFile>[
      for (final entry in pendingUpserts.entries)
        if (!scannedKeys.contains(entry.key) &&
            !_pendingDeletedKeys.contains(entry.key))
          entry.value,
    ];
    if (extras.isEmpty) {
      return List<ManagedFile>.unmodifiable(filtered);
    }
    return List<ManagedFile>.unmodifiable([...extras, ...filtered]);
  }

  Future<void> refreshManagedFiles({bool force = false}) async {
    if (_isLoadingFiles) {
      if (!force) return;
      final genBeforeWait = _managedFilesMutationGen;
      final inflight = _activeFilesRefreshFuture;
      if (inflight != null) {
        await inflight;
      }
      // Coalesce: if no new files mutated while the in-flight scan was running,
      // that scan ALREADY delivered fresh results — never run a 2nd full scan!
      if (_isDisposed ||
          _isLoadingFiles ||
          _managedFilesMutationGen == genBeforeWait) {
        return;
      }
    }
    if (!force &&
        _managedFiles.isNotEmpty &&
        DateTime.now().difference(_lastManagedFilesRefresh) <
            const Duration(seconds: 12)) {
      return;
    }
    final completer = Completer<void>();
    _activeFilesRefreshFuture = completer.future;
    _isLoadingFiles = true;
    _inMemoryUpsertedDuringScan.clear();

    // Instant cold-start hydration from packed local TSV index before native scan completes!
    if (!_hydratedFileCacheOnce && _managedFiles.isEmpty) {
      _hydratedFileCacheOnce = true;
      try {
        final cached = await _storage.loadManagedFilesCache();
        if (!_isDisposed && cached.isNotEmpty && _managedFiles.isEmpty) {
          _managedFiles = List<ManagedFile>.unmodifiable(
            _pendingDeletedKeys.isEmpty
                ? cached
                : cached
                    .where((f) => !_pendingDeletedKeys.contains(f.uniqueKey)),
          );
          _notifyImmediate();
        }
      } catch (_) {}
    } else {
      _notifyImmediate();
    }

    try {
      final packed = await _bridge.listManagedFilesPacked();
      if (packed != null) {
        final parsed = await parsePackedManagedFilesInIsolate(packed);
        final hadUpserts = _inMemoryUpsertedDuringScan.isNotEmpty;
        _managedFiles = _finalizeScannedManagedFiles(parsed);
        _cachedVisibleSourceRef = null;
        _lastManagedFilesRefresh = DateTime.now();
        if (hadUpserts) {
          _scheduleFileIndexCacheFlush();
        } else {
          unawaited(_storage.saveManagedFilesCacheRaw(packed));
        }
      } else {
        final fresh = await _bridge.listManagedFiles();
        _managedFiles = _finalizeScannedManagedFiles(fresh);
        _cachedVisibleSourceRef = null;
        _lastManagedFilesRefresh = DateTime.now();
        unawaited(_storage.saveManagedFilesCache(_managedFiles));
      }
    } catch (e) {
      debugPrint('refreshManagedFiles error: $e');
      // Fallback to legacy Map listing if packed transfer ever failed
      try {
        final fresh = await _bridge.listManagedFiles();
        if (fresh.isNotEmpty) {
          _managedFiles = _finalizeScannedManagedFiles(fresh);
          _cachedVisibleSourceRef = null;
          _lastManagedFilesRefresh = DateTime.now();
        }
      } catch (_) {}
    } finally {
      _isLoadingFiles = false;
      if (!completer.isCompleted) completer.complete();
      if (identical(_activeFilesRefreshFuture, completer.future)) {
        _activeFilesRefreshFuture = null;
      }
      _notifyImmediate();
    }
  }

  void clearPreview() {
    _currentPreview = null;
    _analyzeError = null;
    _notifyImmediate();
  }

  Future<MediaInfo?> analyzeLink(String rawInput) async {
    final cleanUrl = UrlParser.extractUrl(rawInput);
    if (cleanUrl == null) {
      _analyzeError =
          'Tautan tidak valid. Tempel link dari YouTube, TikTok, Douyin, Instagram, X, Pixiv, atau Facebook.';
      _currentPreview = null;
      _notifyImmediate();
      return null;
    }

    _isAnalyzing = true;
    _analyzeError = null;
    _currentPreview = null;
    _notifyImmediate();

    try {
      final cookiesPath =
          await _storage.getCookiesFilePath(_settings.customCookies);
      final info = await _extractor.analyzeLink(
        rawInput: cleanUrl,
        cookiesPath: cookiesPath,
      );
      _currentPreview = info;
      _analyzeError = null;
      _autoRememberCreatorProfile(info);
      return info;
    } catch (e) {
      _analyzeError = e.toString().replaceFirst('Exception: ', '');
      _currentPreview = null;
      return null;
    } finally {
      _isAnalyzing = false;
      _notifyImmediate();
    }
  }

  MediaFormatOption pickDefaultOption(MediaInfo info) {
    final options = info.options;
    if (options.isEmpty) {
      throw Exception('Tidak ada format unduhan tersedia.');
    }

    switch (_settings.defaultQuality) {
      case DefaultQualityPreset.audioMp3:
        return options.firstWhere(
          (o) => o.isAudio && o.extension == 'mp3',
          orElse: () => options.firstWhere(
            (o) => o.isAudio,
            orElse: () => options.first,
          ),
        );
      case DefaultQualityPreset.p1080:
        return _closestVideoOption(options, 1080);
      case DefaultQualityPreset.p720:
        return _closestVideoOption(options, 720);
      case DefaultQualityPreset.p480:
        return _closestVideoOption(options, 480);
      case DefaultQualityPreset.best:
        return options.first;
    }
  }

  MediaFormatOption _closestVideoOption(
    List<MediaFormatOption> options,
    int targetHeight,
  ) {
    final videos = options.where((o) => o.kind == MediaKind.video).toList();
    if (videos.isEmpty) return options.first;
    final exact = videos.where((o) => o.height == targetHeight).toList();
    if (exact.isNotEmpty) return exact.first;
    final lower = videos
        .where((o) => o.height != null && o.height! <= targetHeight)
        .toList()
      ..sort((a, b) => (b.height ?? 0).compareTo(a.height ?? 0));
    if (lower.isNotEmpty) return lower.first;
    return videos.first;
  }

  String _nextTaskId(String prefix) {
    _taskSeq++;
    return '${DateTime.now().millisecondsSinceEpoch}_${prefix}_$_taskSeq';
  }

  Map<String, dynamic> _encodeResumePayload({
    required MediaFormatOption option,
    String? pixivIllustId,
    bool isPixivUgoira = false,
    List<String> extraMarkerKeys = const [],
    List<String> tags = const [],
    bool markAlbumKey = true,
    List<int>? pageIndices,
    List<String>? explicitFileNames,
    int? originalTotalPages,
    List<CuratedKeptFile>? onlyKeptFiles,
  }) {
    return {
      'engine': option.engine.name,
      'directUrl': option.directUrl,
      'galleryUrls': option.galleryUrls,
      'headers': option.headers,
      'ytDlpFormatSelector': option.ytDlpFormatSelector,
      'audioOnly': option.isAudio,
      'extension': option.extension,
      'mediaKind': option.kind.name,
      if (option.isUgoira) 'isUgoira': true,
      if (option.ugoiraFrames.isNotEmpty)
        'ugoiraFrames':
            option.ugoiraFrames.map((f) => f.toJson()).toList(growable: false),
      if (pixivIllustId != null && pixivIllustId.isNotEmpty)
        'pixivIllustId': pixivIllustId,
      if (isPixivUgoira) 'isPixivUgoira': true,
      if (extraMarkerKeys.isNotEmpty) 'extraMarkerKeys': extraMarkerKeys,
      if (tags.isNotEmpty) 'tags': tags,
      if (pageIndices != null && pageIndices.isNotEmpty)
        'pageIndices': pageIndices,
      if (explicitFileNames != null && explicitFileNames.isNotEmpty)
        'explicitFileNames': explicitFileNames,
      if (originalTotalPages != null && originalTotalPages > 0)
        'originalTotalPages': originalTotalPages,
      if (onlyKeptFiles != null && onlyKeptFiles.isNotEmpty)
        'onlyKeptFiles':
            onlyKeptFiles.map((e) => e.toJson()).toList(growable: false),
      'markAlbumKey': markAlbumKey,
    };
  }

  Future<DownloadItem> startDownload(
    MediaInfo info,
    MediaFormatOption option, {
    List<String> extraMarkerKeys = const [],
    bool markAlbumKey = true,
    List<int>? pageIndices,
    List<String>? explicitFileNames,
    int? originalTotalPages,
  }) async {
    if (_permissionChecked &&
        !_permissionStatus.granted &&
        _permissionStatus.sdkInt <= 28) {
      await requestStoragePermissions();
    }
    _autoRememberCreatorProfile(info);

    final taskId = _nextTaskId('dl');
    final markerKey = info.markerKey;
    final initialSubFiles = _buildInitialSubFiles(
      taskId,
      info,
      option,
      explicitFileNames: explicitFileNames,
    );
    final resumePayload = _encodeResumePayload(
      option: option,
      extraMarkerKeys: extraMarkerKeys,
      tags: info.tags,
      markAlbumKey: markAlbumKey,
      pageIndices: pageIndices,
      explicitFileNames: explicitFileNames,
      originalTotalPages: originalTotalPages,
    );

    final initialItem = DownloadItem(
      id: taskId,
      sourceUrl: info.originalUrl,
      markerKey: markerKey,
      platform: info.platform,
      title: info.title,
      author: info.author,
      thumbnailUrl: info.thumbnailUrl,
      formatLabel: option.label,
      extension: option.extension,
      mediaKind: option.kind,
      status: DownloadStatus.queued,
      progress: 0,
      statusText: initialSubFiles.length > 1
          ? 'Menyiapkan ${initialSubFiles.length} file...'
          : 'Menyiapkan unduhan...',
      createdAt: DateTime.now(),
      subFiles: initialSubFiles,
      resumePayload: resumePayload,
    );

    _setItems([initialItem, ..._items]);
    _notifyImmediate();

    if (option.engine == DownloadEngine.directHttp) {
      unawaited(
        _runDirectHttpDownload(
          taskId,
          info,
          option,
          extraMarkerKeys: extraMarkerKeys,
          markAlbumKey: markAlbumKey,
          pageIndices: pageIndices,
          explicitFileNames: explicitFileNames,
          originalTotalPages: originalTotalPages,
        ),
      );
    } else {
      unawaited(
        _runYtDlpDownload(
          taskId,
          info,
          option,
          extraMarkerKeys: extraMarkerKeys,
          markAlbumKey: markAlbumKey,
        ),
      );
    }

    return initialItem;
  }

  List<SubFileTask> _buildInitialSubFiles(
    String taskId,
    MediaInfo info,
    MediaFormatOption option, {
    List<String>? explicitFileNames,
  }) {
    final safeBase = _sanitizeBaseName(info.title);
    if (option.engine == DownloadEngine.directHttp) {
      final urls = option.isMultiImage
          ? option.galleryUrls
          : [if (option.directUrl != null) option.directUrl!];
      if (urls.isNotEmpty) {
        return List<SubFileTask>.generate(urls.length, (i) {
          final explicit = (explicitFileNames != null &&
                  i < explicitFileNames.length &&
                  explicitFileNames[i].trim().isNotEmpty)
              ? explicitFileNames[i].trim()
              : null;
          final suffix = urls.length > 1 ? '_${i + 1}' : '';
          final ext = _detectExtFromUrlOrDefault(urls[i], option.extension);
          return SubFileTask(
            id: '${taskId}_$i',
            fileName: explicit ?? '$safeBase$suffix.$ext',
            status: DownloadStatus.queued,
          );
        }, growable: false);
      }
    }
    return [
      SubFileTask(
        id: '${taskId}_0',
        fileName: '$safeBase.${option.extension}',
        status: DownloadStatus.queued,
      ),
    ];
  }

  /// Downloads ONLY the user-selected photos from a multi-photo post (ALL platforms).
  /// Any photo/album already marked downloaded is strictly skipped unless unmarked first!
  Future<int> downloadSelectedPhotos(
    MediaInfo info,
    List<SelectableMediaItem> selected,
  ) async {
    if (selected.isEmpty) return 0;
    if (_permissionChecked &&
        !_permissionStatus.granted &&
        _permissionStatus.sdkInt <= 28) {
      await requestStoragePermissions();
    }

    if (isMarkedDownloaded(info.markerKey)) {
      return 0;
    }

    final eligible =
        selected.where((item) => !isMarkedDownloaded(item.markerKey)).toList();
    if (eligible.isEmpty) return 0;

    final urls = <String>[];
    final extraKeys = <String>[];
    final pageIndices = <int>[];
    final explicitFileNames = <String>[];
    final safeBase = _sanitizeBaseName(info.title);
    final totalAvailable = info.selectableItems.length;

    for (final item in eligible) {
      final u = item.directUrl;
      if (u != null && u.startsWith('http')) {
        final origIdx = info.selectableItems.indexWhere(
          (candidate) => candidate.id == item.id || candidate.directUrl == u,
        );
        final resolvedIdx = origIdx >= 0 ? origIdx : urls.length;
        urls.add(u);
        pageIndices.add(resolvedIdx);
        final ext = _detectExtFromUrlOrDefault(u, item.extension);
        final suffix = totalAvailable > 1 ? '_${resolvedIdx + 1}' : '';
        explicitFileNames.add('$safeBase$suffix.$ext');
        if (item.markerKey.isNotEmpty) extraKeys.add(item.markerKey);
      }
    }
    if (urls.isEmpty) return 0;

    final allPagesCovered = info.selectableItems.isEmpty ||
        info.selectableItems.every(
          (p) =>
              extraKeys.contains(p.markerKey) ||
              isMarkedDownloaded(p.markerKey),
        );

    final first = eligible.first;
    final customOption = MediaFormatOption(
      id: 'selected_photos_${DateTime.now().millisecondsSinceEpoch}',
      label: eligible.length > 1
          ? '${eligible.length} Foto Terpilih'
          : 'Foto Terpilih',
      subtitle: '${first.extension.toUpperCase()} • ${info.author}',
      extension: first.extension,
      kind: MediaKind.image,
      engine: DownloadEngine.directHttp,
      directUrl: urls.first,
      galleryUrls: urls,
      headers: first.headers,
    );

    await startDownload(
      info,
      customOption,
      extraMarkerKeys: extraKeys,
      markAlbumKey: allPagesCovered,
      pageIndices: pageIndices,
      explicitFileNames: explicitFileNames,
      originalTotalPages: totalAvailable > 0 ? totalAvailable : urls.length,
    );
    return urls.length;
  }

  /// Bulk downloads selected items from ANY Profile or Playlist URL
  /// (Pixiv, YouTube, TikTok, IG, X, FB, Douyin).
  /// Any item already marked downloaded is strictly skipped unless unmarked first!
  /// Items passed in [skipped] are NOT downloaded, yet marked as downloaded so
  /// future "Lanjut Unduh" profile checks automatically skip them.
  Future<int> startBulkDownloads(
    MediaInfo collectionInfo,
    List<SelectableMediaItem> selected, {
    bool audioOnly = false,
    List<SelectableMediaItem> skipped = const [],
  }) async {
    if (selected.isEmpty && skipped.isEmpty) return 0;
    _autoRememberCreatorProfile(collectionInfo);

    if (skipped.isNotEmpty) {
      await markManyDownloaded(
        skipped.map((e) => e.markerKey).where((k) => k.isNotEmpty),
      );
    }

    if (selected.isEmpty) return 0;
    if (_permissionChecked &&
        !_permissionStatus.granted &&
        _permissionStatus.sdkInt <= 28) {
      await requestStoragePermissions();
    }

    final eligible =
        selected.where((sel) => !isMarkedDownloaded(sel.markerKey)).toList();
    if (eligible.isEmpty) return 0;

    final directQueue = <(String, SelectableMediaItem)>[];
    final ytDlpQueue = <(String, SelectableMediaItem)>[];
    final newItems = <DownloadItem>[];

    for (int i = 0; i < eligible.length; i++) {
      final sel = eligible[i];
      final taskId = _nextTaskId('bulk');
      final isAudio = audioOnly && sel.kind == MediaKind.video;
      final ext = isAudio ? 'mp3' : sel.extension;
      final kind = isAudio ? MediaKind.audio : sel.kind;
      final effectiveGallery = sel.galleryUrls.isNotEmpty
          ? sel.galleryUrls
          : (sel.kind == MediaKind.image &&
                  sel.directUrl != null &&
                  sel.directUrl!.startsWith('http')
              ? <String>[sel.directUrl!]
              : const <String>[]);
      final isSocialPostResolve = !isAudio &&
          (collectionInfo.platform == MediaPlatform.instagram ||
              collectionInfo.platform == MediaPlatform.x ||
              collectionInfo.platform == MediaPlatform.douyin ||
              (collectionInfo.platform == MediaPlatform.tiktok &&
                  sel.kind == MediaKind.image)) &&
          sel.sourcePostUrl != null &&
          sel.sourcePostUrl!.startsWith('http');
      final isDirect = !isAudio &&
          ((sel.pixivIllustId != null && sel.pixivIllustId!.isNotEmpty) ||
              effectiveGallery.isNotEmpty ||
              (sel.engine == DownloadEngine.directHttp &&
                  sel.directUrl != null &&
                  sel.directUrl!.startsWith('http')) ||
              isSocialPostResolve);

      final resumePayload = <String, dynamic>{
        'engine': isDirect ? DownloadEngine.directHttp.name : DownloadEngine.ytDlp.name,
        if (sel.pixivIllustId != null && sel.pixivIllustId!.isNotEmpty)
          'pixivIllustId': sel.pixivIllustId,
        if (sel.isPixivUgoira) 'isPixivUgoira': true,
        if (sel.directUrl != null) 'directUrl': sel.directUrl,
        'galleryUrls': effectiveGallery,
        'headers': sel.headers,
        'ytDlpFormatSelector': isAudio
            ? null
            : 'bestvideo[vcodec^=avc1][ext=mp4]+bestaudio[ext=m4a]/bestvideo[ext=mp4]+bestaudio[ext=m4a]/best[ext=mp4]/best',
        'audioOnly': isAudio,
        'extension': ext,
        'mediaKind': kind.name,
        'extraMarkerKeys': [sel.markerKey],
        if (sel.tags.isNotEmpty) 'tags': sel.tags,
        'markAlbumKey': true,
      };

      final safeTitleBase = _sanitizeBaseName(sel.title);
      final initialSubs = effectiveGallery.length > 1
          ? List<SubFileTask>.generate(
              effectiveGallery.length,
              (idx) {
                final subExt = _detectExtFromUrlOrDefault(
                  effectiveGallery[idx],
                  ext,
                );
                return SubFileTask(
                  id: '${taskId}_$idx',
                  fileName: '${safeTitleBase}_${idx + 1}.$subExt',
                  status: DownloadStatus.queued,
                );
              },
              growable: false,
            )
          : [
              SubFileTask(
                id: '${taskId}_0',
                fileName: '$safeTitleBase.$ext',
                status: DownloadStatus.queued,
              ),
            ];

      newItems.add(
        DownloadItem(
          id: taskId,
          sourceUrl:
              sel.sourcePostUrl ?? sel.directUrl ?? collectionInfo.originalUrl,
          markerKey: sel.markerKey,
          platform: collectionInfo.platform,
          title: sel.title,
          author: sel.author ?? collectionInfo.author,
          thumbnailUrl: sel.thumbnailUrl,
          formatLabel: isAudio
              ? 'Audio MP3 (Massal)'
              : (effectiveGallery.length > 1
                  ? 'Massal (${effectiveGallery.length} file)'
                  : 'Massal (${ext.toUpperCase()})'),
          extension: ext,
          mediaKind: kind,
          status: DownloadStatus.queued,
          progress: 0,
          statusText: 'Dalam antrean (${i + 1}/${eligible.length})...',
          createdAt: DateTime.now(),
          subFiles: initialSubs,
          resumePayload: resumePayload,
        ),
      );

      if (isDirect) {
        directQueue.add((taskId, sel));
      } else {
        ytDlpQueue.add((taskId, sel));
      }
    }

    _setItems([...newItems.reversed, ..._items]);
    _notifyImmediate();

    if (directQueue.isNotEmpty) {
      unawaited(_processDirectBulkPool(collectionInfo, directQueue));
    }
    if (ytDlpQueue.isNotEmpty) {
      unawaited(
        _processYtDlpBulkQueue(
          collectionInfo,
          ytDlpQueue,
          audioOnly: audioOnly,
        ),
      );
    }
    return eligible.length;
  }

  /// Rate-limited & dynamically resizable worker pool controlled by
  /// `AppSettings.maxConcurrentAlbums` (1..6) and `downloadRateLimitMs`.
  Future<void> _processDirectBulkPool(
    MediaInfo collectionInfo,
    List<(String, SelectableMediaItem)> queue,
  ) async {
    final pixivCookie = collectionInfo.platform == MediaPlatform.pixiv
        ? await _resolvePixivCookieHeader()
        : '';

    int cursor = 0;
    final workerCount = queue.length < AppSettings.maxConcurrentAlbumsLimit
        ? queue.length
        : AppSettings.maxConcurrentAlbumsLimit;

    Future<void> worker() async {
      while (true) {
        if (_isDisposed || cursor >= queue.length) return;
        final done = await _albumTaskPool.run(() async {
          if (_isDisposed || cursor >= queue.length) return true;
          final (taskId, sel) = queue[cursor++];

          if (_isTaskStopped(taskId)) return false;

          final itemAuthor = sel.author ?? collectionInfo.author;
          final singleInfo = MediaInfo(
            originalUrl:
                sel.sourcePostUrl ?? sel.directUrl ?? collectionInfo.originalUrl,
            platform: collectionInfo.platform,
            title: sel.title,
            author: itemAuthor,
            thumbnailUrl: sel.thumbnailUrl,
            extractorLabel: collectionInfo.extractorLabel,
            options: const [],
            tags: sel.tags,
          );

          if (sel.pixivIllustId != null && sel.pixivIllustId!.isNotEmpty) {
            await _executePixivArtworkTask(
              taskId: taskId,
              illustId: sel.pixivIllustId!,
              info: singleInfo,
              headers: sel.headers,
              pixivCookie: pixivCookie,
              isUgoiraHint: sel.isPixivUgoira,
              extraMarkerKeys: [sel.markerKey],
              acquireAlbumSlot: false,
            );
            await _applyRateLimitDelay(taskId);
            return false;
          }

          final effectiveGallery = sel.galleryUrls.isNotEmpty
              ? sel.galleryUrls
              : (sel.kind == MediaKind.image &&
                      sel.directUrl != null &&
                      sel.directUrl!.startsWith('http')
                  ? <String>[sel.directUrl!]
                  : const <String>[]);
          final primaryDirect = (sel.directUrl != null &&
                  sel.directUrl!.startsWith('http'))
              ? sel.directUrl
              : (effectiveGallery.isNotEmpty ? effectiveGallery.first : null);

          if (primaryDirect != null) {
            final opt = MediaFormatOption(
              id: 'bulk_direct_${sel.id}',
              label: effectiveGallery.length > 1
                  ? '${effectiveGallery.length} File'
                  : sel.extension.toUpperCase(),
              subtitle: 'Direct',
              extension: sel.extension,
              kind: sel.kind,
              engine: DownloadEngine.directHttp,
              directUrl: primaryDirect,
              galleryUrls: effectiveGallery,
              headers: sel.headers,
            );
            await _runDirectHttpDownload(
              taskId,
              singleInfo,
              opt,
              extraMarkerKeys: [sel.markerKey],
              acquireAlbumSlot: false,
            );
            // If a pre-extracted signed CDN URL expired/403'd during a long bulk
            // queue (Instagram/X/Douyin/TikTok), re-extract fresh URLs automatically!
            final afterDirect = findItemById(taskId);
            if (!_isTaskStopped(taskId) &&
                afterDirect?.status == DownloadStatus.failed &&
                sel.sourcePostUrl != null &&
                sel.sourcePostUrl!.startsWith('http') &&
                (collectionInfo.platform == MediaPlatform.instagram ||
                    collectionInfo.platform == MediaPlatform.x ||
                    collectionInfo.platform == MediaPlatform.douyin ||
                    collectionInfo.platform == MediaPlatform.tiktok)) {
              await _executeSocialPostBulkTask(
                taskId: taskId,
                info: singleInfo,
                postUrl: sel.sourcePostUrl!,
                extraMarkerKeys: [sel.markerKey],
              );
            }
            await _applyRateLimitDelay(taskId);
          } else if (sel.sourcePostUrl != null &&
              sel.sourcePostUrl!.startsWith('http')) {
            await _executeSocialPostBulkTask(
              taskId: taskId,
              info: singleInfo,
              postUrl: sel.sourcePostUrl!,
              extraMarkerKeys: [sel.markerKey],
            );
            await _applyRateLimitDelay(taskId);
          }
          return false;
        });
        if (done) return;
      }
    }

    await Future.wait(List.generate(workerCount, (_) => worker()));
  }

  /// Resolves an Instagram or X/Twitter profile post URL (photo, multi-photo,
  /// mixed carousel, GIF, or Reel/video) into direct downloadable media URLs so
  /// photo & carousel posts NEVER fail inside yt-dlp!
  Future<void> _executeSocialPostBulkTask({
    required String taskId,
    required MediaInfo info,
    required String postUrl,
    required List<String> extraMarkerKeys,
  }) async {
    if (_isTaskStopped(taskId)) return;
    _updateItem(
      taskId,
      (item) => item.copyWith(
        status: DownloadStatus.downloading,
        statusText: 'Memuat media postingan ${info.platform.label}...',
      ),
    );

    try {
      MediaInfo? resolved;
      if (info.platform == MediaPlatform.x) {
        resolved = await _extractor.directExtractors.extractXFallback(postUrl);
      } else if (info.platform == MediaPlatform.instagram) {
        final igCookie = await _safeCookieHeader('https://www.instagram.com/');
        resolved = await _extractor.directExtractors.extractInstagramDirect(
          postUrl,
          cookieHeader: igCookie,
        );
      } else if (info.platform == MediaPlatform.douyin) {
        resolved = await _extractor.directExtractors.extractDouyin(postUrl);
      } else if (info.platform == MediaPlatform.tiktok) {
        resolved =
            await _extractor.directExtractors.extractTikTokFallback(postUrl);
      }

      if (_isTaskStopped(taskId)) return;

      if (resolved == null) {
        final cookiesPath =
            await _storage.getCookiesFilePath(_settings.customCookies);
        resolved = await _extractor.analyzeLink(
          rawInput: postUrl,
          cookiesPath: cookiesPath,
        );
      }

      if (_isTaskStopped(taskId)) return;

      // Gather ALL direct photos + videos from this post/carousel/tweet!
      final allDirectUrls = <String>[];
      final seenUrls = <String>{};
      Map<String, String> resolvedHeaders = const {};

      for (final opt in resolved.options) {
        if (opt.engine != DownloadEngine.directHttp || opt.isAudio) continue;
        if (resolvedHeaders.isEmpty && opt.headers.isNotEmpty) {
          resolvedHeaders = opt.headers;
        }
        if (opt.galleryUrls.isNotEmpty) {
          for (final u in opt.galleryUrls) {
            if (u.startsWith('http') && seenUrls.add(u)) allDirectUrls.add(u);
          }
        } else if (opt.directUrl != null &&
            opt.directUrl!.startsWith('http') &&
            seenUrls.add(opt.directUrl!)) {
          allDirectUrls.add(opt.directUrl!);
        }
      }

      final effectiveInfo = MediaInfo(
        originalUrl: postUrl,
        platform: info.platform,
        title: resolved.title.trim().isNotEmpty ? resolved.title : info.title,
        author: resolved.author.trim().isNotEmpty &&
                resolved.author != info.platform.label
            ? resolved.author
            : info.author,
        thumbnailUrl: resolved.thumbnailUrl ?? info.thumbnailUrl,
        extractorLabel: resolved.extractorLabel,
        options: resolved.options,
        tags: resolved.tags.isNotEmpty ? resolved.tags : info.tags,
      );

      if (allDirectUrls.isNotEmpty) {
        final firstExt = _detectExtFromUrlOrDefault(allDirectUrls.first, 'jpg');
        final firstKind =
            (firstExt == 'mp4' || firstExt == 'webm' || firstExt == 'm4v')
                ? MediaKind.video
                : MediaKind.image;
        final opt = MediaFormatOption(
          id: 'social_bulk_$taskId',
          label: allDirectUrls.length > 1
              ? '${allDirectUrls.length} Media'
              : firstExt.toUpperCase(),
          subtitle: effectiveInfo.extractorLabel,
          extension: firstExt,
          kind: firstKind,
          engine: DownloadEngine.directHttp,
          directUrl: allDirectUrls.first,
          galleryUrls: allDirectUrls,
          headers: resolvedHeaders,
        );
        await _runDirectHttpDownload(
          taskId,
          effectiveInfo,
          opt,
          extraMarkerKeys: extraMarkerKeys,
          acquireAlbumSlot: false,
        );
        return;
      }

      // Fallback for video-only posts needing yt-dlp
      if (resolved.options.isNotEmpty) {
        await _runYtDlpDownload(
          taskId,
          effectiveInfo,
          pickDefaultOption(resolved),
          extraMarkerKeys: extraMarkerKeys,
        );
        return;
      }

      throw Exception('Media tidak ditemukan pada postingan ini.');
    } catch (e) {
      if (_isTaskStopped(taskId)) return;
      final cleanErr = e.toString().replaceFirst('Exception: ', '').trim();
      _updateItem(
        taskId,
        (item) => item.copyWith(
          status: DownloadStatus.failed,
          statusText: 'Unduhan gagal',
          errorMessage: cleanErr,
        ),
      );
      _schedulePostDownloadSync(includeMediaRefresh: false);
    }
  }

  Future<void> _executePixivArtworkTask({
    required String taskId,
    required String illustId,
    required MediaInfo info,
    required Map<String, String> headers,
    required String pixivCookie,
    bool isUgoiraHint = false,
    required List<String> extraMarkerKeys,
    bool acquireAlbumSlot = true,
    List<CuratedKeptFile>? onlyKeptFiles,
    int? originalTotalPages,
  }) async {
    if (acquireAlbumSlot) {
      await _albumTaskPool.run(() async {
        await _executePixivArtworkTask(
          taskId: taskId,
          illustId: illustId,
          info: info,
          headers: headers,
          pixivCookie: pixivCookie,
          isUgoiraHint: isUgoiraHint,
          extraMarkerKeys: extraMarkerKeys,
          acquireAlbumSlot: false,
          onlyKeptFiles: onlyKeptFiles,
          originalTotalPages: originalTotalPages,
        );
        await _applyRateLimitDelay(taskId);
      });
      return;
    }
    if (_isTaskStopped(taskId)) return;

    final effectiveHeaders = {
      ...headers,
      ...DirectExtractors.buildPixivCdnHeaders(
        cookieHeader: pixivCookie,
        customCookies: _settings.customCookies,
      ),
    };

    // Ensure every downloaded Pixiv album has its tags (fallback fetch only if batch omitted tags).
    var effectiveInfo = info;
    if (effectiveInfo.tags.isEmpty) {
      final fetchedTags = await _extractor.directExtractors.fetchPixivIllustTags(
        illustId,
        cookieHeader: pixivCookie,
        customCookies: _settings.customCookies,
      );
      if (_isTaskStopped(taskId)) return;
      if (fetchedTags.isNotEmpty) {
        effectiveInfo = MediaInfo(
          originalUrl: info.originalUrl,
          platform: info.platform,
          title: info.title,
          author: info.author,
          thumbnailUrl: info.thumbnailUrl,
          duration: info.duration,
          extractorLabel: info.extractorLabel,
          options: info.options,
          thumbnailHeaders: info.thumbnailHeaders,
          selectableItems: info.selectableItems,
          isBulkProfile: info.isBulkProfile,
          creatorProfileUrl: info.creatorProfileUrl,
          tags: fetchedTags,
        );
      }
    }

    Future<bool> tryRunUgoira() async {
      _updateItem(
        taskId,
        (item) => item.copyWith(
          status: DownloadStatus.downloading,
          statusText: 'Memuat metadata animasi Ugoira...',
        ),
      );
      final ugoira = await _extractor.directExtractors.fetchPixivUgoiraMeta(
        illustId,
        cookieHeader: pixivCookie,
        customCookies: _settings.customCookies,
      );
      if (_isTaskStopped(taskId)) return true;
      if (ugoira == null) return false;

      final opt = MediaFormatOption(
        id: 'px_ugoira_$illustId',
        label: 'Ugoira MP4',
        subtitle: 'Pixiv Ugoira',
        extension: 'mp4',
        kind: MediaKind.video,
        engine: DownloadEngine.directHttp,
        directUrl: ugoira.zipUrl,
        headers: effectiveHeaders,
        isUgoira: true,
        ugoiraFrames: ugoira.frames,
      );
      final safeBase = _sanitizeBaseName(effectiveInfo.title);
      _updateItem(
        taskId,
        (item) => item.copyWith(
          extension: 'mp4',
          mediaKind: MediaKind.video,
          formatLabel: 'Ugoira MP4',
          subFiles: [
            SubFileTask(
              id: '${taskId}_0',
              fileName: '$safeBase.mp4',
              status: DownloadStatus.queued,
            ),
          ],
          resumePayload: _encodeResumePayload(
            option: opt,
            pixivIllustId: illustId,
            isPixivUgoira: true,
            extraMarkerKeys: extraMarkerKeys,
            tags: effectiveInfo.tags,
          ),
        ),
      );
      await _runDirectHttpDownload(
        taskId,
        effectiveInfo,
        opt,
        extraMarkerKeys: extraMarkerKeys,
        acquireAlbumSlot: false,
        pixivIllustId: illustId,
        perFilePrivate: onlyKeptFiles != null && onlyKeptFiles.isNotEmpty
            ? [onlyKeptFiles.first.isPrivate]
            : null,
      );
      return true;
    }

    if (isUgoiraHint) {
      final ran = await tryRunUgoira();
      if (ran) return;
    }

    _updateItem(
      taskId,
      (item) => item.copyWith(
        status: DownloadStatus.downloading,
        statusText: 'Memuat daftar halaman Pixiv...',
      ),
    );

    final cached = _pixivPagesCache[illustId];
    final origUrls = (cached != null && cached.isNotEmpty)
        ? cached
        : await _extractor.directExtractors.fetchPixivIllustOriginalUrls(
            illustId,
            cookieHeader: pixivCookie,
            customCookies: _settings.customCookies,
          );

    if (_isTaskStopped(taskId)) return;

    // Auto-detect Ugoira even if bulk metadata wasn't available (Pixiv Ugoira cover contains `_ugoira`)!
    final looksLikeUgoira = origUrls.length == 1 &&
        origUrls.first.toLowerCase().contains('_ugoira');
    if (origUrls.isEmpty || looksLikeUgoira) {
      final ran = await tryRunUgoira();
      if (ran) return;
    }

    if (origUrls.isNotEmpty) {
      _pixivPagesCache[illustId] = origUrls;
    }

    if (origUrls.isEmpty) {
      _updateItem(
        taskId,
        (item) => item.copyWith(
          status: DownloadStatus.failed,
          statusText: 'Gagal mengambil halaman Pixiv',
          errorMessage:
              'Karya R-18 / member Pixiv memerlukan login di Pengaturan (dan aktifkan tampilan R-18 di akun Pixiv).',
          subFiles: item.subFiles
              .map((s) => s.copyWith(
                    status: DownloadStatus.failed,
                    errorMessage: 'Halaman Pixiv tidak dapat diakses',
                  ))
              .toList(growable: false),
        ),
      );
      _schedulePostDownloadSync(includeMediaRefresh: false);
      return;
    }

    List<String> targetUrls = origUrls;
    List<int>? targetPageIndices;
    List<String>? targetExplicitNames;
    List<bool?>? targetPerFilePrivate;
    final resolvedTotalPages = originalTotalPages ?? origUrls.length;

    // Curated Keep-Only selective restore: download ONLY the exact kept pages!
    if (onlyKeptFiles != null && onlyKeptFiles.isNotEmpty) {
      final pickedUrls = <String>[];
      final pickedIndices = <int>[];
      final pickedNames = <String>[];
      final pickedPriv = <bool?>[];
      for (final kept in onlyKeptFiles) {
        final idx = kept.pageIndex;
        if (idx >= 0 && idx < origUrls.length) {
          pickedUrls.add(origUrls[idx]);
          pickedIndices.add(idx);
          pickedNames.add(kept.fileName);
          pickedPriv.add(kept.isPrivate);
        } else if (origUrls.length == 1 && pickedUrls.isEmpty) {
          pickedUrls.add(origUrls.first);
          pickedIndices.add(0);
          pickedNames.add(kept.fileName);
          pickedPriv.add(kept.isPrivate);
        }
      }
      if (pickedUrls.isNotEmpty) {
        targetUrls = pickedUrls;
        targetPageIndices = pickedIndices;
        targetExplicitNames = pickedNames;
        targetPerFilePrivate = pickedPriv;
      }
    }

    final ext = _detectExtFromUrlOrDefault(targetUrls.first, 'jpg');
    final opt = MediaFormatOption(
      id: 'px_bulk_$illustId',
      label: onlyKeptFiles != null && onlyKeptFiles.isNotEmpty
          ? 'Pulihkan ${targetUrls.length} Foto Terpilih'
          : (targetUrls.length > 1 ? '${targetUrls.length} Halaman' : 'Original HD'),
      subtitle: 'Pixiv',
      extension: ext,
      kind: MediaKind.image,
      engine: DownloadEngine.directHttp,
      directUrl: targetUrls.first,
      galleryUrls: targetUrls,
      headers: effectiveHeaders,
    );

    // Save resolved galleryUrls into resumePayload so Pause/Resume skips /pages API!
    _updateItem(
      taskId,
      (item) => item.copyWith(
        resumePayload: _encodeResumePayload(
          option: opt,
          pixivIllustId: illustId,
          extraMarkerKeys: extraMarkerKeys,
          tags: effectiveInfo.tags,
          pageIndices: targetPageIndices,
          explicitFileNames: targetExplicitNames,
          originalTotalPages: resolvedTotalPages,
          onlyKeptFiles: onlyKeptFiles,
        ),
      ),
    );

    await _runDirectHttpDownload(
      taskId,
      effectiveInfo,
      opt,
      extraMarkerKeys: extraMarkerKeys,
      acquireAlbumSlot: false,
      pageIndices: targetPageIndices,
      explicitFileNames: targetExplicitNames,
      originalTotalPages: resolvedTotalPages,
      pixivIllustId: illustId,
      perFilePrivate: targetPerFilePrivate,
    );
  }

  /// Controlled sequential queue for CPU-heavy native yt-dlp/FFmpeg bulk items.
  Future<void> _processYtDlpBulkQueue(
    MediaInfo collectionInfo,
    List<(String, SelectableMediaItem)> queue, {
    required bool audioOnly,
  }) async {
    for (final (taskId, sel) in queue) {
      if (_isDisposed) return;
      if (_isTaskStopped(taskId)) continue;

      final itemAuthor = sel.author ?? collectionInfo.author;
      final singleInfo = MediaInfo(
        originalUrl:
            sel.sourcePostUrl ?? sel.directUrl ?? collectionInfo.originalUrl,
        platform: collectionInfo.platform,
        title: sel.title,
        author: itemAuthor,
        thumbnailUrl: sel.thumbnailUrl,
        extractorLabel: collectionInfo.extractorLabel,
        options: const [],
      );

      final isAudio = audioOnly && sel.kind == MediaKind.video;
      final opt = MediaFormatOption(
        id: 'bulk_ytdlp_${sel.id}',
        label: isAudio ? 'Audio MP3' : 'Video HD MP4',
        subtitle: 'yt-dlp',
        extension: isAudio ? 'mp3' : 'mp4',
        kind: isAudio ? MediaKind.audio : MediaKind.video,
        engine: DownloadEngine.ytDlp,
        ytDlpFormatSelector: isAudio
            ? null
            : 'bestvideo[vcodec^=avc1][ext=mp4]+bestaudio[ext=m4a]/bestvideo[ext=mp4]+bestaudio[ext=m4a]/best[ext=mp4]/best',
      );
      await _runYtDlpDownload(
        taskId,
        singleInfo,
        opt,
        extraMarkerKeys: [sel.markerKey],
      );
    }
  }

  // ===========================================================================
  // PAUSE / RESUME / RETRY / CANCEL CONTROLS
  // ===========================================================================
  bool _isTaskCancelled(String taskId) {
    if (_cancelledTaskIds.contains(taskId)) return true;
    final item = findItemById(taskId);
    return item == null || item.status == DownloadStatus.cancelled;
  }

  bool _isTaskPaused(String taskId) {
    if (_pausedTaskIds.contains(taskId)) return true;
    final item = findItemById(taskId);
    return item != null && item.status == DownloadStatus.paused;
  }

  bool _isTaskStopped(String taskId) =>
      _isTaskCancelled(taskId) || _isTaskPaused(taskId);

  Future<void> pauseDownload(String taskId) async {
    final item = findItemById(taskId);
    if (item == null || !item.isActive) return;

    _pausedTaskIds.add(taskId);
    final directToken = _directCancelTokens[taskId];
    if (directToken != null && !directToken.isCancelled) {
      directToken.cancel('PAUSED_BY_USER');
    } else {
      try {
        await _bridge.pauseDownload(taskId);
      } catch (_) {}
    }

    _updateItem(
      taskId,
      (it) => it.copyWith(
        status: DownloadStatus.paused,
        statusText: it.subFiles.length > 1
            ? 'Dijeda (${it.completedSubFilesCount}/${it.subFiles.length} selesai)'
            : 'Dijeda (${it.progress.clamp(0, 100).toStringAsFixed(0)}%)',
        subFiles: it.subFiles
            .map((s) => s.isActive
                ? s.copyWith(status: DownloadStatus.paused, speedText: '')
                : s)
            .toList(growable: false),
      ),
    );
    await _storage.saveHistory(_items);
  }

  Future<void> pauseAllDownloads() async {
    final actives = activeDownloads;
    for (final item in actives) {
      await pauseDownload(item.id);
    }
  }

  Future<void> resumeDownload(String taskId) async {
    final item = findItemById(taskId);
    if (item == null || item.isActive || item.status == DownloadStatus.completed) {
      return;
    }

    _pausedTaskIds.remove(taskId);
    _cancelledTaskIds.remove(taskId);

    _updateItem(
      taskId,
      (it) => it.copyWith(
        status: DownloadStatus.queued,
        clearError: true,
        statusText: 'Melanjutkan unduhan...',
        subFiles: it.subFiles
            .map((s) => s.status == DownloadStatus.completed
                ? s
                : s.copyWith(
                    status: DownloadStatus.queued,
                    speedText: '',
                  ))
            .toList(growable: false),
      ),
    );

    final payload = item.resumePayload ?? const <String, dynamic>{};
    final payloadTags = (payload['tags'] as List?)
            ?.map((e) => e.toString().trim())
            .where((e) => e.isNotEmpty)
            .toList(growable: false) ??
        const <String>[];
    final info = MediaInfo(
      originalUrl: item.sourceUrl,
      platform: item.platform,
      title: item.title,
      author: item.author,
      thumbnailUrl: item.thumbnailUrl,
      extractorLabel: 'Resume',
      options: const [],
      tags: payloadTags,
    );

    final extraKeys = (payload['extraMarkerKeys'] as List?)
            ?.map((e) => e.toString())
            .where((e) => e.isNotEmpty)
            .toList() ??
        <String>[if (item.markerKey.isNotEmpty) item.markerKey];
    final markAlbumKey = payload['markAlbumKey'] as bool? ?? true;

    final rawHeaders = payload['headers'];
    final headers = <String, String>{};
    if (rawHeaders is Map) {
      rawHeaders.forEach((k, v) {
        if (k != null && v != null) headers[k.toString()] = v.toString();
      });
    }
    if (item.platform == MediaPlatform.pixiv && !headers.containsKey('Referer')) {
      headers['Referer'] = 'https://www.pixiv.net/';
    }

    final pixivIllustId = payload['pixivIllustId']?.toString();
    final isPixivUgoira = payload['isPixivUgoira'] as bool? ?? false;
    final isUgoira = payload['isUgoira'] as bool? ?? false;
    final ugoiraFrames = (payload['ugoiraFrames'] as List?)
            ?.whereType<Map>()
            .map((e) => PixivUgoiraFrame.fromJson(Map<String, dynamic>.from(e)))
            .toList(growable: false) ??
        const <PixivUgoiraFrame>[];
    final galleryUrls = (payload['galleryUrls'] as List?)
            ?.map((e) => e.toString())
            .where((u) => u.startsWith('http'))
            .toList() ??
        const <String>[];
    final pageIndices = (payload['pageIndices'] as List?)
        ?.map((e) => (e as num?)?.toInt())
        .whereType<int>()
        .toList();
    final explicitFileNames = (payload['explicitFileNames'] as List?)
        ?.map((e) => e.toString())
        .toList();
    final originalTotalPages = (payload['originalTotalPages'] as num?)?.toInt();
    final onlyKeptFiles = (payload['onlyKeptFiles'] as List?)
        ?.whereType<Map>()
        .map((e) => CuratedKeptFile.fromJson(Map<String, dynamic>.from(e)))
        .where((e) => e.fileName.isNotEmpty)
        .toList(growable: false);
    final directUrl = payload['directUrl']?.toString();
    final engineStr = payload['engine']?.toString() ?? '';

    if (item.platform == MediaPlatform.pixiv) {
      final freshCookie = await _resolvePixivCookieHeader();
      headers.addAll(
        DirectExtractors.buildPixivCdnHeaders(
          cookieHeader: freshCookie,
          customCookies: _settings.customCookies,
        ),
      );
    }

    if (pixivIllustId != null &&
        pixivIllustId.isNotEmpty &&
        galleryUrls.isEmpty &&
        !isUgoira) {
      final pixivCookie = await _resolvePixivCookieHeader();
      unawaited(
        _executePixivArtworkTask(
          taskId: taskId,
          illustId: pixivIllustId,
          info: info,
          headers: headers,
          pixivCookie: pixivCookie,
          isUgoiraHint: isPixivUgoira,
          extraMarkerKeys: extraKeys,
          onlyKeptFiles: onlyKeptFiles,
          originalTotalPages: originalTotalPages,
        ),
      );
      return;
    }

    if (engineStr == DownloadEngine.directHttp.name &&
        ((directUrl != null && directUrl.startsWith('http')) ||
            galleryUrls.isNotEmpty)) {
      final opt = MediaFormatOption(
        id: 'resume_$taskId',
        label: item.formatLabel,
        subtitle: 'Resume',
        extension: item.extension,
        kind: item.mediaKind,
        engine: DownloadEngine.directHttp,
        directUrl:
            (directUrl != null && directUrl.startsWith('http'))
                ? directUrl
                : galleryUrls.first,
        galleryUrls: galleryUrls,
        headers: headers,
        isUgoira: isUgoira,
        ugoiraFrames: ugoiraFrames,
      );
      unawaited(
        _runDirectHttpDownload(
          taskId,
          info,
          opt,
          extraMarkerKeys: extraKeys,
          markAlbumKey: markAlbumKey,
          pageIndices: pageIndices,
          explicitFileNames: explicitFileNames,
          originalTotalPages: originalTotalPages,
          pixivIllustId: pixivIllustId,
        ),
      );
      return;
    }

    // Resume via yt-dlp (--continue automatically picks up .part file!)
    final isAudio = payload['audioOnly'] as bool? ??
        item.mediaKind == MediaKind.audio;
    final opt = MediaFormatOption(
      id: 'resume_ytdlp_$taskId',
      label: item.formatLabel,
      subtitle: 'yt-dlp',
      extension: item.extension,
      kind: isAudio ? MediaKind.audio : item.mediaKind,
      engine: DownloadEngine.ytDlp,
      ytDlpFormatSelector: payload['ytDlpFormatSelector']?.toString() ??
          (isAudio
              ? null
              : 'bestvideo[vcodec^=avc1][ext=mp4]+bestaudio[ext=m4a]/bestvideo[ext=mp4]+bestaudio[ext=m4a]/best[ext=mp4]/best'),
    );
    unawaited(
      _runYtDlpDownload(
        taskId,
        info,
        opt,
        extraMarkerKeys: extraKeys,
        markAlbumKey: markAlbumKey,
      ),
    );
  }

  Future<void> resumeAllPaused() async {
    final toResume = pausedDownloads;
    for (final item in toResume) {
      await resumeDownload(item.id);
    }
  }

  Future<void> retryAllFailed() async {
    final failed = _items
        .where((i) => i.status == DownloadStatus.failed && i.canResume)
        .toList(growable: false);
    for (final item in failed) {
      await resumeDownload(item.id);
    }
  }

  Future<void> cancelDownload(String taskId) async {
    _pausedTaskIds.remove(taskId);
    _cancelledTaskIds.add(taskId);
    final directToken = _directCancelTokens[taskId];
    if (directToken != null && !directToken.isCancelled) {
      directToken.cancel('Dibatalkan oleh pengguna');
    } else {
      try {
        await _bridge.cancelDownload(taskId);
      } catch (_) {}
    }
    _updateItem(
      taskId,
      (item) => item.copyWith(
        status: DownloadStatus.cancelled,
        statusText: 'Dibatalkan',
        subFiles: item.subFiles
            .map((s) => s.isActive || s.status == DownloadStatus.paused
                ? s.copyWith(status: DownloadStatus.cancelled, speedText: '')
                : s)
            .toList(growable: false),
      ),
    );
    _schedulePostDownloadSync(includeMediaRefresh: false);
  }

  Future<String> _safeCookieHeader(String url) async {
    try {
      return await _bridge.getCookieHeader(url);
    } catch (_) {
      return '';
    }
  }

  Future<String> _resolvePixivCookieHeader() async {
    final webViewCookie = await _safeCookieHeader('https://www.pixiv.net/');
    return DirectExtractors.mergePixivCookies(
      cookieHeader: webViewCookie,
      customCookies: _settings.customCookies,
    );
  }

  Future<void> _runYtDlpDownload(
    String taskId,
    MediaInfo info,
    MediaFormatOption option, {
    List<String> extraMarkerKeys = const [],
    bool markAlbumKey = true,
    bool? isPrivateOverride,
  }) async {
    await _ytDlpPool.run(() async {
      if (_isDisposed || _isTaskStopped(taskId)) return;

      final savePrivate =
          isPrivateOverride ?? info.platform.savesPrivateByDefault;

      _updateItem(
        taskId,
        (item) => item.copyWith(
          status: DownloadStatus.downloading,
          statusText: 'Memulai engine unduhan...',
          subFiles: item.subFiles.isEmpty
              ? [
                  SubFileTask(
                    id: '${taskId}_0',
                    fileName:
                        '${_sanitizeBaseName(info.title)}.${option.extension}',
                    status: DownloadStatus.downloading,
                  ),
                ]
              : [
                  item.subFiles.first
                      .copyWith(status: DownloadStatus.downloading),
                  ...item.subFiles.skip(1),
                ],
        ),
      );

      try {
        final cookiesPath =
            await _storage.getCookiesFilePath(_settings.customCookies);
        final saved = await _bridge.downloadWithYtDlp(
          taskId: taskId,
          url: info.originalUrl,
          formatSelector: option.ytDlpFormatSelector,
          audioOnly: option.isAudio,
          audioFormat: option.extension,
          cookiesPath: cookiesPath,
          useAria2c: _settings.useAria2c,
          platformFolder: info.platform.folderName,
          creatorFolder: info.author,
          isPrivate: savePrivate,
        );

        final completedSub = SubFileTask(
          id: '${taskId}_0',
          fileName: saved.fileName,
          status: DownloadStatus.completed,
          progress: 100,
          downloadedBytes: saved.fileSize,
          totalBytes: saved.fileSize,
          speedText: saved.skipped ? 'Dilewati (sudah ada)' : '',
          savedPath: saved.savedPath,
          contentUri: saved.contentUri,
          mimeType: saved.mimeType,
        );

        _updateItem(
          taskId,
          (item) => item.copyWith(
            status: DownloadStatus.completed,
            progress: 100,
            statusText: saved.skipped
                ? 'Dilewati — file sudah ada di ${saved.folderLabel}'
                : 'Tersimpan di ${saved.folderLabel}',
            savedPath: saved.savedPath,
            contentUri: saved.contentUri,
            fileName: saved.fileName,
            fileSize: saved.fileSize,
            mimeType: saved.mimeType,
            completedAt: DateTime.now(),
            subFiles: [completedSub],
            clearResumePayload: true,
          ),
        );

        await markManyDownloaded([
          if (markAlbumKey) info.markerKey,
          ...extraMarkerKeys,
        ]);

        final ytMarkerKey = info.markerKey.isNotEmpty
            ? info.markerKey
            : (extraMarkerKeys.isNotEmpty
                ? extraMarkerKeys.first
                : canonicalMarkerKey(info.originalUrl));
        if (ytMarkerKey.isNotEmpty) {
          _recordCuratedWork(
            markerKey: ytMarkerKey,
            sourceUrl: info.originalUrl,
            platformFolder: saved.platformFolder,
            creatorFolder: saved.creatorFolder,
            albumFolder: saved.albumFolder,
            title: info.title,
            isAudioOnly: option.isAudio,
            totalPages: 1,
            keptFiles: [
              CuratedKeptFile(
                pageIndex: 0,
                fileName: saved.fileName,
                isPrivate: saved.isPrivate,
              ),
            ],
            tags: info.tags,
          );
        }

        final ytIllustId = info.markerKey.startsWith('pixiv:')
            ? info.markerKey.substring(6)
            : null;
        if (info.tags.isNotEmpty ||
            (ytIllustId != null && ytIllustId.isNotEmpty)) {
          final resolvedAlbum = saved.albumFolder.trim().isNotEmpty
              ? saved.albumFolder.trim()
              : _sanitizeFolderSegmentLikeNative(info.title, '');
          if (resolvedAlbum.isNotEmpty) {
            await saveAlbumMetadata(
              platformFolder: saved.platformFolder,
              creatorFolder: saved.creatorFolder,
              albumFolder: resolvedAlbum,
              pixivIllustId: ytIllustId,
              tags: info.tags,
            );
          }
        }
        // Instant (<1ms) File-tab injection — no 40,000-file disk rescan needed!
        _upsertManagedFilesInMemory([_managedFileFromSavedResult(saved)]);
        _schedulePostDownloadSync();
      } catch (e) {
        final rawMsg = e.toString();
        final isPaused = rawMsg.contains('PAUSED') || _isTaskPaused(taskId);
        if (isPaused) {
          _updateItem(
            taskId,
            (item) => item.copyWith(
              status: DownloadStatus.paused,
              statusText:
                  'Dijeda (${item.progress.clamp(0, 100).toStringAsFixed(0)}%)',
              subFiles: item.subFiles
                  .map((s) => s.isActive
                      ? s.copyWith(status: DownloadStatus.paused, speedText: '')
                      : s)
                  .toList(growable: false),
            ),
          );
          _schedulePostDownloadSync(includeMediaRefresh: false);
          return;
        }

        final isCancelled =
            rawMsg.contains('CANCELLED') || _isTaskCancelled(taskId);
        final cleanErr = rawMsg.replaceFirst('Exception: ', '').trim();
        _updateItem(
          taskId,
          (item) => item.copyWith(
            status:
                isCancelled ? DownloadStatus.cancelled : DownloadStatus.failed,
            statusText: isCancelled ? 'Dibatalkan' : 'Unduhan gagal',
            errorMessage: isCancelled ? null : cleanErr,
            subFiles: item.subFiles
                .map((s) => s.copyWith(
                      status: isCancelled
                          ? DownloadStatus.cancelled
                          : DownloadStatus.failed,
                      speedText: '',
                      errorMessage: isCancelled ? null : cleanErr,
                    ))
                .toList(growable: false),
          ),
        );
        _schedulePostDownloadSync(includeMediaRefresh: false);
      }
    });
  }

  /// High-speed load-balanced Direct HTTP downloader with:
  /// - 5 concurrent HTTP streams
  /// - Pre-download duplicate check (zero `(1)` files!)
  /// - Full Pause / Resume preserving completed pages & HTTP Range `.part` resume!
  Future<void> _runDirectHttpDownload(
    String taskId,
    MediaInfo info,
    MediaFormatOption option, {
    List<String> extraMarkerKeys = const [],
    bool markAlbumKey = true,
    bool acquireAlbumSlot = true,
    List<int>? pageIndices,
    List<String>? explicitFileNames,
    int? originalTotalPages,
    String? pixivIllustId,
    bool? isPrivateOverride,
    List<bool?>? perFilePrivate,
  }) async {
    if (acquireAlbumSlot) {
      await _albumTaskPool.run(() async {
        await _runDirectHttpDownload(
          taskId,
          info,
          option,
          extraMarkerKeys: extraMarkerKeys,
          markAlbumKey: markAlbumKey,
          acquireAlbumSlot: false,
          pageIndices: pageIndices,
          explicitFileNames: explicitFileNames,
          originalTotalPages: originalTotalPages,
          pixivIllustId: pixivIllustId,
          isPrivateOverride: isPrivateOverride,
          perFilePrivate: perFilePrivate,
        );
        await _applyRateLimitDelay(taskId);
      });
      return;
    }
    if (_isDisposed || _isTaskStopped(taskId)) return;

    final cancelToken = CancelToken();
    _directCancelTokens[taskId] = cancelToken;

    try {
      final cacheDir = await getTemporaryDirectory();
      final urlsToDownload = option.isMultiFile
          ? option.galleryUrls
          : [if (option.directUrl != null) option.directUrl!];

      if (urlsToDownload.isEmpty) {
        throw Exception('URL unduhan langsung tidak tersedia.');
      }

      final safeBase = _sanitizeBaseName(info.title);
      final totalFiles = urlsToDownload.length;
      final existingItem = findItemById(taskId);
      final prevSubs = existingItem?.subFiles ?? const <SubFileTask>[];

      // Preserve already-completed sub-files when resuming a paused/failed album!
      final subTasks = List<SubFileTask>.generate(totalFiles, (i) {
        if (i < prevSubs.length && prevSubs[i].status == DownloadStatus.completed) {
          return prevSubs[i];
        }
        final explicit = (explicitFileNames != null &&
                i < explicitFileNames.length &&
                explicitFileNames[i].trim().isNotEmpty)
            ? explicitFileNames[i].trim()
            : null;
        final resolvedPageIdx =
            (pageIndices != null && i < pageIndices.length) ? pageIndices[i] : i;
        final totalRef = originalTotalPages ?? totalFiles;
        final suffix = totalRef > 1 ? '_${resolvedPageIdx + 1}' : '';
        final fileExt = option.isUgoira
            ? option.extension
            : _detectExtFromUrlOrDefault(urlsToDownload[i], option.extension);
        return SubFileTask(
          id: '${taskId}_$i',
          fileName: explicit ?? '$safeBase$suffix.$fileExt',
          status: DownloadStatus.queued,
        );
      });

      final fileSpeedBps = List<double>.filled(totalFiles, 0.0);
      final newlySavedResults = <SavedFileResult>[];
      SavedFileResult? firstSaved;
      SavedFileResult? lastSaved;
      int skippedCount = 0;

      final defaultSavePrivate =
          isPrivateOverride ?? info.platform.savesPrivateByDefault;
      final savedPrivacyFlags = List<bool>.filled(totalFiles, defaultSavePrivate);

      // Seed representative from previously completed sub-files if resuming
      for (final s in subTasks) {
        if (s.status == DownloadStatus.completed &&
            (s.savedPath != null && s.savedPath!.isNotEmpty)) {
          firstSaved ??= SavedFileResult(
            savedPath: s.savedPath!,
            contentUri: s.contentUri ?? '',
            fileName: s.fileName,
            fileSize: s.downloadedBytes,
            mimeType: s.mimeType ?? option.mimeType,
            folderLabel: defaultSavePrivate
                ? 'Privat/${info.platform.folderName}/${info.author}'
                : 'Pictures/all_download/${info.platform.folderName}/${info.author}',
            platformFolder: info.platform.folderName,
            creatorFolder: info.author,
            isPrivate: defaultSavePrivate,
          );
        }
      }

      _updateItem(
        taskId,
        (item) => item.copyWith(
          status: DownloadStatus.downloading,
          statusText: totalFiles > 1
              ? 'Mengunduh ${subTasks.where((s) => s.status == DownloadStatus.completed).length}/$totalFiles file...'
              : 'Menghubungkan...',
          subFiles: List<SubFileTask>.unmodifiable(subTasks),
        ),
      );

      void syncParent({bool immediate = false}) {
        double progressSum = 0;
        int completedCount = 0;
        int savingCount = 0;
        int downloadingCount = 0;
        double combinedSpeedBps = 0;
        int totalDownloadedBytes = 0;

        for (int idx = 0; idx < subTasks.length; idx++) {
          final st = subTasks[idx];
          totalDownloadedBytes += st.downloadedBytes;
          if (st.status == DownloadStatus.completed) {
            completedCount++;
            progressSum += 100.0;
          } else if (st.status == DownloadStatus.saving) {
            savingCount++;
            progressSum += 98.0;
          } else if (st.status == DownloadStatus.downloading) {
            downloadingCount++;
            combinedSpeedBps += fileSpeedBps[idx];
            progressSum += st.progress > 0 ? st.progress.clamp(0.0, 96.0) : 5.0;
          }
        }

        final overallPct = totalFiles > 0 ? (progressSum / totalFiles) : 0.0;
        final speedLabel = combinedSpeedBps > 512
            ? ' • ${_formatSpeed(combinedSpeedBps)}'
            : '';

        String statusLabel;
        if (totalFiles > 1) {
          statusLabel = '$completedCount/$totalFiles file selesai$speedLabel';
        } else {
          final single = subTasks.first;
          if (single.status == DownloadStatus.saving) {
            statusLabel = option.isUgoira
                ? 'Mengonversi Ugoira ke ${option.extension.toUpperCase()} (FFmpeg)...'
                : 'Menyimpan ke folder ${info.platform.folderName}...';
          } else if (single.totalBytes > 0) {
            statusLabel =
                '${formatBytes(single.downloadedBytes)} / ${formatBytes(single.totalBytes)}$speedLabel';
          } else if (single.downloadedBytes > 0) {
            statusLabel = 'Mengunduh ${formatBytes(single.downloadedBytes)}$speedLabel';
          } else {
            statusLabel = 'Mengunduh...';
          }
        }

        _updateItem(
          taskId,
          (item) {
            if (!item.isActive) return item;
            return item.copyWith(
              status: (downloadingCount == 0 && savingCount > 0)
                  ? DownloadStatus.saving
                  : DownloadStatus.downloading,
              progress: overallPct.clamp(0.0, 99.5),
              statusText: statusLabel,
              fileSize:
                  totalDownloadedBytes > 0 ? totalDownloadedBytes : item.fileSize,
              subFiles: List<SubFileTask>.unmodifiable(subTasks),
            );
          },
          throttled: !immediate,
        );
      }

      await Future.wait(
        List<Future<void>>.generate(totalFiles, (i) async {
          if (subTasks[i].status == DownloadStatus.completed) {
            return;
          }

          final targetUrl = urlsToDownload[i];
          final fileExt = option.isUgoira
              ? option.extension
              : _detectExtFromUrlOrDefault(targetUrl, option.extension);
          final fileName = subTasks[i].fileName;
          final partExt = option.isUgoira ? 'zip' : fileExt;
          final partPath = p.join(cacheDir.path, 'direct_${taskId}_$i.$partExt.part');

          await _directFilePool.run(() async {
            if (cancelToken.isCancelled || _isTaskStopped(taskId)) {
              subTasks[i] = subTasks[i].copyWith(
                status: _isTaskPaused(taskId)
                    ? DownloadStatus.paused
                    : DownloadStatus.cancelled,
                speedText: '',
              );
              return;
            }

            final isPixivAlbum = info.platform == MediaPlatform.pixiv;
            final savePrivate = (perFilePrivate != null &&
                    i < perFilePrivate.length &&
                    perFilePrivate[i] != null)
                ? perFilePrivate[i]!
                : defaultSavePrivate;
            savedPrivacyFlags[i] = savePrivate;
            final mime = _mimeForExtension(fileExt, option.kind);

            // Fast pre-download check: if exact file already exists, SKIP immediately!
            try {
              final existing = await _bridge.findExistingFile(
                fileName: fileName,
                mimeType: mime,
                platformFolder: info.platform.folderName,
                creatorFolder: info.author,
                albumFolder: isPixivAlbum ? info.title : null,
                checkPrivateVault: true,
              );
              if (existing != null) {
                skippedCount++;
                savedPrivacyFlags[i] = existing.isPrivate;
                firstSaved ??= existing;
                lastSaved = existing;
                subTasks[i] = subTasks[i].copyWith(
                  fileName: existing.fileName,
                  status: DownloadStatus.completed,
                  progress: 100,
                  downloadedBytes: existing.fileSize,
                  totalBytes: existing.fileSize,
                  speedText: 'Dilewati (sudah ada)',
                  savedPath: existing.savedPath,
                  contentUri: existing.contentUri,
                  mimeType: existing.mimeType,
                );
                syncParent(immediate: true);
                return;
              }
            } catch (_) {}

            subTasks[i] = subTasks[i].copyWith(
              status: DownloadStatus.downloading,
            );
            syncParent();

            int lastTickMs = DateTime.now().millisecondsSinceEpoch;
            int lastTickBytes = 0;

            Future<void> performResumableDownload() async {
              final partFile = File(partPath);
              int existingBytes = 0;
              if (await partFile.exists()) {
                existingBytes = await partFile.length();
              }
              lastTickBytes = existingBytes;

              final reqHeaders = <String, dynamic>{
                ...option.headers,
                if (existingBytes > 0) 'Range': 'bytes=$existingBytes-',
              };

              final response = await _dio.get<ResponseBody>(
                targetUrl,
                cancelToken: cancelToken,
                options: Options(
                  responseType: ResponseType.stream,
                  headers: reqHeaders,
                  followRedirects: true,
                  maxRedirects: 8,
                  validateStatus: (s) => s != null && s < 400,
                ),
              );

              final statusCode = response.statusCode ?? 200;
              final isPartialResume = statusCode == 206 && existingBytes > 0;
              int received = isPartialResume ? existingBytes : 0;

              final contentLength =
                  int.tryParse(response.headers.value('content-length') ?? '') ?? -1;
              final total = contentLength > 0
                  ? (isPartialResume ? existingBytes + contentLength : contentLength)
                  : -1;

              final sink = partFile.openWrite(
                mode: isPartialResume ? FileMode.append : FileMode.write,
              );
              try {
                final stream = response.data?.stream;
                if (stream == null) {
                  throw Exception('Stream kosong dari server.');
                }
                await for (final chunk in stream) {
                  if (cancelToken.isCancelled || _isTaskStopped(taskId)) {
                    throw DioException.requestCancelled(
                      requestOptions: response.requestOptions,
                      reason: _isTaskPaused(taskId)
                          ? 'PAUSED_BY_USER'
                          : 'Dibatalkan',
                    );
                  }
                  sink.add(chunk);
                  received += chunk.length;

                  final nowMs = DateTime.now().millisecondsSinceEpoch;
                  final elapsedMs = nowMs - lastTickMs;
                  final isDone = total > 0 && received >= total;
                  if (!isDone && elapsedMs < 220) continue;

                  if (elapsedMs > 0) {
                    final deltaBytes = received - lastTickBytes;
                    if (deltaBytes >= 0) {
                      fileSpeedBps[i] = (deltaBytes * 1000.0) / elapsedMs;
                    }
                    lastTickMs = nowMs;
                    lastTickBytes = received;
                  }

                  final pct = total > 0
                      ? ((received / total) * 100.0).clamp(0.0, 100.0)
                      : -1.0;
                  subTasks[i] = subTasks[i].copyWith(
                    status: DownloadStatus.downloading,
                    progress: pct,
                    downloadedBytes: received,
                    totalBytes: total > 0 ? total : subTasks[i].totalBytes,
                    speedText: fileSpeedBps[i] > 512
                        ? _formatSpeed(fileSpeedBps[i])
                        : '',
                  );
                  syncParent();
                }
                await sink.flush();
              } finally {
                await sink.close();
              }
            }

            bool keepPartOnExit = false;
            try {
              try {
                await performResumableDownload();
              } on DioException catch (firstErr) {
                if (CancelToken.isCancel(firstErr) ||
                    cancelToken.isCancelled ||
                    _isTaskStopped(taskId)) {
                  rethrow;
                }
                await Future<void>.delayed(const Duration(milliseconds: 650));
                if (cancelToken.isCancelled || _isTaskStopped(taskId)) {
                  throw DioException.requestCancelled(
                    requestOptions: firstErr.requestOptions,
                    reason: _isTaskPaused(taskId) ? 'PAUSED_BY_USER' : 'Dibatalkan',
                  );
                }
                lastTickMs = DateTime.now().millisecondsSinceEpoch;
                await performResumableDownload();
              }

              if (cancelToken.isCancelled || _isTaskStopped(taskId)) {
                keepPartOnExit = _isTaskPaused(taskId);
                subTasks[i] = subTasks[i].copyWith(
                  status: keepPartOnExit
                      ? DownloadStatus.paused
                      : DownloadStatus.cancelled,
                  speedText: '',
                );
                return;
              }

              fileSpeedBps[i] = 0;
              subTasks[i] = subTasks[i].copyWith(
                status: DownloadStatus.saving,
                progress: 99,
                speedText: '',
              );
              syncParent();

              final saved = option.isUgoira
                  ? await _ytDlpPool.run(
                      () => _bridge.convertUgoiraZip(
                        zipPath: partPath,
                        frames: option.ugoiraFrames
                            .map((f) => f.toJson())
                            .toList(growable: false),
                        outputFormat: option.extension,
                        fileName: fileName,
                        platformFolder: info.platform.folderName,
                        creatorFolder: info.author,
                        albumFolder: isPixivAlbum ? info.title : null,
                        isPrivate: savePrivate,
                      ),
                    )
                  : await _bridge.saveFileToDownloads(
                      sourcePath: partPath,
                      fileName: fileName,
                      mimeType: mime,
                      platformFolder: info.platform.folderName,
                      creatorFolder: info.author,
                      albumFolder: isPixivAlbum ? info.title : null,
                      isPrivate: savePrivate,
                    );
              if (saved.skipped) skippedCount++;
              savedPrivacyFlags[i] = saved.isPrivate;
              newlySavedResults.add(saved);

              firstSaved ??= saved;
              lastSaved = saved;

              subTasks[i] = subTasks[i].copyWith(
                fileName: saved.fileName,
                status: DownloadStatus.completed,
                progress: 100,
                downloadedBytes: saved.fileSize,
                totalBytes: saved.fileSize,
                speedText: saved.skipped ? 'Dilewati (sudah ada)' : '',
                savedPath: saved.savedPath,
                contentUri: saved.contentUri,
                mimeType: saved.mimeType,
              );
              syncParent(immediate: true);
            } on DioException catch (e) {
              fileSpeedBps[i] = 0;
              final paused = _isTaskPaused(taskId) ||
                  (e.error?.toString().contains('PAUSED_BY_USER') ?? false);
              if (paused) {
                keepPartOnExit = true;
                subTasks[i] = subTasks[i].copyWith(
                  status: DownloadStatus.paused,
                  speedText: '',
                );
              } else {
                final cancelled =
                    CancelToken.isCancel(e) || cancelToken.isCancelled;
                subTasks[i] = subTasks[i].copyWith(
                  status: cancelled
                      ? DownloadStatus.cancelled
                      : DownloadStatus.failed,
                  speedText: '',
                  errorMessage:
                      cancelled ? null : (e.message ?? 'Koneksi terputus'),
                );
              }
              syncParent(immediate: true);
            } catch (e) {
              fileSpeedBps[i] = 0;
              subTasks[i] = subTasks[i].copyWith(
                status: DownloadStatus.failed,
                speedText: '',
                errorMessage: e.toString().replaceFirst('Exception: ', ''),
              );
              syncParent(immediate: true);
            } finally {
              if (!keepPartOnExit) {
                final tempFile = File(partPath);
                if (await tempFile.exists()) {
                  await tempFile.delete().catchError((_) => tempFile);
                }
              }
            }
          });
        }),
      );

      // Finalize overall DownloadItem state
      if (_isTaskPaused(taskId)) {
        final pausedSubs = subTasks
            .map((s) => s.isActive
                ? s.copyWith(status: DownloadStatus.paused, speedText: '')
                : s)
            .toList(growable: false);
        final doneNow =
            pausedSubs.where((s) => s.status == DownloadStatus.completed).length;
        _updateItem(
          taskId,
          (item) => item.copyWith(
            status: DownloadStatus.paused,
            statusText: totalFiles > 1
                ? 'Dijeda ($doneNow/$totalFiles selesai)'
                : 'Dijeda (${item.progress.clamp(0, 100).toStringAsFixed(0)}%)',
            subFiles: pausedSubs,
          ),
        );
        _schedulePostDownloadSync(includeMediaRefresh: false);
        return;
      }

      if (cancelToken.isCancelled || _isTaskCancelled(taskId)) {
        final cancelledSubs = subTasks
            .map((s) => s.isActive
                ? s.copyWith(status: DownloadStatus.cancelled, speedText: '')
                : s)
            .toList(growable: false);
        _updateItem(
          taskId,
          (item) => item.copyWith(
            status: DownloadStatus.cancelled,
            statusText: 'Dibatalkan',
            subFiles: cancelledSubs,
          ),
        );
        _schedulePostDownloadSync(includeMediaRefresh: false);
        return;
      }

      final completedSubs =
          subTasks.where((s) => s.status == DownloadStatus.completed).toList();
      final failedSubs =
          subTasks.where((s) => s.status == DownloadStatus.failed).toList();
      final totalSavedBytes =
          completedSubs.fold<int>(0, (acc, s) => acc + s.downloadedBytes);
      final representative = firstSaved ?? lastSaved;

      if (completedSubs.isNotEmpty && representative != null) {
        final newlySavedCount = completedSubs.length - skippedCount;
        final String doneText;
        if (totalFiles == 1) {
          doneText = skippedCount > 0
              ? 'Dilewati — file sudah ada di ${representative.folderLabel}'
              : 'Tersimpan di ${representative.folderLabel}';
        } else if (failedSubs.isEmpty) {
          if (skippedCount == completedSubs.length) {
            doneText =
                'Semua ${completedSubs.length} file sudah ada (dilewati)';
          } else if (skippedCount > 0) {
            doneText =
                '$newlySavedCount file baru, $skippedCount sudah ada (dilewati)';
          } else {
            doneText =
                '${completedSubs.length} file tersimpan di ${representative.folderLabel}';
          }
        } else {
          doneText =
              '${completedSubs.length}/$totalFiles file selesai (${failedSubs.length} gagal)';
        }

        _updateItem(
          taskId,
          (item) => item.copyWith(
            status: DownloadStatus.completed,
            progress: 100,
            statusText: doneText,
            savedPath: representative.savedPath,
            contentUri: representative.contentUri,
            fileName: representative.fileName,
            fileSize: totalSavedBytes,
            mimeType: representative.mimeType,
            completedAt: DateTime.now(),
            subFiles: List<SubFileTask>.unmodifiable(subTasks),
            clearResumePayload: true,
          ),
          throttled: _activeDownloadCount > 1 && _items.length >= 60,
        );

        await markManyDownloaded([
          if (markAlbumKey) info.markerKey,
          ...extraMarkerKeys,
        ]);

        // Record ONLY the actually downloaded/kept files into the Curated Catalog!
        final resolvedMarkerKey = info.markerKey.isNotEmpty
            ? info.markerKey
            : (extraMarkerKeys.isNotEmpty
                ? extraMarkerKeys.first
                : canonicalMarkerKey(info.originalUrl));
        final resolvedIllustId = (pixivIllustId != null &&
                pixivIllustId.isNotEmpty)
            ? pixivIllustId
            : (resolvedMarkerKey.startsWith('pixiv:')
                ? resolvedMarkerKey.substring(6)
                : null);
        if (resolvedMarkerKey.isNotEmpty) {
          final keptList = <CuratedKeptFile>[];
          for (int i = 0; i < subTasks.length; i++) {
            final sub = subTasks[i];
            if (sub.status != DownloadStatus.completed) continue;
            final pIdx = (pageIndices != null && i < pageIndices.length)
                ? pageIndices[i]
                : i;
            final dUrl = (info.platform != MediaPlatform.pixiv &&
                    !option.isUgoira &&
                    i < urlsToDownload.length)
                ? urlsToDownload[i]
                : null;
            keptList.add(
              CuratedKeptFile(
                pageIndex: pIdx,
                fileName: sub.fileName,
                directUrl: dUrl,
                isPrivate: savedPrivacyFlags[i],
              ),
            );
          }
          if (keptList.isNotEmpty) {
            final resolvedAlbum = representative.albumFolder.trim().isNotEmpty
                ? representative.albumFolder.trim()
                : _sanitizeFolderSegmentLikeNative(info.title, '');
            _recordCuratedWork(
              markerKey: resolvedMarkerKey,
              sourceUrl: info.originalUrl,
              platformFolder: representative.platformFolder,
              creatorFolder: representative.creatorFolder,
              albumFolder: resolvedAlbum,
              title: info.title,
              pixivIllustId: resolvedIllustId,
              isUgoira: option.isUgoira,
              isAudioOnly: option.isAudio,
              totalPages: originalTotalPages ?? totalFiles,
              keptFiles: keptList,
              tags: info.tags,
            );
          }
        }

        final metaIllustId = (pixivIllustId != null && pixivIllustId.isNotEmpty)
            ? pixivIllustId
            : (info.markerKey.startsWith('pixiv:')
                ? info.markerKey.substring(6)
                : null);
        if (info.tags.isNotEmpty ||
            (metaIllustId != null && metaIllustId.isNotEmpty)) {
          final resolvedAlbum = representative.albumFolder.trim().isNotEmpty
              ? representative.albumFolder.trim()
              : _sanitizeFolderSegmentLikeNative(info.title, '');
          if (resolvedAlbum.isNotEmpty) {
            await saveAlbumMetadata(
              platformFolder: representative.platformFolder,
              creatorFolder: representative.creatorFolder,
              albumFolder: resolvedAlbum,
              pixivIllustId: metaIllustId,
              tags: info.tags,
            );
          }
        }
        if (newlySavedResults.isNotEmpty) {
          // Instant (<1ms) File-tab injection — newly downloaded media appears
          // immediately without waiting for a full FUSE/MediaStore rescan!
          _upsertManagedFilesInMemory(
            newlySavedResults
                .map(_managedFileFromSavedResult)
                .toList(growable: false),
          );
        }
        _schedulePostDownloadSync();
      } else {
        final firstErr = failedSubs.isNotEmpty
            ? (failedSubs.first.errorMessage ?? 'Gagal mengunduh file')
            : 'Gagal menyimpan file.';
        _updateItem(
          taskId,
          (item) => item.copyWith(
            status: DownloadStatus.failed,
            statusText: 'Unduhan gagal',
            errorMessage: firstErr,
            subFiles: List<SubFileTask>.unmodifiable(subTasks),
          ),
        );
        _schedulePostDownloadSync(includeMediaRefresh: false);
      }
    } catch (e) {
      if (_isTaskPaused(taskId)) return;
      _updateItem(
        taskId,
        (item) => item.copyWith(
          status: DownloadStatus.failed,
          statusText: 'Unduhan gagal',
          errorMessage: e.toString().replaceFirst('Exception: ', ''),
        ),
      );
      _schedulePostDownloadSync(includeMediaRefresh: false);
    } finally {
      _directCancelTokens.remove(taskId);
      _cancelledTaskIds.remove(taskId);
    }
  }

  String _detectExtFromUrlOrDefault(String url, String fallback) {
    final lower = url.toLowerCase();
    if (lower.contains('.mp4') ||
        lower.contains('video.twimg.com') ||
        lower.contains('/v/t50.') ||
        lower.contains('mime_type=video')) {
      return 'mp4';
    }
    if (lower.contains('.webm')) return 'webm';
    if (lower.contains('format=png') || lower.contains('.png')) return 'png';
    if (lower.contains('format=webp') || lower.contains('.webp')) return 'webp';
    if (lower.contains('format=gif') || lower.contains('.gif')) return 'gif';
    if (lower.contains('format=jpg') ||
        lower.contains('format=jpeg') ||
        lower.contains('.jpg') ||
        lower.contains('.jpeg')) {
      return 'jpg';
    }
    return fallback;
  }

  String _mimeForExtension(String ext, MediaKind kind) {
    switch (ext.toLowerCase()) {
      case 'mp4':
      case 'm4v':
        return 'video/mp4';
      case 'webm':
        return 'video/webm';
      case 'mkv':
        return 'video/x-matroska';
      case 'mp3':
        return 'audio/mpeg';
      case 'm4a':
        return 'audio/mp4';
      case 'jpg':
      case 'jpeg':
        return 'image/jpeg';
      case 'png':
        return 'image/png';
      case 'webp':
        return 'image/webp';
      case 'gif':
        return 'image/gif';
      default:
        return kind == MediaKind.audio
            ? 'audio/mpeg'
            : (kind == MediaKind.image ? 'image/jpeg' : 'video/mp4');
    }
  }

  String _formatSpeed(double bytesPerSecond) {
    if (bytesPerSecond >= 1024 * 1024) {
      return '${(bytesPerSecond / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    if (bytesPerSecond >= 1024) {
      return '${(bytesPerSecond / 1024).toStringAsFixed(0)} KB/s';
    }
    return '${bytesPerSecond.toStringAsFixed(0)} B/s';
  }

  void _handleNativeProgress(NativeProgressEvent event) {
    final idx = _itemIndexById[event.taskId];
    if (idx == null || idx < 0 || idx >= _items.length) return;
    final current = _items[idx];
    if (!current.isActive) return;

    final statusLine =
        _prettifyYtDlpLine(event.line, event.progress, event.etaSeconds);
    final speedMatch =
        RegExp(r'at\s+([0-9.]+[KMG]i?B/s)', caseSensitive: false)
            .firstMatch(event.line);
    final speedText = speedMatch?.group(1) ?? '';

    final nextProgress = event.progress >= 0
        ? event.progress.clamp(0.0, 100.0)
        : current.progress;
    final isMerging = event.line.toLowerCase().contains('[merger]') ||
        event.line.toLowerCase().contains('[extractaudio]');

    _updateItem(
      event.taskId,
      (item) {
        final updatedSubs = item.subFiles.isEmpty
            ? item.subFiles
            : [
                item.subFiles.first.copyWith(
                  status: isMerging
                      ? DownloadStatus.saving
                      : DownloadStatus.downloading,
                  progress: nextProgress,
                  speedText: speedText.isNotEmpty
                      ? speedText
                      : item.subFiles.first.speedText,
                ),
                ...item.subFiles.skip(1),
              ];
        return item.copyWith(
          status:
              isMerging ? DownloadStatus.saving : DownloadStatus.downloading,
          progress: nextProgress,
          etaSeconds: event.etaSeconds >= 0 ? event.etaSeconds : item.etaSeconds,
          statusText: statusLine,
          subFiles: updatedSubs,
        );
      },
      throttled: true,
    );
  }

  String _prettifyYtDlpLine(String rawLine, double progress, int etaSec) {
    if (rawLine.startsWith('Mencoba ') || rawLine.startsWith('Memperbarui ')) {
      return rawLine;
    }
    final lower = rawLine.toLowerCase();
    if (lower.contains('[merger]') || lower.contains('merging formats')) {
      return 'Menggabungkan video & audio (FFmpeg)...';
    }
    if (lower.contains('[extractaudio]') ||
        (lower.contains('destination:') && lower.contains('.mp3'))) {
      return 'Mengonversi audio (FFmpeg)...';
    }
    if (progress >= 0) {
      final pctText = '${progress.toStringAsFixed(0)}%';
      if (etaSec > 0) {
        return 'Mengunduh $pctText • Sisa ${_formatEta(etaSec)}';
      }
      return 'Mengunduh $pctText';
    }
    return 'Memproses media...';
  }

  String _formatEta(int seconds) {
    if (seconds < 60) return '${seconds}d';
    final m = seconds ~/ 60;
    final s = seconds % 60;
    return '${m}m ${s}d';
  }

  Future<bool> openDownloadedItem(DownloadItem item) async {
    return _bridge.openFile(
      filePath: item.savedPath,
      contentUri: item.contentUri,
      mimeType: item.mimeType,
    );
  }

  Future<bool> shareDownloadedItem(DownloadItem item) async {
    return _bridge.shareFile(
      filePath: item.savedPath,
      contentUri: item.contentUri,
      mimeType: item.mimeType,
      title: item.title,
    );
  }

  Future<bool> openSubFile(SubFileTask file) async {
    return _bridge.openFile(
      filePath: file.savedPath,
      contentUri: file.contentUri,
      mimeType: file.mimeType,
    );
  }

  Future<bool> shareSubFile(SubFileTask file, {required String title}) async {
    return _bridge.shareFile(
      filePath: file.savedPath,
      contentUri: file.contentUri,
      mimeType: file.mimeType,
      title: title,
    );
  }

  Future<bool> setManagedFileAsWallpaper(
    ManagedFile file, {
    String target = 'home',
    Rect? cropRect,
  }) async {
    return _bridge.setWallpaper(
      filePath: file.savedPath,
      contentUri: file.contentUri,
      target: target,
      cropLeft: cropRect?.left,
      cropTop: cropRect?.top,
      cropWidth: cropRect?.width,
      cropHeight: cropRect?.height,
    );
  }

  Future<bool> openManagedFile(ManagedFile file) async {
    return _bridge.openFile(
      filePath: file.savedPath,
      contentUri: file.contentUri,
      mimeType: file.mimeType,
    );
  }

  Future<bool> shareManagedFile(ManagedFile file) async {
    return _bridge.shareFile(
      filePath: file.savedPath,
      contentUri: file.contentUri,
      mimeType: file.mimeType,
      title: file.fileName,
    );
  }

  Future<bool> shareMultipleManagedFiles(List<ManagedFile> files) async {
    if (files.isEmpty) return false;
    if (files.length == 1) {
      return shareManagedFile(files.first);
    }
    return _bridge.shareMultipleFiles(files);
  }

  // ===========================================================================
  // CURATED KEEP-ONLY CATALOG ("KATALOG KURASI" — RECORD ONLY KEPT PHOTOS)
  // ===========================================================================
  void _rebuildCuratedAlbumIndex() {
    _curatedKeysByAlbum.clear();
    _curatedCatalog.forEach((markerKey, rec) {
      if (rec.keptFiles.isEmpty) return;
      _curatedKeysByAlbum
          .putIfAbsent(rec.albumLookupKey, () => <String>{})
          .add(markerKey);
    });
  }

  List<CuratedKeptFile> _mergeKeptFiles(
    List<CuratedKeptFile> existing,
    List<CuratedKeptFile> incoming,
  ) {
    final byName = <String, CuratedKeptFile>{};
    for (final f in existing) {
      if (f.fileName.trim().isEmpty) continue;
      byName[f.normalizedFileName] = f;
    }
    for (final f in incoming) {
      if (f.fileName.trim().isEmpty) continue;
      final prev = byName[f.normalizedFileName];
      byName[f.normalizedFileName] = prev == null
          ? f
          : f.copyWith(
              directUrl: (f.directUrl != null && f.directUrl!.isNotEmpty)
                  ? f.directUrl
                  : prev.directUrl,
              isPrivate: f.isPrivate ?? prev.isPrivate,
            );
    }
    final merged = byName.values.toList(growable: false)
      ..sort((a, b) {
        final cmp = a.pageIndex.compareTo(b.pageIndex);
        if (cmp != 0) return cmp;
        return naturalCompareFileNames(a.fileName, b.fileName);
      });
    return List<CuratedKeptFile>.unmodifiable(merged);
  }

  void _putCuratedRecord(CuratedWorkRecord record) {
    if (record.markerKey.isEmpty) return;
    if (record.keptFiles.isEmpty) {
      _removeCuratedRecord(record.markerKey);
      return;
    }
    final prev = _curatedCatalog[record.markerKey];
    if (prev != null && prev.albumLookupKey != record.albumLookupKey) {
      _curatedKeysByAlbum[prev.albumLookupKey]?.remove(record.markerKey);
    }
    _curatedCatalog[record.markerKey] = record;
    _curatedKeysByAlbum
        .putIfAbsent(record.albumLookupKey, () => <String>{})
        .add(record.markerKey);
    _curatedCatalogRevision++;
  }

  void _removeCuratedRecord(String markerKey) {
    final removed = _curatedCatalog.remove(markerKey);
    if (removed == null) return;
    final bucket = _curatedKeysByAlbum[removed.albumLookupKey];
    if (bucket != null) {
      bucket.remove(markerKey);
      if (bucket.isEmpty) {
        _curatedKeysByAlbum.remove(removed.albumLookupKey);
      }
    }
    _curatedCatalogRevision++;
  }

  void _recordCuratedWork({
    required String markerKey,
    required String sourceUrl,
    required String platformFolder,
    required String creatorFolder,
    required String albumFolder,
    required String title,
    String? pixivIllustId,
    bool isUgoira = false,
    bool isAudioOnly = false,
    int totalPages = 1,
    required List<CuratedKeptFile> keptFiles,
    List<String> tags = const [],
  }) {
    final cleanKey = markerKey.trim();
    if (cleanKey.isEmpty || keptFiles.isEmpty) return;
    final existing = _curatedCatalog[cleanKey];
    final mergedFiles = existing != null
        ? _mergeKeptFiles(existing.keptFiles, keptFiles)
        : _mergeKeptFiles(const [], keptFiles);
    final resolvedTotal = existing != null && existing.totalPages > totalPages
        ? existing.totalPages
        : (totalPages < mergedFiles.length ? mergedFiles.length : totalPages);
    final resolvedTags = tags.isNotEmpty
        ? List<String>.unmodifiable(tags)
        : (existing?.tags ?? const <String>[]);
    final resolvedAlbum = albumFolder.trim().isNotEmpty
        ? albumFolder.trim()
        : (existing?.albumFolder ?? _sanitizeFolderSegmentLikeNative(title, ''));

    _putCuratedRecord(
      CuratedWorkRecord(
        markerKey: cleanKey,
        sourceUrl: sourceUrl.trim().isNotEmpty
            ? sourceUrl.trim()
            : (existing?.sourceUrl ?? ''),
        platformFolder: platformFolder.trim().isNotEmpty
            ? platformFolder.trim()
            : (existing?.platformFolder ?? 'Pixiv'),
        creatorFolder: creatorFolder.trim().isNotEmpty
            ? creatorFolder.trim()
            : (existing?.creatorFolder ?? 'Umum'),
        albumFolder: resolvedAlbum,
        title: title.trim().isNotEmpty
            ? title.trim()
            : (existing?.title ?? resolvedAlbum),
        pixivIllustId: (pixivIllustId != null && pixivIllustId.isNotEmpty)
            ? pixivIllustId
            : existing?.pixivIllustId,
        isUgoira: isUgoira || (existing?.isUgoira ?? false),
        isAudioOnly: isAudioOnly || (existing?.isAudioOnly ?? false),
        totalPages: resolvedTotal,
        keptFiles: mergedFiles,
        tags: resolvedTags,
        updatedAt: DateTime.now(),
      ),
    );
    _scheduleCuratedFlush();
  }

  /// Captures matching curated entries BEFORE files are pruned on move-to-trash,
  /// enabling instant 0ms Undo / Trash restore back into the Curated Catalog.
  Map<String, (CuratedWorkRecord, CuratedKeptFile)>
      _captureCuratedSnapshotsBeforeDelete(List<ManagedFile> files) {
    final snapshots = <String, (CuratedWorkRecord, CuratedKeptFile)>{};
    if (_curatedCatalog.isEmpty || files.isEmpty) return snapshots;
    for (final file in files) {
      final candidateKeys = _curatedKeysByAlbum[file.albumLookupKey];
      if (candidateKeys == null || candidateKeys.isEmpty) continue;
      final targetName = file.fileName.trim().toLowerCase();
      for (final mk in candidateKeys) {
        final rec = _curatedCatalog[mk];
        if (rec == null) continue;
        for (final kf in rec.keptFiles) {
          if (kf.normalizedFileName == targetName) {
            snapshots[file.uniqueKey] = (rec, kf);
            break;
          }
        }
        if (snapshots.containsKey(file.uniqueKey)) break;
      }
    }
    return snapshots;
  }

  /// O(1)-indexed pruning whenever the user deletes or trashes photos/albums:
  /// - Removes ONLY the deleted filenames from the matching [CuratedWorkRecord].
  /// - If 0 kept files remain in that work, deletes the entire [CuratedWorkRecord]
  ///   while keeping its `markerKey` inside `_downloadedMarkers` (so it remains
  ///   excluded & marked finished forever and will NEVER be re-downloaded!).
  void _pruneCuratedForDeletedFiles(Iterable<ManagedFile> files) {
    if (_curatedCatalog.isEmpty) return;
    var changed = false;
    for (final file in files) {
      final candidateKeys = _curatedKeysByAlbum[file.albumLookupKey];
      if (candidateKeys == null || candidateKeys.isEmpty) continue;
      final targetName = file.fileName.trim().toLowerCase();
      for (final mk in candidateKeys.toList(growable: false)) {
        final rec = _curatedCatalog[mk];
        if (rec == null) continue;
        final remaining = rec.keptFiles
            .where((kf) => kf.normalizedFileName != targetName)
            .toList(growable: false);
        if (remaining.length == rec.keptFiles.length) continue;
        changed = true;
        if (remaining.isEmpty) {
          _removeCuratedRecord(mk);
        } else {
          _putCuratedRecord(
            rec.copyWith(
              keptFiles: List<CuratedKeptFile>.unmodifiable(remaining),
              updatedAt: DateTime.now(),
            ),
          );
        }
      }
    }
    if (changed) {
      _scheduleCuratedFlush(fast: true);
    }
  }

  /// Explicitly removes a work from the Curated Keep-Only Catalog while keeping
  /// its [markerKey] marked as finished/excluded in `downloadedMarkers`.
  Future<void> removeCuratedWork(String markerKey) async {
    if (!_curatedCatalog.containsKey(markerKey)) return;
    _removeCuratedRecord(markerKey);
    if (!_downloadedMarkers.contains(markerKey)) {
      _downloadedMarkers = {..._downloadedMarkers, markerKey};
      _scheduleMarkersFlush();
    }
    _notifyImmediate();
    _scheduleCuratedFlush(fast: true);
  }

  /// Explicitly adds or updates a curated work record (useful for tests & imports).
  Future<void> upsertCuratedWork(CuratedWorkRecord record) async {
    if (record.markerKey.isEmpty || record.keptFiles.isEmpty) return;
    _putCuratedRecord(record);
    if (!_downloadedMarkers.contains(record.markerKey)) {
      _downloadedMarkers = {..._downloadedMarkers, record.markerKey};
      _scheduleMarkersFlush();
    }
    _notifyImmediate();
    _scheduleCuratedFlush(fast: true);
  }

  Set<String> _buildDeviceFileSignatureSet() {
    final sigs = <String>{};
    for (final f in _managedFiles) {
      final lowerName = f.fileName.trim().toLowerCase();
      sigs.add('${f.albumLookupKey}|$lowerName');
      sigs.add(
        '${f.platformFolder.trim().toLowerCase()}|${f.creatorFolder.trim().toLowerCase()}|$lowerName',
      );
    }
    return sigs;
  }

  bool _isCuratedFilePresent(
    CuratedWorkRecord work,
    CuratedKeptFile file,
    Set<String> deviceSigs,
  ) {
    final lowerName = file.normalizedFileName;
    if (deviceSigs.contains('${work.albumLookupKey}|$lowerName')) return true;
    final flatKey =
        '${work.platformFolder.trim().toLowerCase()}|${work.creatorFolder.trim().toLowerCase()}|$lowerName';
    return deviceSigs.contains(flatKey);
  }

  List<CuratedKeptFile> getMissingFilesForCuratedWork(
    CuratedWorkRecord work, {
    Set<String>? existingFileKeys,
  }) {
    final sigs = existingFileKeys ?? _buildDeviceFileSignatureSet();
    final missing = <CuratedKeptFile>[];
    for (final kf in work.keptFiles) {
      if (!_isCuratedFilePresent(work, kf, sigs)) {
        missing.add(kf);
      }
    }
    return missing;
  }

  CuratedCatalogStatus computeCuratedCatalogStatus() {
    final sigs = _buildDeviceFileSignatureSet();
    var keptFilesTotal = 0;
    var presentTotal = 0;
    var missingFilesTotal = 0;
    var missingWorksTotal = 0;

    for (final work in _curatedCatalog.values) {
      keptFilesTotal += work.keptFiles.length;
      var workMissing = 0;
      for (final kf in work.keptFiles) {
        if (_isCuratedFilePresent(work, kf, sigs)) {
          presentTotal++;
        } else {
          missingFilesTotal++;
          workMissing++;
        }
      }
      if (workMissing > 0) missingWorksTotal++;
    }

    var excludedCount = 0;
    for (final m in _downloadedMarkers) {
      if (!_curatedCatalog.containsKey(m)) {
        excludedCount++;
      }
    }

    return CuratedCatalogStatus(
      keptWorksCount: _curatedCatalog.length,
      keptFilesCount: keptFilesTotal,
      presentOnDeviceCount: presentTotal,
      missingOnDeviceCount: missingFilesTotal,
      missingWorksCount: missingWorksTotal,
      excludedMarkersCount: excludedCount,
    );
  }

  List<(CuratedWorkRecord, int)> getCuratedWorksWithMissingCounts({
    String? platformFolder,
    String? creatorFolder,
    bool onlyMissing = false,
  }) {
    final sigs = _buildDeviceFileSignatureSet();
    final pFilter = platformFolder?.trim().toLowerCase();
    final cFilter = creatorFolder?.trim().toLowerCase();
    final out = <(CuratedWorkRecord, int)>[];

    for (final work in _curatedCatalog.values) {
      if (pFilter != null &&
          pFilter.isNotEmpty &&
          work.platformFolder.trim().toLowerCase() != pFilter) {
        continue;
      }
      if (cFilter != null &&
          cFilter.isNotEmpty &&
          work.creatorFolder.trim().toLowerCase() != cFilter) {
        continue;
      }
      final missing = getMissingFilesForCuratedWork(
        work,
        existingFileKeys: sigs,
      ).length;
      if (onlyMissing && missing == 0) continue;
      out.add((work, missing));
    }

    out.sort((a, b) {
      final missCmp = b.$2.compareTo(a.$2);
      if (missCmp != 0) return missCmp;
      return b.$1.updatedAt.compareTo(a.$1.updatedAt);
    });
    return out;
  }

  int _inferPageIndexFromFileName(
    String fileName,
    String albumName,
    DownloadItem? historyItem,
  ) {
    final lowerName = fileName.trim().toLowerCase();
    if (historyItem != null && historyItem.subFiles.isNotEmpty) {
      for (int i = 0; i < historyItem.subFiles.length; i++) {
        if (historyItem.subFiles[i].fileName.trim().toLowerCase() ==
            lowerName) {
          return i;
        }
      }
    }

    final dot = fileName.lastIndexOf('.');
    final stem = (dot > 0 ? fileName.substring(0, dot) : fileName).trim();
    final cleanAlbum = albumName.trim();
    if (cleanAlbum.isNotEmpty &&
        stem.toLowerCase() == cleanAlbum.toLowerCase()) {
      return 0;
    }
    if (cleanAlbum.isNotEmpty &&
        stem.toLowerCase().startsWith('${cleanAlbum.toLowerCase()}_')) {
      final tail = stem.substring(cleanAlbum.length + 1);
      final parsed = int.tryParse(tail);
      if (parsed != null && parsed >= 1) return parsed - 1;
    }
    final m = RegExp(r'(?:_p?|_hal|_page)(\d+)$', caseSensitive: false)
        .firstMatch(stem);
    if (m != null) {
      final parsed = int.tryParse(m.group(1)!);
      if (parsed != null && parsed >= 1 && parsed <= 1000) {
        return parsed - 1;
      }
    }
    return 0;
  }

  /// Reconciles the Curated Catalog against actual files currently on the device:
  /// 1) If device has files (>0), prunes entries deleted externally (e.g. File Manager).
  ///    Safety guard: if device has 0 files (wiped/new phone), skips pruning so the
  ///    user's catalog stays intact for 1-tap selective restore!
  /// 2) Backfills existing kept files on the device using `albumMetadata` (Pixiv
  ///    illust IDs & tags) and `history` items so pre-existing curated libraries are
  ///    captured immediately!
  Future<CuratedSyncResult> syncCuratedCatalogWithDeviceFiles({
    bool refreshFirst = false,
  }) async {
    if (refreshFirst) {
      await refreshManagedFiles(force: true);
    }

    var prunedFiles = 0;
    var addedFiles = 0;
    final deviceEmpty = _managedFiles.isEmpty;

    // 1. Prune entries missing from disk (ONLY when device isn't completely empty!)
    if (!deviceEmpty && _curatedCatalog.isNotEmpty) {
      final sigs = _buildDeviceFileSignatureSet();
      for (final entry in _curatedCatalog.entries.toList(growable: false)) {
        final work = entry.value;
        final surviving = work.keptFiles
            .where((kf) => _isCuratedFilePresent(work, kf, sigs))
            .toList(growable: false);
        final diff = work.keptFiles.length - surviving.length;
        if (diff > 0) {
          prunedFiles += diff;
          if (surviving.isEmpty) {
            _removeCuratedRecord(entry.key);
          } else {
            _putCuratedRecord(
              work.copyWith(
                keptFiles: List<CuratedKeptFile>.unmodifiable(surviving),
                updatedAt: DateTime.now(),
              ),
            );
          }
        }
      }
    }

    // 2. Backfill existing kept files on disk into Curated Catalog
    if (!deviceEmpty) {
      final historyByAlbumKey = <String, DownloadItem>{};
      final historyByFileName = <String, DownloadItem>{};
      for (final item in _items) {
        if (item.status != DownloadStatus.completed) continue;
        final plat = _sanitizeFolderSegmentLikeNative(
          item.platform.folderName,
          'Lainnya',
        );
        final creator = _sanitizeFolderSegmentLikeNative(item.author, 'Umum');
        final album = _sanitizeFolderSegmentLikeNative(item.title, '');
        if (album.isNotEmpty) {
          final ak = AlbumMetadata.buildLookupKey(plat, creator, album);
          historyByAlbumKey.putIfAbsent(ak, () => item);
        }
        for (final sub in item.subFiles) {
          final fn = sub.fileName.trim().toLowerCase();
          if (fn.isNotEmpty) {
            historyByFileName.putIfAbsent(
              '${plat.toLowerCase()}|${creator.toLowerCase()}|$fn',
              () => item,
            );
          }
        }
      }

      final byAlbum = <String, List<ManagedFile>>{};
      for (final f in _managedFiles) {
        byAlbum.putIfAbsent(f.albumLookupKey, () => []).add(f);
      }

      final newMarkers = <String>{};
      for (final entry in byAlbum.entries) {
        final albumKey = entry.key;
        final files = entry.value;
        if (files.isEmpty) continue;
        final sample = files.first;
        final albumName = sample.effectiveAlbumName;

        // Check if already tracked in curated catalog
        final existingMarkerKeys = _curatedKeysByAlbum[albumKey];
        if (existingMarkerKeys != null && existingMarkerKeys.isNotEmpty) {
          final mk = existingMarkerKeys.first;
          final existingRec = _curatedCatalog[mk];
          if (existingRec != null) {
            final existingByName = <String, CuratedKeptFile>{
              for (final e in existingRec.keptFiles) e.normalizedFileName: e,
            };
            final matchedHistory = historyByAlbumKey[albumKey];
            final updates = <CuratedKeptFile>[];
            for (final f in files) {
              final norm = f.fileName.trim().toLowerCase();
              final prevKf = existingByName[norm];
              if (prevKf == null) {
                addedFiles++;
                updates.add(
                  CuratedKeptFile(
                    pageIndex: _inferPageIndexFromFileName(
                      f.fileName,
                      albumName,
                      matchedHistory,
                    ),
                    fileName: f.fileName,
                    isPrivate: f.isPrivate,
                  ),
                );
              } else if (prevKf.isPrivate != f.isPrivate) {
                updates.add(prevKf.copyWith(isPrivate: f.isPrivate));
              }
            }
            final meta = _albumMetadata[albumKey];
            final updatedTags = (meta != null && meta.tags.isNotEmpty)
                ? meta.tags
                : existingRec.tags;
            if (updates.isNotEmpty || updatedTags.length != existingRec.tags.length) {
              _putCuratedRecord(
                existingRec.copyWith(
                  keptFiles: _mergeKeptFiles(existingRec.keptFiles, updates),
                  tags: updatedTags,
                  updatedAt: DateTime.now(),
                ),
              );
            }
          }
          continue;
        }

        // Resolve canonical source identity from AlbumMetadata and/or DownloadItem history
        final meta = _albumMetadata[albumKey];
        var matchedHistory = historyByAlbumKey[albumKey];
        if (matchedHistory == null) {
          for (final f in files) {
            final fk =
                '${f.platformFolder.trim().toLowerCase()}|${f.creatorFolder.trim().toLowerCase()}|${f.fileName.trim().toLowerCase()}';
            matchedHistory = historyByFileName[fk];
            if (matchedHistory != null) break;
          }
        }

        String? pixivId = meta?.pixivIllustId;
        if ((pixivId == null || pixivId.isEmpty) &&
            matchedHistory != null &&
            matchedHistory.markerKey.startsWith('pixiv:')) {
          pixivId = matchedHistory.markerKey.substring(6);
        }

        final markerKey = (pixivId != null && pixivId.isNotEmpty)
            ? 'pixiv:$pixivId'
            : (matchedHistory?.markerKey.isNotEmpty == true
                ? matchedHistory!.markerKey
                : (matchedHistory?.sourceUrl.isNotEmpty == true
                    ? canonicalMarkerKey(matchedHistory!.sourceUrl)
                    : ''));
        if (markerKey.isEmpty) continue;

        final sourceUrl = (pixivId != null && pixivId.isNotEmpty)
            ? 'https://www.pixiv.net/artworks/$pixivId'
            : (matchedHistory?.sourceUrl ?? '');
        if (sourceUrl.isEmpty) continue;

        final isUgoira = (pixivId != null && pixivId.isNotEmpty) &&
            files.any((f) => f.mediaKind == MediaKind.video);
        final isAudio = files.every((f) => f.mediaKind == MediaKind.audio);

        final keptFiles = files
            .map(
              (f) => CuratedKeptFile(
                pageIndex: _inferPageIndexFromFileName(
                  f.fileName,
                  albumName,
                  matchedHistory,
                ),
                fileName: f.fileName,
                isPrivate: f.isPrivate,
              ),
            )
            .toList(growable: false);

        final maxIdx = keptFiles.fold<int>(
          0,
          (acc, f) => f.pageIndex > acc ? f.pageIndex : acc,
        );
        final totalPages = matchedHistory != null &&
                matchedHistory.subFiles.length > maxIdx + 1
            ? matchedHistory.subFiles.length
            : (maxIdx + 1);

        addedFiles += keptFiles.length;
        newMarkers.add(markerKey);
        _putCuratedRecord(
          CuratedWorkRecord(
            markerKey: markerKey,
            sourceUrl: sourceUrl,
            platformFolder: sample.platformFolder,
            creatorFolder: sample.creatorFolder,
            albumFolder: sample.albumFolder.isNotEmpty
                ? sample.albumFolder
                : albumName,
            title: matchedHistory?.title.isNotEmpty == true
                ? matchedHistory!.title
                : albumName,
            pixivIllustId: pixivId,
            isUgoira: isUgoira,
            isAudioOnly: isAudio,
            totalPages: totalPages,
            keptFiles: _mergeKeptFiles(const [], keptFiles),
            tags: meta?.tags ?? const <String>[],
            updatedAt: DateTime.now(),
          ),
        );
      }
      if (newMarkers.isNotEmpty) {
        _downloadedMarkers = {..._downloadedMarkers, ...newMarkers};
      }
    }

    _notifyImmediate();
    await Future.wait([
      _storage.saveCuratedCatalog(_curatedCatalog).catchError((_) {}),
      _storage.saveDownloadedMarkers(_downloadedMarkers).catchError((_) {}),
    ]);

    return CuratedSyncResult(
      addedFiles: addedFiles,
      prunedFiles: prunedFiles,
      totalKeptWorks: _curatedCatalog.length,
      totalKeptFiles: curatedKeptFilesCount,
      skippedPruneBecauseDeviceEmpty: deviceEmpty,
    );
  }

  /// Smart Selective Re-Download:
  /// Downloads **ONLY** missing kept files/pages recorded in the Curated Catalog
  /// (with exact original page indices & filenames!). Deleted and skipped works
  /// are NOT in `_curatedCatalog` and stay excluded/finished in `_downloadedMarkers`.
  /// Returns the number of missing **files** queued for restoration.
  Future<int> restoreMissingCuratedWorks({
    String? platformFolder,
    String? creatorFolder,
    String? singleMarkerKey,
  }) async {
    if (_curatedCatalog.isEmpty) return 0;
    if (_permissionChecked &&
        !_permissionStatus.granted &&
        _permissionStatus.sdkInt <= 28) {
      await requestStoragePermissions();
    }

    final sigs = _buildDeviceFileSignatureSet();
    final pFilter = platformFolder?.trim().toLowerCase();
    final cFilter = creatorFolder?.trim().toLowerCase();

    final toRestore = <(CuratedWorkRecord, List<CuratedKeptFile>)>[];
    for (final work in _curatedCatalog.values) {
      if (singleMarkerKey != null && work.markerKey != singleMarkerKey) {
        continue;
      }
      if (pFilter != null &&
          pFilter.isNotEmpty &&
          work.platformFolder.trim().toLowerCase() != pFilter) {
        continue;
      }
      if (cFilter != null &&
          cFilter.isNotEmpty &&
          work.creatorFolder.trim().toLowerCase() != cFilter) {
        continue;
      }
      final missing = getMissingFilesForCuratedWork(
        work,
        existingFileKeys: sigs,
      );
      if (missing.isEmpty) continue;
      toRestore.add((work, missing));
    }

    if (toRestore.isEmpty) return 0;

    final pixivQueue = <(String, CuratedWorkRecord, List<CuratedKeptFile>)>[];
    final directQueue = <(String, CuratedWorkRecord, List<CuratedKeptFile>)>[];
    final ytDlpQueue = <(String, CuratedWorkRecord, List<CuratedKeptFile>)>[];
    final newItems = <DownloadItem>[];
    var totalFilesQueued = 0;

    for (final (work, missing) in toRestore) {
      final taskId = _nextTaskId('cur');
      final platform = MediaPlatformMeta.fromKey(work.platformFolder);
      final illustId = (work.pixivIllustId != null &&
              work.pixivIllustId!.isNotEmpty)
          ? work.pixivIllustId
          : (work.markerKey.startsWith('pixiv:')
              ? work.markerKey.substring(6)
              : null);
      final hasAllDirectUrls = missing.every(
        (f) => f.directUrl != null && f.directUrl!.startsWith('http'),
      );

      final firstExt = _detectExtFromUrlOrDefault(
        missing.first.fileName,
        work.isUgoira ? 'mp4' : (work.isAudioOnly ? 'mp3' : 'jpg'),
      );
      final kind = work.isAudioOnly
          ? MediaKind.audio
          : (work.isUgoira || firstExt == 'mp4' || firstExt == 'webm'
              ? MediaKind.video
              : MediaKind.image);

      final subTasks = List<SubFileTask>.generate(
        missing.length,
        (i) => SubFileTask(
          id: '${taskId}_$i',
          fileName: missing[i].fileName,
          status: DownloadStatus.queued,
        ),
        growable: false,
      );

      final isPixivWork = illustId != null && illustId.isNotEmpty;
      final isMultiPageNonPixiv = !isPixivWork &&
          work.sourceUrl.startsWith('http') &&
          (hasAllDirectUrls ||
              work.totalPages > 1 ||
              kind == MediaKind.image);
      final resumePayload = <String, dynamic>{
        'engine': (isPixivWork || isMultiPageNonPixiv)
            ? DownloadEngine.directHttp.name
            : DownloadEngine.ytDlp.name,
        if (isPixivWork) 'pixivIllustId': illustId,
        if (work.isUgoira) 'isPixivUgoira': true,
        if (hasAllDirectUrls) 'directUrl': missing.first.directUrl,
        if (hasAllDirectUrls)
          'galleryUrls':
              missing.map((f) => f.directUrl!).toList(growable: false),
        'pageIndices': missing.map((f) => f.pageIndex).toList(growable: false),
        'explicitFileNames':
            missing.map((f) => f.fileName).toList(growable: false),
        'originalTotalPages': work.totalPages,
        'onlyKeptFiles':
            missing.map((f) => f.toJson()).toList(growable: false),
        'audioOnly': work.isAudioOnly,
        'extension': firstExt,
        'mediaKind': kind.name,
        'extraMarkerKeys': [work.markerKey],
        if (work.tags.isNotEmpty) 'tags': work.tags,
        'markAlbumKey': true,
      };

      newItems.add(
        DownloadItem(
          id: taskId,
          sourceUrl: work.sourceUrl.isNotEmpty
              ? work.sourceUrl
              : (isPixivWork ? 'https://www.pixiv.net/artworks/$illustId' : ''),
          markerKey: work.markerKey,
          platform: platform,
          title: work.albumFolder.isNotEmpty ? work.albumFolder : work.title,
          author: work.creatorFolder,
          formatLabel: missing.length > 1
              ? 'Pulihkan ${missing.length} Media Terpilih'
              : 'Pulihkan Kurasi',
          extension: firstExt,
          mediaKind: kind,
          status: DownloadStatus.queued,
          progress: 0,
          statusText: 'Memulihkan ${missing.length} file pilihan...',
          createdAt: DateTime.now(),
          subFiles: subTasks,
          resumePayload: resumePayload,
        ),
      );
      totalFilesQueued += missing.length;

      if (isPixivWork) {
        pixivQueue.add((taskId, work, missing));
      } else if (isMultiPageNonPixiv) {
        directQueue.add((taskId, work, missing));
      } else if (work.sourceUrl.startsWith('http')) {
        ytDlpQueue.add((taskId, work, missing));
      }
    }

    if (newItems.isEmpty) return 0;
    _setItems([...newItems.reversed, ..._items]);
    _notifyImmediate();

    if (pixivQueue.isNotEmpty) {
      unawaited(_processCuratedPixivRestorePool(pixivQueue));
    }
    if (directQueue.isNotEmpty) {
      unawaited(_processCuratedDirectRestorePool(directQueue));
    }
    if (ytDlpQueue.isNotEmpty) {
      unawaited(_processCuratedYtDlpRestoreQueue(ytDlpQueue));
    }
    return totalFilesQueued;
  }

  Future<void> _processCuratedPixivRestorePool(
    List<(String, CuratedWorkRecord, List<CuratedKeptFile>)> queue,
  ) async {
    final pixivCookie = await _resolvePixivCookieHeader();
    int cursor = 0;
    final workerCount = queue.length < AppSettings.maxConcurrentAlbumsLimit
        ? queue.length
        : AppSettings.maxConcurrentAlbumsLimit;

    Future<void> worker() async {
      while (true) {
        if (_isDisposed || cursor >= queue.length) return;
        final done = await _albumTaskPool.run(() async {
          if (_isDisposed || cursor >= queue.length) return true;
          final (taskId, work, missing) = queue[cursor++];
          if (_isTaskStopped(taskId)) return false;

          final illustId = (work.pixivIllustId != null &&
                  work.pixivIllustId!.isNotEmpty)
              ? work.pixivIllustId!
              : work.markerKey.substring(6);
          final info = MediaInfo(
            originalUrl: work.sourceUrl.isNotEmpty
                ? work.sourceUrl
                : 'https://www.pixiv.net/artworks/$illustId',
            platform: MediaPlatform.pixiv,
            title: work.albumFolder.isNotEmpty ? work.albumFolder : work.title,
            author: work.creatorFolder,
            extractorLabel: 'Curated Restore',
            options: const [],
            tags: work.tags,
          );
          await _executePixivArtworkTask(
            taskId: taskId,
            illustId: illustId,
            info: info,
            headers: const {'Referer': 'https://www.pixiv.net/'},
            pixivCookie: pixivCookie,
            isUgoiraHint: work.isUgoira,
            extraMarkerKeys: [work.markerKey],
            acquireAlbumSlot: false,
            onlyKeptFiles: missing,
            originalTotalPages: work.totalPages,
          );
          await _applyRateLimitDelay(taskId);
          return false;
        });
        if (done) return;
      }
    }

    await Future.wait(List.generate(workerCount, (_) => worker()));
  }

  /// Platforms whose signed CDN image/video URLs expire quickly, so cross-device
  /// restore re-extracts fresh URLs from `work.sourceUrl` and filters ONLY the
  /// exact kept `pageIndices`!
  bool _hasExpiringCdnUrls(MediaPlatform platform) {
    return platform == MediaPlatform.instagram ||
        platform == MediaPlatform.tiktok ||
        platform == MediaPlatform.douyin ||
        platform == MediaPlatform.facebook;
  }

  Future<void> _processCuratedDirectRestorePool(
    List<(String, CuratedWorkRecord, List<CuratedKeptFile>)> queue,
  ) async {
    int cursor = 0;
    final workerCount = queue.length < AppSettings.maxConcurrentAlbumsLimit
        ? queue.length
        : AppSettings.maxConcurrentAlbumsLimit;

    Future<void> worker() async {
      while (true) {
        if (_isDisposed || cursor >= queue.length) return;
        final done = await _albumTaskPool.run(() async {
          if (_isDisposed || cursor >= queue.length) return true;
          final (taskId, work, missing) = queue[cursor++];
          if (_isTaskStopped(taskId)) return false;

          final platform = MediaPlatformMeta.fromKey(work.platformFolder);
          final hasAllDirect = missing.every(
            (f) => f.directUrl != null && f.directUrl!.startsWith('http'),
          );

          List<String>? resolvedUrls;
          Map<String, String> resolvedHeaders = const {};
          MediaFormatOption? ytDlpFallbackOpt;

          // Re-extract fresh URLs from sourceUrl when CDN URLs expire (IG/TikTok/Douyin/FB)
          // or when directUrl wasn't saved, while strictly selecting ONLY the kept pageIndices!
          if ((!hasAllDirect || _hasExpiringCdnUrls(platform)) &&
              work.sourceUrl.startsWith('http')) {
            try {
              _updateItem(
                taskId,
                (item) => item.copyWith(
                  status: DownloadStatus.downloading,
                  statusText: 'Mengambil tautan media terbaru...',
                ),
              );
              final cookiesPath =
                  await _storage.getCookiesFilePath(_settings.customCookies);
              final freshInfo = await _extractor.analyzeLink(
                rawInput: work.sourceUrl,
                cookiesPath: cookiesPath,
              );
              if (_isTaskStopped(taskId)) return false;

              final freshGallery = <String>[];
              for (final opt in freshInfo.options) {
                if (opt.isMultiImage && opt.galleryUrls.isNotEmpty) {
                  freshGallery.addAll(opt.galleryUrls);
                  resolvedHeaders = opt.headers;
                  break;
                }
              }
              if (freshGallery.isEmpty && freshInfo.selectableItems.isNotEmpty) {
                for (final s in freshInfo.selectableItems) {
                  if (s.directUrl != null && s.directUrl!.startsWith('http')) {
                    freshGallery.add(s.directUrl!);
                    if (resolvedHeaders.isEmpty && s.headers.isNotEmpty) {
                      resolvedHeaders = s.headers;
                    }
                  }
                }
              }
              if (freshGallery.isEmpty) {
                for (final opt in freshInfo.options) {
                  if (opt.engine == DownloadEngine.directHttp &&
                      opt.directUrl != null &&
                      opt.directUrl!.startsWith('http')) {
                    freshGallery.add(opt.directUrl!);
                    resolvedHeaders = opt.headers;
                    break;
                  }
                }
              }

              if (freshGallery.isNotEmpty) {
                final picked = <String>[];
                for (final kf in missing) {
                  if (kf.pageIndex >= 0 && kf.pageIndex < freshGallery.length) {
                    picked.add(freshGallery[kf.pageIndex]);
                  } else if (freshGallery.length == 1) {
                    picked.add(freshGallery.first);
                  } else if (kf.directUrl != null &&
                      kf.directUrl!.startsWith('http')) {
                    picked.add(kf.directUrl!);
                  }
                }
                if (picked.length == missing.length) {
                  resolvedUrls = picked;
                }
              } else if (freshInfo.options.isNotEmpty) {
                ytDlpFallbackOpt = pickDefaultOption(freshInfo);
              }
            } catch (_) {
              // Fall through to saved directUrls or yt-dlp fallback below
            }
          }

          if (resolvedUrls == null && hasAllDirect) {
            resolvedUrls =
                missing.map((f) => f.directUrl!).toList(growable: false);
          }

          final info = MediaInfo(
            originalUrl: work.sourceUrl,
            platform: platform,
            title: work.albumFolder.isNotEmpty ? work.albumFolder : work.title,
            author: work.creatorFolder,
            extractorLabel: 'Curated Restore',
            options: const [],
            tags: work.tags,
          );

          if (resolvedUrls != null && resolvedUrls.isNotEmpty) {
            final ext = _detectExtFromUrlOrDefault(
              missing.first.fileName,
              _detectExtFromUrlOrDefault(resolvedUrls.first, 'jpg'),
            );
            final kind = work.isAudioOnly
                ? MediaKind.audio
                : (ext == 'mp4' || ext == 'webm'
                    ? MediaKind.video
                    : MediaKind.image);
            final opt = MediaFormatOption(
              id: 'cur_direct_$taskId',
              label: 'Pulihkan ${missing.length} Media',
              subtitle: 'Curated Restore',
              extension: ext,
              kind: kind,
              engine: DownloadEngine.directHttp,
              directUrl: resolvedUrls.first,
              galleryUrls: resolvedUrls,
              headers: resolvedHeaders,
            );
            await _runDirectHttpDownload(
              taskId,
              info,
              opt,
              extraMarkerKeys: [work.markerKey],
              acquireAlbumSlot: false,
              pageIndices:
                  missing.map((f) => f.pageIndex).toList(growable: false),
              explicitFileNames:
                  missing.map((f) => f.fileName).toList(growable: false),
              originalTotalPages: work.totalPages,
              perFilePrivate:
                  missing.map((f) => f.isPrivate).toList(growable: false),
            );
          } else if (work.sourceUrl.startsWith('http')) {
            final opt = ytDlpFallbackOpt ??
                MediaFormatOption(
                  id: 'cur_ytdlp_fb_$taskId',
                  label: work.isAudioOnly ? 'Audio MP3' : 'Video HD MP4',
                  subtitle: 'yt-dlp',
                  extension: work.isAudioOnly ? 'mp3' : 'mp4',
                  kind: work.isAudioOnly ? MediaKind.audio : MediaKind.video,
                  engine: DownloadEngine.ytDlp,
                  ytDlpFormatSelector: work.isAudioOnly
                      ? null
                      : 'bestvideo[vcodec^=avc1][ext=mp4]+bestaudio[ext=m4a]/bestvideo[ext=mp4]+bestaudio[ext=m4a]/best[ext=mp4]/best',
                );
            await _runYtDlpDownload(
              taskId,
              info,
              opt,
              extraMarkerKeys: [work.markerKey],
              isPrivateOverride: missing.first.isPrivate,
            );
          } else {
            _updateItem(
              taskId,
              (item) => item.copyWith(
                status: DownloadStatus.failed,
                statusText: 'Gagal memulihkan tautan',
                errorMessage: 'URL sumber tidak tersedia untuk pemulihan.',
              ),
            );
          }
          await _applyRateLimitDelay(taskId);
          return false;
        });
        if (done) return;
      }
    }

    await Future.wait(List.generate(workerCount, (_) => worker()));
  }

  Future<void> _processCuratedYtDlpRestoreQueue(
    List<(String, CuratedWorkRecord, List<CuratedKeptFile>)> queue,
  ) async {
    for (final (taskId, work, missing) in queue) {
      if (_isDisposed) return;
      if (_isTaskStopped(taskId)) continue;
      final platform = MediaPlatformMeta.fromKey(work.platformFolder);
      final info = MediaInfo(
        originalUrl: work.sourceUrl,
        platform: platform,
        title: work.title.isNotEmpty ? work.title : work.albumFolder,
        author: work.creatorFolder,
        extractorLabel: 'Curated Restore',
        options: const [],
        tags: work.tags,
      );
      final opt = MediaFormatOption(
        id: 'cur_ytdlp_$taskId',
        label: work.isAudioOnly ? 'Audio MP3' : 'Video HD MP4',
        subtitle: 'yt-dlp',
        extension: work.isAudioOnly ? 'mp3' : 'mp4',
        kind: work.isAudioOnly ? MediaKind.audio : MediaKind.video,
        engine: DownloadEngine.ytDlp,
        ytDlpFormatSelector: work.isAudioOnly
            ? null
            : 'bestvideo[vcodec^=avc1][ext=mp4]+bestaudio[ext=m4a]/bestvideo[ext=mp4]+bestaudio[ext=m4a]/best[ext=mp4]/best',
      );
      await _runYtDlpDownload(
        taskId,
        info,
        opt,
        extraMarkerKeys: [work.markerKey],
        isPrivateOverride: missing.isNotEmpty ? missing.first.isPrivate : null,
      );
    }
  }

  void _optimisticallyRemoveManagedFiles(
    Iterable<ManagedFile> files, {
    bool pruneCurated = true,
  }) {
    final fileList = files is List<ManagedFile>
        ? files
        : files.toList(growable: false);
    final keys = <String>{};
    for (final f in fileList) {
      keys.add(f.uniqueKey);
    }
    if (keys.isEmpty) return;
    _pendingDeletedKeys.addAll(keys);
    for (final k in keys) {
      _inMemoryUpsertedDuringScan.remove(k);
    }
    _managedFilesMutationGen++;
    if (pruneCurated) {
      _pruneCuratedForDeletedFiles(fileList);
    }
    if (_managedFiles.isNotEmpty) {
      final wasVisibleCached = identical(_cachedVisibleSourceRef, _managedFiles);
      final filtered = _managedFiles
          .where((f) => !keys.contains(f.uniqueKey))
          .toList(growable: false);
      if (filtered.length != _managedFiles.length) {
        _managedFiles = List<ManagedFile>.unmodifiable(filtered);
        // Incrementally keep _cachedVisibleFiles in sync without re-running O(N) rating lookup!
        if (wasVisibleCached) {
          _cachedVisibleSourceRef = _managedFiles;
          _cachedVisibleFiles = List<ManagedFile>.unmodifiable(
            _cachedVisibleFiles.where((f) => !keys.contains(f.uniqueKey)),
          );
        }
        _scheduleFileIndexCacheFlush();
        _notifyImmediate();
      }
    }
  }

  /// Removes [file] from in-memory state **immediately** (0ms UI update) and
  /// either moves it into Recycle Bin (when `settings.trashEnabled`) or deletes
  /// it permanently off the UI thread.
  Future<bool> deleteManagedFile(
    ManagedFile file, {
    bool permanent = false,
  }) async {
    if (!permanent && _settings.trashEnabled) {
      final trashed = await moveManagedFilesToTrash([file]);
      return trashed.isNotEmpty;
    }
    _optimisticallyRemoveManagedFiles([file]);
    try {
      final ok = await _bridge.deleteFile(
        filePath: file.savedPath,
        contentUri: file.contentUri,
      );
      if (!ok) {
        final stillExists = await _bridge.fileExists(
          filePath: file.savedPath,
          contentUri: file.contentUri,
        );
        _pendingDeletedKeys.remove(file.uniqueKey);
        if (stillExists) {
          unawaited(refreshManagedFiles());
        }
        return !stillExists;
      }
      _pendingDeletedKeys.remove(file.uniqueKey);
      return true;
    } catch (_) {
      _pendingDeletedKeys.remove(file.uniqueKey);
      return false;
    }
  }

  /// Removes [files] from in-memory state **immediately** (0ms UI update) and
  /// either moves them into Recycle Bin or deletes them permanently in background IO.
  Future<int> deleteMultipleManagedFiles(
    List<ManagedFile> files, {
    bool permanent = false,
  }) async {
    if (files.isEmpty) return 0;
    if (!permanent && _settings.trashEnabled) {
      final trashed = await moveManagedFilesToTrash(files);
      return trashed.length;
    }
    final batch = List<ManagedFile>.from(files, growable: false);
    _optimisticallyRemoveManagedFiles(batch);
    try {
      final deletedCount = await _bridge.deleteMultipleFiles(batch);
      for (final f in batch) {
        _pendingDeletedKeys.remove(f.uniqueKey);
      }
      if (deletedCount < batch.length) {
        unawaited(refreshManagedFiles());
      }
      return deletedCount;
    } catch (_) {
      for (final f in batch) {
        _pendingDeletedKeys.remove(f.uniqueKey);
      }
      return 0;
    }
  }

  /// Moves [files] to `.all_download_vault/.trash/` asynchronously while
  /// removing them from UI immediately (0ms). Returns created [TrashItem]s
  /// (for instant 1-tap Undo!).
  Future<List<TrashItem>> moveManagedFilesToTrash(List<ManagedFile> files) async {
    if (files.isEmpty) return const [];
    final batch = List<ManagedFile>.from(files, growable: false);
    final curatedSnapshots = _captureCuratedSnapshotsBeforeDelete(batch);
    _optimisticallyRemoveManagedFiles(batch, pruneCurated: true);
    try {
      final trashed = await _bridge.moveFilesToTrash(batch);
      for (final f in batch) {
        _pendingDeletedKeys.remove(f.uniqueKey);
      }
      if (trashed.isNotEmpty) {
        // Bind each created TrashItem ID to its curated snapshot for instant Undo!
        if (curatedSnapshots.isNotEmpty) {
          for (int i = 0; i < trashed.length; i++) {
            final t = trashed[i];
            (CuratedWorkRecord, CuratedKeptFile)? matched;
            if (i < batch.length &&
                batch[i].fileName.toLowerCase() == t.fileName.toLowerCase()) {
              matched = curatedSnapshots[batch[i].uniqueKey];
            } else {
              for (final f in batch) {
                if (f.fileName.toLowerCase() == t.fileName.toLowerCase() &&
                    f.creatorFolder.toLowerCase() ==
                        t.creatorFolder.toLowerCase()) {
                  matched = curatedSnapshots[f.uniqueKey];
                  break;
                }
              }
            }
            if (matched != null) {
              _trashedCuratedSnapshots[t.id] = matched;
              if (_trashedCuratedSnapshots.length > 500) {
                _trashedCuratedSnapshots
                    .remove(_trashedCuratedSnapshots.keys.first);
              }
            }
          }
        }
        _trashItems = List<TrashItem>.unmodifiable([...trashed, ..._trashItems]);
        _lastTrashRefresh = DateTime.now();
        _notifyThrottled();
      } else {
        unawaited(refreshManagedFiles(force: true));
      }
      return trashed;
    } catch (_) {
      for (final f in batch) {
        _pendingDeletedKeys.remove(f.uniqueKey);
      }
      return const [];
    }
  }

  Future<void> refreshTrashItemsIfStale({
    Duration maxAge = const Duration(seconds: 45),
  }) async {
    if (_isLoadingTrash) return;
    if (_lastTrashRefresh.millisecondsSinceEpoch > 0 &&
        DateTime.now().difference(_lastTrashRefresh) < maxAge) {
      return;
    }
    await refreshTrashItems();
  }

  Future<void> refreshTrashItems() async {
    if (_isLoadingTrash) return;
    _isLoadingTrash = true;
    try {
      _trashItems = List<TrashItem>.unmodifiable(
        await _bridge.listTrashItems(),
      );
      _lastTrashRefresh = DateTime.now();
    } catch (_) {
    } finally {
      _isLoadingTrash = false;
      _notifyImmediate();
    }
  }

  Future<int> restoreTrashItems(List<String> ids) async {
    if (ids.isEmpty) return 0;
    final idSet = ids.toSet();
    final restoringItems = _trashItems
        .where((t) => idSet.contains(t.id))
        .toList(growable: false);
    _trashItems = List<TrashItem>.unmodifiable(
      _trashItems.where((t) => !idSet.contains(t.id)),
    );
    _notifyImmediate();
    try {
      final count = await _bridge.restoreTrashItems(ids);
      if (count > 0) {
        // Re-record restored items back into the Curated Catalog!
        var restoredCurated = false;
        for (final t in restoringItems) {
          final snap = _trashedCuratedSnapshots.remove(t.id);
          if (snap != null) {
            final (work, keptFile) = snap;
            _recordCuratedWork(
              markerKey: work.markerKey,
              sourceUrl: work.sourceUrl,
              platformFolder: work.platformFolder,
              creatorFolder: work.creatorFolder,
              albumFolder: work.albumFolder,
              title: work.title,
              pixivIllustId: work.pixivIllustId,
              isUgoira: work.isUgoira,
              isAudioOnly: work.isAudioOnly,
              totalPages: work.totalPages,
              keptFiles: [keptFile],
              tags: work.tags,
            );
            restoredCurated = true;
            continue;
          }
          // Fallback after app restart: match album metadata or existing curated work
          final albumKey = AlbumMetadata.buildLookupKey(
            t.platformFolder,
            t.creatorFolder,
            t.albumFolder,
          );
          final existingKeys = _curatedKeysByAlbum[albumKey];
          if (existingKeys != null && existingKeys.isNotEmpty) {
            final rec = _curatedCatalog[existingKeys.first];
            if (rec != null) {
              final idx = _inferPageIndexFromFileName(
                t.fileName,
                t.albumFolder,
                null,
              );
              _recordCuratedWork(
                markerKey: rec.markerKey,
                sourceUrl: rec.sourceUrl,
                platformFolder: rec.platformFolder,
                creatorFolder: rec.creatorFolder,
                albumFolder: rec.albumFolder,
                title: rec.title,
                pixivIllustId: rec.pixivIllustId,
                isUgoira: rec.isUgoira,
                isAudioOnly: rec.isAudioOnly,
                totalPages: rec.totalPages,
                keptFiles: [
                  CuratedKeptFile(pageIndex: idx, fileName: t.fileName),
                ],
                tags: rec.tags,
              );
              restoredCurated = true;
            }
          } else {
            final meta = _albumMetadata[albumKey];
            if (meta != null &&
                meta.pixivIllustId != null &&
                meta.pixivIllustId!.isNotEmpty) {
              final idx = _inferPageIndexFromFileName(
                t.fileName,
                t.albumFolder,
                null,
              );
              _recordCuratedWork(
                markerKey: 'pixiv:${meta.pixivIllustId}',
                sourceUrl:
                    'https://www.pixiv.net/artworks/${meta.pixivIllustId}',
                platformFolder: t.platformFolder,
                creatorFolder: t.creatorFolder,
                albumFolder: t.albumFolder,
                title: t.albumFolder,
                pixivIllustId: meta.pixivIllustId,
                isUgoira: t.isVideo,
                totalPages: idx + 1,
                keptFiles: [
                  CuratedKeptFile(pageIndex: idx, fileName: t.fileName),
                ],
                tags: meta.tags,
              );
              restoredCurated = true;
            }
          }
        }
        if (restoredCurated) {
          _scheduleCuratedFlush(fast: true);
        }
        // Instant (<1ms) in-memory re-injection of restored files into File tab!
        final restoredFiles = restoringItems
            .where((t) => t.originalPath.trim().isNotEmpty)
            .map((t) {
              final rel = t.isPrivate
                  ? (t.albumFolder.isNotEmpty
                      ? 'Privat/${t.platformFolder}/${t.creatorFolder}/${t.albumFolder}'
                      : 'Privat/${t.platformFolder}/${t.creatorFolder}')
                  : 'Pictures/all_download/${t.platformFolder}/${t.creatorFolder}';
              final kind = t.isVideo
                  ? MediaKind.video
                  : (t.mediaKind == 'audio'
                      ? MediaKind.audio
                      : MediaKind.image);
              return ManagedFile(
                fileName: t.fileName,
                mimeType: t.mimeType,
                mediaKind: kind,
                fileSize: t.fileSize,
                modifiedAt: DateTime.now(),
                relativePath: rel,
                savedPath: t.originalPath,
                contentUri: '',
                platformFolder: t.platformFolder,
                creatorFolder: t.creatorFolder,
                albumFolder: t.albumFolder,
                isPrivate: t.isPrivate,
              );
            })
            .toList(growable: false);
        if (restoredFiles.isNotEmpty) {
          _upsertManagedFilesInMemory(restoredFiles);
        } else {
          unawaited(refreshManagedFiles(force: true));
        }
      }
      return count;
    } catch (_) {
      unawaited(refreshTrashItems());
      return 0;
    }
  }

  Future<int> deleteTrashItemsPermanently(List<String> ids) async {
    if (ids.isEmpty) return 0;
    final idSet = ids.toSet();
    _trashItems = List<TrashItem>.unmodifiable(
      _trashItems.where((t) => !idSet.contains(t.id)),
    );
    _notifyImmediate();
    try {
      return await _bridge.deleteTrashItemsPermanently(ids);
    } catch (_) {
      unawaited(refreshTrashItems());
      return 0;
    }
  }

  Future<int> emptyTrash() async {
    final prevCount = _trashItems.length;
    _trashItems = const [];
    _notifyImmediate();
    try {
      return await _bridge.emptyTrash();
    } catch (_) {
      unawaited(refreshTrashItems());
      return prevCount;
    }
  }

  Future<void> _purgeExpiredTrashSilently() async {
    try {
      await _bridge.purgeExpiredTrash(_settings.trashRetentionDays);
    } catch (_) {}
    await refreshTrashItems();
  }

  /// Patches `_managedFiles` and `_curatedCatalog` in-memory right after a fast
  /// zero-copy Private <-> Public move (O(N_moved) ~1 ms instead of rescanning
  /// 20,000+ files on disk!).
  void _applyMovedPrivacyUpdates(List<MovedPrivacyFile> moved) {
    if (moved.isEmpty) return;
    final byOldPath = <String, MovedPrivacyFile>{};
    final byOldUri = <String, MovedPrivacyFile>{};
    for (final m in moved) {
      if (m.oldPath.isNotEmpty) byOldPath[m.oldPath] = m;
      if (m.oldContentUri.isNotEmpty) byOldUri[m.oldContentUri] = m;
    }

    var filesChanged = false;
    var curatedChanged = false;
    final updated = List<ManagedFile>.generate(_managedFiles.length, (i) {
      final f = _managedFiles[i];
      final m = (f.savedPath.isNotEmpty ? byOldPath[f.savedPath] : null) ??
          (f.contentUri.isNotEmpty ? byOldUri[f.contentUri] : null);
      if (m == null) return f;
      filesChanged = true;

      // Also keep matching Curated Catalog record's isPrivate flag in sync!
      final candidateKeys = _curatedKeysByAlbum[f.albumLookupKey];
      if (candidateKeys != null && candidateKeys.isNotEmpty) {
        final targetName = f.fileName.trim().toLowerCase();
        for (final mk in candidateKeys.toList(growable: false)) {
          final rec = _curatedCatalog[mk];
          if (rec == null) continue;
          var recChanged = false;
          final nextKept = rec.keptFiles.map((kf) {
            if (kf.normalizedFileName == targetName &&
                kf.isPrivate != m.isPrivate) {
              recChanged = true;
              return kf.copyWith(isPrivate: m.isPrivate);
            }
            return kf;
          }).toList(growable: false);
          if (recChanged) {
            _curatedCatalog[mk] = rec.copyWith(
              keptFiles: List<CuratedKeptFile>.unmodifiable(nextKept),
              updatedAt: DateTime.now(),
            );
            curatedChanged = true;
          }
        }
      }

      final replacement = ManagedFile(
        fileName: m.fileName.isNotEmpty ? m.fileName : f.fileName,
        mimeType: f.mimeType,
        mediaKind: f.mediaKind,
        fileSize: f.fileSize,
        modifiedAt: m.modifiedMs > 0
            ? DateTime.fromMillisecondsSinceEpoch(m.modifiedMs)
            : f.modifiedAt,
        relativePath: m.relativePath.isNotEmpty ? m.relativePath : f.relativePath,
        savedPath: m.savedPath.isNotEmpty ? m.savedPath : f.savedPath,
        contentUri: m.contentUri,
        platformFolder: f.platformFolder,
        creatorFolder: f.creatorFolder,
        albumFolder: f.albumFolder,
        isPrivate: m.isPrivate,
      );
      replacement.warmKeys();
      return replacement;
    }, growable: false);

    if (filesChanged) {
      _managedFiles = List<ManagedFile>.unmodifiable(updated);
      _cachedVisibleSourceRef = null;
      _lastManagedFilesRefresh = DateTime.now();
      _managedFilesMutationGen++;
      _scheduleFileIndexCacheFlush();
    }
    if (curatedChanged) {
      _curatedCatalogRevision++;
      _scheduleCuratedFlush();
    }
    if (filesChanged || curatedChanged) {
      _notifyImmediate();
    }
  }

  Future<int> unlockManagedFiles(List<ManagedFile> files) async {
    final targets = files.where((f) => f.isPrivate).toList(growable: false);
    if (targets.isEmpty) return 0;
    final moved = await _bridge.unlockFilesDetailed(targets);
    if (moved.isNotEmpty) {
      _applyMovedPrivacyUpdates(moved);
      return moved.length;
    }
    return 0;
  }

  Future<int> lockManagedFiles(List<ManagedFile> files) async {
    final targets = files.where((f) => !f.isPrivate).toList(growable: false);
    if (targets.isEmpty) return 0;
    final moved = await _bridge.lockFilesDetailed(targets);
    if (moved.isNotEmpty) {
      _applyMovedPrivacyUpdates(moved);
      return moved.length;
    }
    return 0;
  }

  Future<void> removeHistoryItem(
    DownloadItem item, {
    bool deleteFromDevice = false,
  }) async {
    if (deleteFromDevice) {
      if (item.markerKey.isNotEmpty &&
          _curatedCatalog.containsKey(item.markerKey)) {
        _removeCuratedRecord(item.markerKey);
        _scheduleCuratedFlush(fast: true);
      }
      if (item.subFiles.isNotEmpty) {
        for (final sub in item.subFiles) {
          if ((sub.savedPath != null && sub.savedPath!.isNotEmpty) ||
              (sub.contentUri != null && sub.contentUri!.isNotEmpty)) {
            await _bridge.deleteFile(
              filePath: sub.savedPath,
              contentUri: sub.contentUri,
            );
          }
        }
      } else {
        await _bridge.deleteFile(
          filePath: item.savedPath,
          contentUri: item.contentUri,
        );
      }
      unawaited(refreshManagedFiles(force: true));
    }
    _setItems(_items.where((i) => i.id != item.id).toList());
    _notifyImmediate();
    await _storage.saveHistory(_items);
  }

  Future<void> clearAllHistory() async {
    _setItems(
      _items
          .where((i) =>
              i.isActive || i.isPaused || i.status == DownloadStatus.failed)
          .toList(),
    );
    _notifyImmediate();
    await _storage.saveHistory(_items);
  }

  Future<void> updateSettings(AppSettings updated) async {
    final secureChanged =
        updated.secureScreenEnabled != _settings.secureScreenEnabled;
    final notifTurnedOff =
        !updated.notificationsEnabled && _settings.notificationsEnabled;
    _settings = updated;
    themeNotifier.value = updated.themeMode;
    _applyRateLimitSettings();
    if (secureChanged) {
      unawaited(_bridge.setSecureScreen(updated.secureScreenEnabled));
    }
    if (notifTurnedOff && _foregroundServiceActive) {
      _foregroundServiceActive = false;
      unawaited(_bridge.stopDownloadService());
    }
    _notifyImmediate();
    await _storage.saveSettings(updated);
  }

  Future<EngineUpdateResult> updateYtDlpEngine() async {
    _isUpdatingEngine = true;
    _notifyImmediate();
    try {
      final result = await _bridge.updateEngine(_settings.updateChannel);
      _engineStatus = EngineStatus(
        initialized: _engineStatus.initialized,
        version: result.version,
        ffmpegReady: _engineStatus.ffmpegReady,
        aria2cReady: _engineStatus.aria2cReady,
        downloadFolder: _engineStatus.downloadFolder,
      );
      return result;
    } finally {
      _isUpdatingEngine = false;
      _notifyImmediate();
    }
  }

  Future<void> refreshStorageInfo() async {
    try {
      final info = await _bridge.getStorageInfo();
      _cacheBytes = (info['cacheBytes'] as num?)?.toInt() ?? 0;
      final version = info['version']?.toString();
      if (version != null && version.isNotEmpty && version != 'memuat...') {
        _engineStatus = EngineStatus(
          initialized: true,
          version: version,
          ffmpegReady: info['ffmpegReady'] as bool? ?? _engineStatus.ffmpegReady,
          aria2cReady: info['aria2cReady'] as bool? ?? _engineStatus.aria2cReady,
          downloadFolder:
              info['downloadFolder']?.toString() ?? _engineStatus.downloadFolder,
        );
      }
      _notifyImmediate();
    } catch (_) {}
  }

  Future<int> clearCache() async {
    final freed = await _bridge.clearCache();
    await refreshStorageInfo();
    return freed;
  }

  void _updateItem(
    String id,
    DownloadItem Function(DownloadItem) updater, {
    bool throttled = false,
  }) {
    if (_isDisposed) return;
    var index = _itemIndexById[id];
    if (index == null || index < 0 || index >= _items.length || _items[index].id != id) {
      index = _items.indexWhere((i) => i.id == id);
      if (index == -1) return;
      _itemIndexById[id] = index;
    }
    final prev = _items[index];
    final next = updater(prev);
    _items[index] = next;
    if (prev.isActive != next.isActive) {
      _activeDownloadCount += next.isActive ? 1 : -1;
      if (_activeDownloadCount < 0) _activeDownloadCount = 0;
      if (prev.isActive && !next.isActive) {
        if (next.status == DownloadStatus.completed) {
          _batchCompletedCount++;
        } else if (next.status == DownloadStatus.failed) {
          _batchFailedCount++;
        }
      }
    }
    if (prev.isPaused != next.isPaused) {
      _pausedDownloadCount += next.isPaused ? 1 : -1;
      if (_pausedDownloadCount < 0) _pausedDownloadCount = 0;
    }
    _itemsRevision++;
    _syncForegroundDownloadService(force: prev.isActive != next.isActive);
    if (throttled) {
      _notifyThrottled();
    } else {
      _notifyImmediate();
    }
  }

  /// Keeps Android's anti-kill `DownloadForegroundService` + notification bar
  /// synchronized with active downloads (throttled to <= 1 update / 800ms).
  void _syncForegroundDownloadService({bool force = false}) {
    if (_isDisposed || !_settings.notificationsEnabled) return;
    if (_activeDownloadCount > 0) {
      final now = DateTime.now();
      if (!force &&
          _foregroundServiceActive &&
          now.difference(_lastForegroundNotifUpdate) <
              const Duration(milliseconds: 800)) {
        return;
      }
      _lastForegroundNotifUpdate = now;
      _foregroundServiceActive = true;

      DownloadItem? primary;
      double pctSum = 0;
      int pctCount = 0;
      for (final it in _items) {
        if (!it.isActive) continue;
        primary ??= it;
        if (it.progress >= 0) {
          pctSum += it.progress.clamp(0.0, 100.0);
          pctCount++;
        }
      }
      final avgPct = pctCount > 0 ? (pctSum / pctCount).round() : 0;
      final title = _activeDownloadCount == 1
          ? (primary?.title ?? 'Mengunduh media...')
          : 'Mengunduh $_activeDownloadCount item aktif';
      final subtitle = _activeDownloadCount == 1
          ? (primary?.statusText.isNotEmpty == true
              ? primary!.statusText
              : '$avgPct%')
          : '${primary?.title ?? "Antrean aktif"} • $avgPct%';

      unawaited(
        _bridge.updateDownloadNotification(
          title: title,
          subtitle: subtitle,
          progress: avgPct,
          indeterminate: pctCount == 0,
          activeCount: _activeDownloadCount,
        ),
      );
    } else if (_foregroundServiceActive) {
      _foregroundServiceActive = false;
      final doneCount = _batchCompletedCount;
      final failCount = _batchFailedCount;
      _batchCompletedCount = 0;
      _batchFailedCount = 0;
      unawaited(_bridge.stopDownloadService());
      if (doneCount > 0 || failCount > 0) {
        final title = failCount > 0 && doneCount == 0
            ? 'Unduhan Gagal ($failCount item)'
            : (failCount > 0
                ? 'Unduhan Selesai ($doneCount berhasil, $failCount gagal)'
                : 'Unduhan Selesai ($doneCount item)');
        final body = failCount > 0
            ? 'Ketuk untuk melihat detail dan ulangi unduhan yang gagal.'
            : 'Semua media sudah tersimpan aman di all_download.';
        unawaited(
          _bridge.showDownloadCompleteNotification(
            title: title,
            body: body,
            hasErrors: failCount > 0,
          ),
        );
      }
    }
  }

  void _notifyImmediate() {
    if (_isDisposed) return;
    _throttleNotifyTimer?.cancel();
    _throttleNotifyTimer = null;
    _hasPendingNotify = false;
    notifyListeners();
  }

  /// Adaptive UI notification load balancer: scales refresh interval smoothly
  /// as history grows so thousands of items never cause UI frame drops or ANR.
  Duration get _adaptiveThrottleInterval {
    final n = _items.length;
    if (n >= 1000) return const Duration(milliseconds: 900);
    if (n >= 300) return const Duration(milliseconds: 600);
    if (n >= 80) return const Duration(milliseconds: 380);
    return const Duration(milliseconds: 250);
  }

  void _notifyThrottled() {
    if (_isDisposed) return;
    if (_throttleNotifyTimer != null && _throttleNotifyTimer!.isActive) {
      _hasPendingNotify = true;
      return;
    }
    notifyListeners();
    _throttleNotifyTimer = Timer(_adaptiveThrottleInterval, () {
      _throttleNotifyTimer = null;
      if (_hasPendingNotify && !_isDisposed) {
        _hasPendingNotify = false;
        notifyListeners();
      }
    });
  }

  void _schedulePostDownloadSync({bool includeMediaRefresh = true}) {
    if (_isDisposed) return;
    _postSyncTimer?.cancel();

    final hasActive = _activeDownloadCount > 0;
    if (!hasActive) {
      _markersFlushTimer?.cancel();
      _markersFlushTimer = null;
      _albumMetaFlushTimer?.cancel();
      _albumMetaFlushTimer = null;
      _curatedFlushTimer?.cancel();
      _curatedFlushTimer = null;
      unawaited(_storage.saveDownloadedMarkers(_downloadedMarkers));
      unawaited(_storage.saveAlbumMetadata(_albumMetadata));
      unawaited(_storage.saveCuratedCatalog(_curatedCatalog));
      unawaited(_runPostDownloadSync(
        includeMediaRefresh: includeMediaRefresh,
        forceMediaRefresh: true,
      ));
      return;
    }

    final flushInterval = _items.length >= 300
        ? const Duration(seconds: 14)
        : const Duration(seconds: 8);
    if (DateTime.now().difference(_lastHistoryFlush) > flushInterval) {
      _lastHistoryFlush = DateTime.now();
      unawaited(_storage.saveHistory(_items));
    }

    _postSyncTimer = Timer(const Duration(milliseconds: 2200), () {
      if (_isDisposed) return;
      unawaited(_runPostDownloadSync(
        includeMediaRefresh: includeMediaRefresh,
        forceMediaRefresh: false,
      ));
    });
  }

  Future<void> _runPostDownloadSync({
    bool includeMediaRefresh = true,
    bool forceMediaRefresh = false,
  }) async {
    _lastHistoryFlush = DateTime.now();
    try {
      await _storage.saveHistory(_items);
    } catch (_) {}
    if (includeMediaRefresh && !_isDisposed) {
      // Every completed download already injected its exact SavedFileResult(s)
      // directly into `_managedFiles` in <1ms and scheduled the local TSV index
      // flush, so NEVER trigger a slow 40,000-file full FUSE rescan here!
      if (forceMediaRefresh) {
        unawaited(refreshStorageInfo());
      }
      if (_managedFiles.isEmpty) {
        unawaited(refreshManagedFiles());
      }
    }
  }

  String _sanitizeBaseName(String title) {
    final cleaned = title
        .replaceAll(RegExp(r'[\\/:*?"<>|\r\n\t]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return 'all_download_media';
    return cleaned.length > 64 ? cleaned.substring(0, 64).trim() : cleaned;
  }

  @override
  void dispose() {
    if (_ratingsFlushTimer != null) {
      _ratingsFlushTimer?.cancel();
      _ratingsFlushTimer = null;
      unawaited(_storage.savePhotoRatings(_photoRatings));
    }
    if (_curatedFlushTimer != null) {
      _curatedFlushTimer?.cancel();
      _curatedFlushTimer = null;
      unawaited(_storage.saveCuratedCatalog(_curatedCatalog));
    }
    _isDisposed = true;
    _throttleNotifyTimer?.cancel();
    _postSyncTimer?.cancel();
    _markersFlushTimer?.cancel();
    _albumMetaFlushTimer?.cancel();
    _fileIndexFlushTimer?.cancel();
    _progressSub?.cancel();
    _shareSub?.cancel();
    _actionSub?.cancel();
    if (_foregroundServiceActive) {
      _foregroundServiceActive = false;
      unawaited(_bridge.stopDownloadService());
    }
    for (final token in _directCancelTokens.values) {
      if (!token.isCancelled) token.cancel();
    }
    themeNotifier.dispose();
    super.dispose();
  }
}
