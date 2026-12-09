package com.linkdrop.linkdrop_downloader

import android.annotation.SuppressLint
import android.app.Activity
import android.app.Dialog
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.Message
import android.util.Log
import android.view.Gravity
import android.view.KeyEvent
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import java.io.File
import java.util.Collections
import java.util.concurrent.atomic.AtomicBoolean
import org.json.JSONArray
import org.json.JSONObject

class WebViewMediaSniffer(private val context: Context) {
    companion object {
        private const val TAG = "WebViewMediaSniffer"
        private const val MOBILE_IOS_UA =
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_6 like Mac OS X) " +
                "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Mobile/15E148 Safari/604.1"
        private const val MOBILE_ANDROID_UA =
            "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 " +
                "(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"
    }

    private val mainHandler = Handler(Looper.getMainLooper())

    @SuppressLint("SetJavaScriptEnabled")
    fun sniffMedia(
        activity: Activity,
        url: String,
        platform: String,
        timeoutMs: Long = 16000L,
        onResult: (Map<String, Any?>) -> Unit,
        onError: (String, String) -> Unit,
    ) {
        mainHandler.post {
            val finished = AtomicBoolean(false)
            val capturedVideos = Collections.synchronizedSet(LinkedHashSet<String>())
            val capturedImages = Collections.synchronizedSet(LinkedHashSet<String>())
            var finalLoadedUrl = url
            var pageTitle = ""
            var pageAuthor = ""
            var pageThumb = ""
            var pageLoaded = false

            val lowerInput = url.lowercase()
            val isStrictVideoUrl = (platform.equals("instagram", ignoreCase = true) &&
                (lowerInput.contains("/reel/") || lowerInput.contains("/reels/") || lowerInput.contains("/tv/"))) ||
                (platform.equals("facebook", ignoreCase = true) &&
                    (lowerInput.contains("/reel/") || lowerInput.contains("/watch") || lowerInput.contains("/videos/")))

            val userAgent = if (platform.equals("douyin", ignoreCase = true)) {
                MOBILE_IOS_UA
            } else {
                MOBILE_ANDROID_UA
            }

            val rootContainer = activity.window?.decorView as? ViewGroup
            val webView = try {
                WebView(activity)
            } catch (t: Throwable) {
                onError("WEBVIEW_ERROR", "WebView tidak tersedia di perangkat ini: ${t.message}")
                return@post
            }

            val holder = FrameLayout(activity).apply {
                alpha = 0f
                isClickable = false
                isFocusable = false
                addView(
                    webView,
                    FrameLayout.LayoutParams(1080, 1920),
                )
            }
            rootContainer?.addView(holder, ViewGroup.LayoutParams(1, 1))

            fun cleanup() {
                mainHandler.post {
                    runCatching {
                        webView.stopLoading()
                        webView.webViewClient = WebViewClient()
                        webView.webChromeClient = null
                        webView.loadUrl("about:blank")
                        rootContainer?.removeView(holder)
                        webView.destroy()
                    }
                }
            }

            fun completeNow() {
                if (!finished.compareAndSet(false, true)) return
                val cookies = runCatching {
                    CookieManager.getInstance().flush()
                    collectCookieHeader(finalLoadedUrl, url, platform)
                }.getOrDefault("")
                exportAllCookiesToNetscapeFile()

                val videos = synchronized(capturedVideos) { capturedVideos.toList() }
                // For strict video URLs (like Instagram Reels), NEVER return cover images if no video found!
                val images = if (isStrictVideoUrl && videos.isEmpty()) {
                    emptyList()
                } else {
                    synchronized(capturedImages) { capturedImages.toList() }
                }
                cleanup()

                if (videos.isEmpty() && images.isEmpty()) {
                    val hint = if (isStrictVideoUrl) {
                        "Stream video Reel tidak ditemukan tanpa login. Coba Login Browser di menu Pengaturan lalu ulangi."
                    } else {
                        "Tidak menemukan stream video/foto di halaman ini. Konten mungkin memerlukan login (coba Login Browser di Pengaturan)."
                    }
                    onError("SNIFF_EMPTY", hint)
                } else {
                    onResult(
                        mapOf(
                            "finalUrl" to finalLoadedUrl,
                            "title" to pageTitle,
                            "author" to pageAuthor,
                            "thumbnail" to pageThumb,
                            "videos" to videos,
                            "images" to images,
                            "cookies" to cookies,
                            "userAgent" to userAgent,
                        ),
                    )
                }
            }

            try {
                val cookieManager = CookieManager.getInstance()
                cookieManager.setAcceptCookie(true)
                cookieManager.setAcceptThirdPartyCookies(webView, true)

                webView.settings.apply {
                    javaScriptEnabled = true
                    domStorageEnabled = true
                    databaseEnabled = true
                    mediaPlaybackRequiresUserGesture = false
                    loadsImagesAutomatically = true
                    mixedContentMode = WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
                    userAgentString = userAgent
                    cacheMode = WebSettings.LOAD_DEFAULT
                    useWideViewPort = true
                    loadWithOverviewMode = true
                }

                webView.webChromeClient = WebChromeClient()
                webView.webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(
                        view: WebView?,
                        request: WebResourceRequest?,
                    ): Boolean {
                        val target = request?.url?.toString() ?: return false
                        if (!target.startsWith("http://") && !target.startsWith("https://")) {
                            return true
                        }
                        finalLoadedUrl = target
                        return false
                    }

                    override fun shouldInterceptRequest(
                        view: WebView?,
                        request: WebResourceRequest?,
                    ): WebResourceResponse? {
                        val reqUrl = request?.url?.toString() ?: return null
                        inspectNetworkUrl(reqUrl, platform, capturedVideos, capturedImages)
                        return super.shouldInterceptRequest(view, request)
                    }

                    override fun onPageFinished(view: WebView?, loadedUrl: String?) {
                        super.onPageFinished(view, loadedUrl)
                        if (!loadedUrl.isNullOrBlank() && loadedUrl.startsWith("http")) {
                            finalLoadedUrl = loadedUrl
                        }
                        pageLoaded = true
                    }
                }

                val startTime = System.currentTimeMillis()
                var stableImagePolls = 0

                val poller = object : Runnable {
                    override fun run() {
                        if (finished.get()) return
                        val elapsed = System.currentTimeMillis() - startTime

                        if (elapsed >= timeoutMs) {
                            completeNow()
                            return
                        }

                        if (!pageLoaded && elapsed < 3000L) {
                            mainHandler.postDelayed(this, 600L)
                            return
                        }

                        webView.evaluateJavascript(buildDomExtractionJs()) { rawJs ->
                            if (finished.get()) return@evaluateJavascript
                            runCatching {
                                if (!rawJs.isNullOrBlank() && rawJs != "null") {
                                    val unquoted = if (rawJs.startsWith("\"") && rawJs.endsWith("\"")) {
                                        JSONObject("{\"v\":$rawJs}").getString("v")
                                    } else {
                                        rawJs
                                    }
                                    val json = JSONObject(unquoted)
                                    val t = json.optString("title", "").trim()
                                    if (t.isNotEmpty()) pageTitle = t
                                    val a = json.optString("author", "").trim()
                                    if (a.isNotEmpty()) pageAuthor = a
                                    val th = json.optString("thumbnail", "").trim()
                                    if (th.startsWith("http")) pageThumb = th

                                    val domVideos = json.optJSONArray("videos")
                                    if (domVideos != null) {
                                        for (i in 0 until domVideos.length()) {
                                            val v = domVideos.optString(i, "").trim()
                                            if (v.startsWith("http") && !v.startsWith("blob:")) {
                                                capturedVideos.add(normalizeVideoUrl(v, platform))
                                            }
                                        }
                                    }

                                    if (!isStrictVideoUrl) {
                                        val domImages = json.optJSONArray("images")
                                        if (domImages != null) {
                                            for (i in 0 until domImages.length()) {
                                                val img = domImages.optString(i, "").trim()
                                                if (isValidMediaImage(img, platform)) {
                                                    capturedImages.add(img)
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            val hasVideos = synchronized(capturedVideos) { capturedVideos.isNotEmpty() }
                            val hasImages = synchronized(capturedImages) { capturedImages.isNotEmpty() }

                            if (hasVideos && elapsed >= 1800L) {
                                completeNow()
                            } else if (!isStrictVideoUrl && hasImages && elapsed >= 5000L) {
                                stableImagePolls++
                                if (stableImagePolls >= 2) {
                                    completeNow()
                                } else {
                                    mainHandler.postDelayed(this, 800L)
                                }
                            } else {
                                mainHandler.postDelayed(this, 800L)
                            }
                        }
                    }
                }

                webView.loadUrl(url)
                mainHandler.postDelayed(poller, 1200L)
            } catch (t: Throwable) {
                Log.e(TAG, "sniffMedia crashed", t)
                cleanup()
                if (finished.compareAndSet(false, true)) {
                    onError("WEBVIEW_ERROR", t.message ?: "Gagal memuat halaman media")
                }
            }
        }
    }

    /**
     * Loads a social media profile (TikTok, Instagram, X, Facebook) in Android Chromium WebView,
     * taps live fetch/XHR JSON responses (X `UserMedia`/`UserTweets` GraphQL & Instagram
     * `feed/user`/`graphql`) + scrolls down to collect ALL photos, multi-photo carousels,
     * GIFs, Reels, and videos without any artificial count limit.
     */
    @SuppressLint("SetJavaScriptEnabled", "AddJavascriptInterface")
    fun sniffProfileItems(
        activity: Activity,
        url: String,
        platform: String,
        timeoutMs: Long = 38000L,
        onResult: (Map<String, Any?>) -> Unit,
        onError: (String, String) -> Unit,
    ) {
        mainHandler.post {
            val finished = AtomicBoolean(false)
            val collectedById = Collections.synchronizedMap(LinkedHashMap<String, Map<String, Any?>>())
            val platLower = platform.lowercase()

            // Normalize target profile URL:
            // - X/Twitter -> open dedicated `/media` tab (all photos, GIFs, videos — no text-only clutter!)
            // - Instagram -> open root `/<username>/` profile grid (all photos, carousels & reels!)
            val initialUrl = normalizeProfileStartUrl(url, platLower)
            val targetHandle = extractHandleFromProfileUrl(initialUrl, platLower)
            var finalLoadedUrl = initialUrl
            var creatorName = targetHandle
            var pageLoaded = false
            var loginWallDetected = false

            val desktopUa =
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
                    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
            val userAgent = if (platLower == "tiktok" ||
                platLower == "x" ||
                platLower == "instagram" ||
                platLower == "douyin"
            ) {
                desktopUa
            } else {
                MOBILE_ANDROID_UA
            }

            val rootContainer = activity.window?.decorView as? ViewGroup
            val webView = try {
                WebView(activity)
            } catch (t: Throwable) {
                onError("WEBVIEW_ERROR", "WebView tidak tersedia: ${t.message}")
                return@post
            }

            val holder = FrameLayout(activity).apply {
                alpha = 0f
                isClickable = false
                isFocusable = false
                addView(webView, FrameLayout.LayoutParams(1280, 2200))
            }
            rootContainer?.addView(holder, ViewGroup.LayoutParams(1, 1))

            fun mergeProfileEntry(entry: Map<String, Any?>) {
                val id = entry["id"]?.toString()?.trim().orEmpty()
                val itemUrl = entry["url"]?.toString()?.trim().orEmpty()
                if (id.isEmpty() || !itemUrl.startsWith("http")) return
                synchronized(collectedById) {
                    val prev = collectedById[id]
                    if (prev == null) {
                        collectedById[id] = entry
                        return
                    }
                    val prevMedia = (prev["mediaUrls"] as? List<*>)?.mapNotNull { it?.toString() }.orEmpty()
                    val newMedia = (entry["mediaUrls"] as? List<*>)?.mapNotNull { it?.toString() }.orEmpty()
                    val prevThumb = prev["thumbnail"]?.toString().orEmpty()
                    val newThumb = entry["thumbnail"]?.toString().orEmpty()
                    val prevTitle = prev["title"]?.toString().orEmpty()
                    val newTitle = entry["title"]?.toString().orEmpty()
                    val betterMedia = newMedia.size > prevMedia.size
                    val betterThumb = prevThumb.isEmpty() && newThumb.isNotEmpty()
                    val betterTitle = (prevTitle.isEmpty() || prevTitle.startsWith("Post X ") || prevTitle.startsWith("Instagram_")) &&
                        newTitle.isNotEmpty() && !newTitle.startsWith("Post X ") && !newTitle.startsWith("Instagram_")
                    if (betterMedia || betterThumb || betterTitle) {
                        collectedById[id] = mapOf(
                            "id" to id,
                            "url" to itemUrl,
                            "title" to (if (betterTitle || prevTitle.isEmpty()) newTitle else prevTitle),
                            "thumbnail" to (if (newThumb.isNotEmpty()) newThumb else prevThumb),
                            "badge" to (if (betterMedia || prev["badge"]?.toString().isNullOrEmpty()) entry["badge"] else prev["badge"]),
                            "kind" to (if (betterMedia) entry["kind"] else (prev["kind"] ?: entry["kind"])),
                            "author" to (entry["author"]?.toString()?.takeIf { it.isNotBlank() } ?: prev["author"] ?: creatorName),
                            "mediaUrls" to (if (betterMedia) newMedia else prevMedia),
                        )
                    }
                }
            }

            fun cleanup() {
                mainHandler.post {
                    runCatching {
                        webView.removeJavascriptInterface("__adProfBridge")
                        webView.stopLoading()
                        webView.webViewClient = WebViewClient()
                        webView.webChromeClient = null
                        webView.loadUrl("about:blank")
                        rootContainer?.removeView(holder)
                        webView.destroy()
                    }
                }
            }

            fun completeNow() {
                if (!finished.compareAndSet(false, true)) return
                val cookies = runCatching {
                    CookieManager.getInstance().flush()
                    exportAllCookiesToNetscapeFile()
                    collectCookieHeader(finalLoadedUrl, initialUrl, platLower)
                }.getOrDefault("")
                val itemsList = synchronized(collectedById) { collectedById.values.toList() }
                cleanup()
                if (itemsList.isEmpty()) {
                    if (loginWallDetected) {
                        onResult(
                            mapOf(
                                "finalUrl" to finalLoadedUrl,
                                "creator" to creatorName,
                                "items" to emptyList<Map<String, Any?>>(),
                                "cookies" to cookies,
                                "userAgent" to userAgent,
                                "loginRequired" to true,
                            ),
                        )
                    } else {
                        onError(
                            "PROFILE_SNIFF_EMPTY",
                            "Tidak menemukan media dari profil $platform. Coba Login Browser $platform di Pengaturan lalu ulangi.",
                        )
                    }
                } else {
                    onResult(
                        mapOf(
                            "finalUrl" to finalLoadedUrl,
                            "creator" to creatorName,
                            "items" to itemsList,
                            "cookies" to cookies,
                            "userAgent" to userAgent,
                            "loginRequired" to false,
                        ),
                    )
                }
            }

            try {
                val cm = CookieManager.getInstance()
                cm.setAcceptCookie(true)
                cm.setAcceptThirdPartyCookies(webView, true)
                if (platLower == "x") {
                    syncXDomainCookies()
                }

                webView.settings.apply {
                    javaScriptEnabled = true
                    domStorageEnabled = true
                    databaseEnabled = true
                    // Load thumbnails cleanly for X, Instagram & Douyin grids; keep lightweight for TikTok
                    loadsImagesAutomatically = (platLower == "x" || platLower == "instagram" || platLower == "douyin")
                    mixedContentMode = WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
                    userAgentString = userAgent
                    cacheMode = WebSettings.LOAD_DEFAULT
                    useWideViewPort = true
                    loadWithOverviewMode = true
                }

                // Live JSON bridge: captures X GraphQL, IG feed/clips/graphql, Douyin aweme/post & TikTok item_list
                webView.addJavascriptInterface(
                    object {
                        @JavascriptInterface
                        fun onApiJson(reqUrl: String?, body: String?) {
                            if (finished.get() || body.isNullOrBlank()) return
                            val u = reqUrl.orEmpty()
                            runCatching {
                                when (platLower) {
                                    "x" -> parseXGraphQlJson(body, targetHandle).forEach { entry ->
                                        val a = entry["author"]?.toString().orEmpty()
                                        if (a.isNotEmpty() && creatorName.isEmpty()) creatorName = a
                                        mergeProfileEntry(entry)
                                    }
                                    "instagram" -> parseInstagramApiJson(body, targetHandle).forEach { entry ->
                                        val a = entry["author"]?.toString().orEmpty()
                                        if (a.isNotEmpty() && creatorName.isEmpty()) creatorName = a
                                        mergeProfileEntry(entry)
                                    }
                                    "douyin" -> parseDouyinProfileJson(body, targetHandle).forEach { entry ->
                                        val a = entry["author"]?.toString().orEmpty()
                                        if (a.isNotEmpty() && (creatorName.isEmpty() || creatorName.startsWith("MS4w"))) {
                                            creatorName = a
                                        }
                                        mergeProfileEntry(entry)
                                    }
                                    "tiktok" -> parseTikTokApiJson(body, targetHandle).forEach { entry ->
                                        val a = entry["author"]?.toString().orEmpty()
                                        if (a.isNotEmpty() && creatorName.isEmpty()) creatorName = a
                                        mergeProfileEntry(entry)
                                    }
                                }
                            }.onFailure {
                                Log.d(TAG, "Profile JSON parse skipped ($u): ${it.message}")
                            }
                        }
                    },
                    "__adProfBridge",
                )

                val networkTapJs = buildProfileNetworkTapJs(platLower)
                webView.webChromeClient = WebChromeClient()
                webView.webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(
                        view: WebView?,
                        request: WebResourceRequest?,
                    ): Boolean {
                        val target = request?.url?.toString() ?: return false
                        if (!target.startsWith("http://") && !target.startsWith("https://")) return true
                        finalLoadedUrl = target
                        val lower = target.lowercase()
                        if (lower.contains("/i/flow/login") ||
                            lower.contains("/accounts/login") ||
                            lower.contains("/login?redirect")
                        ) {
                            loginWallDetected = true
                        }
                        return false
                    }

                    override fun onPageStarted(view: WebView?, startedUrl: String?, favicon: Bitmap?) {
                        super.onPageStarted(view, startedUrl, favicon)
                        if (!startedUrl.isNullOrBlank() && startedUrl.startsWith("http")) {
                            finalLoadedUrl = startedUrl
                            val lower = startedUrl.lowercase()
                            if (lower.contains("/i/flow/login") ||
                                lower.contains("/accounts/login")
                            ) {
                                loginWallDetected = true
                            }
                        }
                        if (networkTapJs.isNotEmpty()) {
                            view?.evaluateJavascript(networkTapJs, null)
                        }
                    }

                    override fun onPageFinished(view: WebView?, loadedUrl: String?) {
                        super.onPageFinished(view, loadedUrl)
                        if (!loadedUrl.isNullOrBlank() && loadedUrl.startsWith("http")) {
                            finalLoadedUrl = loadedUrl
                            val lower = loadedUrl.lowercase()
                            if (lower.contains("/i/flow/login") ||
                                lower.contains("/accounts/login")
                            ) {
                                loginWallDetected = true
                            }
                        }
                        if (networkTapJs.isNotEmpty()) {
                            view?.evaluateJavascript(networkTapJs, null)
                        }
                        pageLoaded = true
                    }
                }

                val startTime = System.currentTimeMillis()
                var lastCount = 0
                var stalePolls = 0

                val poller = object : Runnable {
                    override fun run() {
                        if (finished.get()) return
                        val elapsed = System.currentTimeMillis() - startTime
                        val currentNow = synchronized(collectedById) { collectedById.size }

                        // Bail out quickly if redirected to login wall with 0 items
                        if (loginWallDetected && currentNow == 0 && elapsed >= 5000L) {
                            completeNow()
                            return
                        }
                        // ZERO total time or count cap while new items keep arriving!
                        // Only time out if 0 items ever loaded after timeoutMs.
                        if (currentNow == 0 && elapsed >= timeoutMs) {
                            completeNow()
                            return
                        }
                        if (!pageLoaded && elapsed < 3500L) {
                            mainHandler.postDelayed(this, 700L)
                            return
                        }

                        if (networkTapJs.isNotEmpty()) {
                            webView.evaluateJavascript(networkTapJs, null)
                        }
                        webView.evaluateJavascript(buildProfileExtractionJs(platLower, targetHandle)) { rawJs ->
                            if (finished.get()) return@evaluateJavascript
                            runCatching {
                                if (!rawJs.isNullOrBlank() && rawJs != "null") {
                                    val unquoted = if (rawJs.startsWith("\"") && rawJs.endsWith("\"")) {
                                        JSONObject("{\"v\":$rawJs}").getString("v")
                                    } else {
                                        rawJs
                                    }
                                    val json = JSONObject(unquoted)
                                    if (json.optBoolean("loginWall", false)) {
                                        loginWallDetected = true
                                    }
                                    val c = json.optString("creator", "").trim()
                                    if (c.isNotEmpty() && (creatorName.isEmpty() || creatorName.startsWith("MS4w"))) {
                                        creatorName = c
                                    }

                                    val arr = json.optJSONArray("items")
                                    if (arr != null) {
                                        for (i in 0 until arr.length()) {
                                            val obj = arr.optJSONObject(i) ?: continue
                                            val mediaArr = obj.optJSONArray("mediaUrls")
                                            val mediaList = ArrayList<String>()
                                            if (mediaArr != null) {
                                                for (mi in 0 until mediaArr.length()) {
                                                    val mu = mediaArr.optString(mi, "").trim()
                                                    if (mu.startsWith("http")) mediaList.add(mu)
                                                }
                                            }
                                            mergeProfileEntry(
                                                mapOf(
                                                    "id" to obj.optString("id", "").trim(),
                                                    "url" to obj.optString("url", "").trim(),
                                                    "title" to obj.optString("title", "").trim(),
                                                    "thumbnail" to obj.optString("thumbnail", "").trim(),
                                                    "badge" to obj.optString("badge", "").trim(),
                                                    "kind" to obj.optString("kind", "video").trim(),
                                                    "author" to obj.optString("author", creatorName).trim(),
                                                    "mediaUrls" to mediaList,
                                                ),
                                            )
                                        }
                                    }
                                }
                            }

                            val currentCount = synchronized(collectedById) { collectedById.size }
                            if (currentCount > lastCount) {
                                lastCount = currentCount
                                stalePolls = 0
                            } else if (currentCount > 0) {
                                stalePolls++
                            }

                            // Stop ONLY after 6 consecutive scroll cycles (~8.4s) yield zero new items
                            // (true end-of-profile detection with ZERO item count or duration cap!)
                            if (currentCount > 0 && stalePolls >= 6) {
                                completeNow()
                            } else if (loginWallDetected && currentCount == 0 && elapsed >= 5000L) {
                                completeNow()
                            } else {
                                // Smoothly scroll window AND any scrollable inner container (crucial for Douyin!)
                                webView.evaluateJavascript(
                                    """
                                    (function(){
                                      try {
                                        var closeBtns = document.querySelectorAll('[class*="dy-account-close"], .dy-account-close, [aria-label="Close"]');
                                        for (var b = 0; b < closeBtns.length; b++) { try { closeBtns[b].click(); } catch(e){} }
                                        var dy = Math.max(window.innerHeight * 2, 2000);
                                        window.scrollBy(0, dy);
                                        if (document.scrollingElement) document.scrollingElement.scrollTop += dy;
                                        var sc = document.querySelectorAll('main, [data-e2e="user-post-list"], [class*="scroll"]');
                                        for (var i = 0; i < sc.length; i++) {
                                          if (sc[i].scrollHeight > sc[i].clientHeight + 200) sc[i].scrollTop += dy;
                                        }
                                      } catch(e){}
                                    })();
                                    """.trimIndent(),
                                    null,
                                )
                                mainHandler.postDelayed(this, 1400L)
                            }
                        }
                    }
                }

                webView.loadUrl(initialUrl)
                mainHandler.postDelayed(poller, 1800L)
            } catch (t: Throwable) {
                Log.e(TAG, "sniffProfileItems crashed", t)
                cleanup()
                if (finished.compareAndSet(false, true)) {
                    onError("WEBVIEW_ERROR", t.message ?: "Gagal memuat profil")
                }
            }
        }
    }

    private fun normalizeProfileStartUrl(rawUrl: String, platLower: String): String {
        val uri = runCatching { Uri.parse(rawUrl) }.getOrNull() ?: return rawUrl
        val segs = uri.pathSegments.filter { it.isNotBlank() }
        if (platLower == "x") {
            val handle = segs.firstOrNull()?.trimStart('@').orEmpty()
            if (handle.isNotEmpty() && !handle.equals("i", true)) {
                return "https://x.com/$handle/media"
            }
        } else if (platLower == "instagram") {
            val handle = segs.firstOrNull()?.trimStart('@').orEmpty()
            if (handle.isNotEmpty()) {
                val second = segs.getOrNull(1)?.lowercase().orEmpty()
                if (second == "reels") {
                    return "https://www.instagram.com/$handle/reels/"
                }
                return "https://www.instagram.com/$handle/"
            }
        } else if (platLower == "douyin") {
            val secParam = uri.getQueryParameter("sec_uid")?.trim().orEmpty()
            if (secParam.isNotEmpty()) {
                return "https://www.douyin.com/user/$secParam"
            }
            val userIdx = segs.indexOfFirst { it.equals("user", true) }
            if (userIdx >= 0 && userIdx + 1 < segs.size) {
                return "https://www.douyin.com/user/${segs[userIdx + 1]}"
            }
        }
        return rawUrl
    }

    private fun extractHandleFromProfileUrl(rawUrl: String, platLower: String): String {
        val uri = runCatching { Uri.parse(rawUrl) }.getOrNull() ?: return ""
        val segs = uri.pathSegments.filter { it.isNotBlank() }
        return when (platLower) {
            "tiktok" -> segs.firstOrNull()?.trimStart('@').orEmpty()
            "x", "instagram" -> segs.firstOrNull()?.trimStart('@').orEmpty()
            "douyin" -> {
                val secParam = uri.getQueryParameter("sec_uid")?.trim().orEmpty()
                if (secParam.isNotEmpty()) {
                    secParam
                } else {
                    val userIdx = segs.indexOfFirst { it.equals("user", true) }
                    if (userIdx >= 0 && userIdx + 1 < segs.size) segs[userIdx + 1] else ""
                }
            }
            else -> ""
        }
    }

    private fun buildProfileNetworkTapJs(platLower: String): String {
        if (platLower != "x" && platLower != "instagram" && platLower != "douyin" && platLower != "tiktok") {
            return ""
        }
        return """
        (function() {
          try {
            if (window.__adProfTapInstalled) return;
            window.__adProfTapInstalled = true;
            var plat = '$platLower';
            function shouldCapture(u) {
              if (!u) return false;
              var s = String(u).toLowerCase();
              if (plat === 'x') {
                return s.indexOf('/graphql/') !== -1 && (
                  s.indexOf('usermedia') !== -1 ||
                  s.indexOf('usertweets') !== -1 ||
                  s.indexOf('searchtimeline') !== -1
                );
              }
              if (plat === 'instagram') {
                return s.indexOf('/api/v1/feed/user') !== -1 ||
                  s.indexOf('/api/v1/clips/user') !== -1 ||
                  s.indexOf('/api/v1/highlights/') !== -1 ||
                  s.indexOf('/api/v1/feed/reels_media') !== -1 ||
                  s.indexOf('web_profile_info') !== -1 ||
                  s.indexOf('/graphql/query') !== -1 ||
                  s.indexOf('/api/graphql') !== -1;
              }
              if (plat === 'douyin') {
                return s.indexOf('/aweme/v1/web/aweme/post') !== -1 ||
                  s.indexOf('/aweme/v1/web/aweme/favorite') !== -1 ||
                  s.indexOf('/aweme/v1/web/mix/aweme') !== -1 ||
                  s.indexOf('/web/api/v2/aweme/post') !== -1;
              }
              if (plat === 'tiktok') {
                return s.indexOf('/api/post/item_list') !== -1 ||
                  s.indexOf('/api/user/list') !== -1;
              }
              return false;
            }
            var origFetch = window.fetch;
            if (origFetch) {
              window.fetch = function(input, init) {
                var reqUrl = (typeof input === 'string') ? input : (input && input.url ? input.url : '');
                var p = origFetch.apply(this, arguments);
                if (shouldCapture(reqUrl)) {
                  p.then(function(resp) {
                    try {
                      resp.clone().text().then(function(txt) {
                        if (txt && txt.length > 20 && window.__adProfBridge) {
                          window.__adProfBridge.onApiJson(reqUrl, txt);
                        }
                      }).catch(function(){});
                    } catch(e) {}
                  }).catch(function(){});
                }
                return p;
              };
            }
            var origOpen = XMLHttpRequest.prototype.open;
            var origSend = XMLHttpRequest.prototype.send;
            XMLHttpRequest.prototype.open = function(method, url) {
              this.__adUrl = url;
              return origOpen.apply(this, arguments);
            };
            XMLHttpRequest.prototype.send = function() {
              var xhr = this;
              if (shouldCapture(xhr.__adUrl)) {
                xhr.addEventListener('load', function() {
                  try {
                    if (xhr.responseText && xhr.responseText.length > 20 && window.__adProfBridge) {
                      window.__adProfBridge.onApiJson(xhr.__adUrl, xhr.responseText);
                    }
                  } catch(e) {}
                });
              }
              return origSend.apply(this, arguments);
            };
          } catch(e) {}
        })();
        """.trimIndent()
    }

    private fun upgradeTwitterImageToOrig(rawUrl: String): String {
        if (!rawUrl.contains("pbs.twimg.com/media/", ignoreCase = true)) return rawUrl
        return runCatching {
            val uri = Uri.parse(rawUrl)
            val ext = uri.getQueryParameter("format")
                ?: uri.lastPathSegment?.substringAfterLast('.', "")?.takeIf { it.length in 3..4 }
                ?: "jpg"
            val cleanBase = rawUrl.substringBefore('?')
            if (cleanBase.endsWith(".$ext", ignoreCase = true)) {
                "$cleanBase?name=orig"
            } else {
                "$cleanBase?format=$ext&name=orig"
            }
        }.getOrDefault(rawUrl)
    }

    private fun parseXGraphQlJson(rawJson: String, fallbackHandle: String): List<Map<String, Any?>> {
        val out = ArrayList<Map<String, Any?>>()
        val seenIds = HashSet<String>()
        val root = runCatching { JSONObject(rawJson) }.getOrNull() ?: return out

        fun extractBestVideoUrl(mediaObj: JSONObject): String? {
            val variants = mediaObj.optJSONObject("video_info")?.optJSONArray("variants") ?: return null
            var bestUrl: String? = null
            var bestBitrate = -1
            for (i in 0 until variants.length()) {
                val v = variants.optJSONObject(i) ?: continue
                val ct = v.optString("content_type", "")
                val u = v.optString("url", "")
                if (!u.startsWith("http") || !ct.contains("mp4", ignoreCase = true)) continue
                val br = v.optInt("bitrate", 0)
                if (bestUrl == null || br >= bestBitrate) {
                    bestBitrate = br
                    bestUrl = u
                }
            }
            return bestUrl
        }

        fun walk(node: Any?, depth: Int) {
            if (node == null || depth > 24) return
            when (node) {
                is JSONArray -> {
                    for (i in 0 until node.length()) walk(node.opt(i), depth + 1)
                }
                is JSONObject -> {
                    val legacy = node.optJSONObject("legacy")
                    if (legacy != null) {
                        val extEnt = legacy.optJSONObject("extended_entities") ?: legacy.optJSONObject("entities")
                        val mediaArr = extEnt?.optJSONArray("media")
                        val tweetId = node.optString("rest_id", "").ifBlank { legacy.optString("id_str", "") }
                        if (tweetId.isNotBlank() && mediaArr != null && mediaArr.length() > 0 && seenIds.add(tweetId)) {
                            val userRes = node.optJSONObject("core")
                                ?.optJSONObject("user_results")
                                ?.optJSONObject("result")
                            val screenName = userRes?.optJSONObject("core")?.optString("screen_name", "")
                                ?.takeIf { it.isNotBlank() }
                                ?: userRes?.optJSONObject("legacy")?.optString("screen_name", "")
                                    ?.takeIf { it.isNotBlank() }
                                ?: fallbackHandle.ifBlank { "x" }

                            val rawText = legacy.optString("full_text", "")
                                .replace(Regex("https://t\\.co/\\S+"), "")
                                .replace(Regex("\\s+"), " ")
                                .trim()
                            val mediaUrls = ArrayList<String>()
                            var thumb = ""
                            var photoCount = 0
                            var videoCount = 0
                            var gifCount = 0
                            var durMs = 0

                            for (mIdx in 0 until mediaArr.length()) {
                                val m = mediaArr.optJSONObject(mIdx) ?: continue
                                val mType = m.optString("type", "").lowercase()
                                val mThumb = m.optString("media_url_https", "")
                                if (thumb.isEmpty() && mThumb.startsWith("http")) thumb = mThumb

                                when (mType) {
                                    "photo" -> {
                                        if (mThumb.startsWith("http")) {
                                            mediaUrls.add(upgradeTwitterImageToOrig(mThumb))
                                            photoCount++
                                        }
                                    }
                                    "video" -> {
                                        val bestVid = extractBestVideoUrl(m)
                                        if (bestVid != null) {
                                            mediaUrls.add(bestVid)
                                            videoCount++
                                            val d = m.optJSONObject("video_info")?.optInt("duration_millis", 0) ?: 0
                                            if (d > durMs) durMs = d
                                        }
                                    }
                                    "animated_gif" -> {
                                        val bestGif = extractBestVideoUrl(m)
                                        if (bestGif != null) {
                                            mediaUrls.add(bestGif)
                                            gifCount++
                                        }
                                    }
                                }
                            }

                            if (mediaUrls.isNotEmpty()) {
                                val hasVid = videoCount > 0 || gifCount > 0
                                val badge = when {
                                    photoCount > 0 && hasVid -> "${photoCount}F+${videoCount + gifCount}V"
                                    gifCount > 0 && videoCount == 0 -> "GIF"
                                    videoCount > 0 -> {
                                        val sec = durMs / 1000
                                        if (sec > 0) {
                                            val mm = sec / 60
                                            val ss = sec % 60
                                            String.format("%d:%02d", mm, ss)
                                        } else {
                                            if (videoCount > 1) "$videoCount Video" else "Video"
                                        }
                                    }
                                    photoCount > 1 -> "$photoCount Foto"
                                    else -> "Foto"
                                }
                                out.add(
                                    mapOf(
                                        "id" to tweetId,
                                        "url" to "https://x.com/$screenName/status/$tweetId",
                                        "title" to (if (rawText.isNotEmpty()) rawText else "Post X @$screenName ($tweetId)"),
                                        "thumbnail" to thumb,
                                        "badge" to badge,
                                        "kind" to (if (hasVid) "video" else "image"),
                                        "author" to screenName,
                                        "mediaUrls" to mediaUrls,
                                    ),
                                )
                            }
                        }
                    }
                    val iter = node.keys()
                    while (iter.hasNext()) {
                        val k = iter.next()
                        if (k == "extensions" || k == "clientEventInfo") continue
                        walk(node.opt(k), depth + 1)
                    }
                }
            }
        }

        walk(root, 0)
        return out
    }

    private fun parseInstagramApiJson(rawJson: String, fallbackHandle: String): List<Map<String, Any?>> {
        val out = ArrayList<Map<String, Any?>>()
        val seenCodes = HashSet<String>()
        val root = runCatching { JSONObject(rawJson) }.getOrNull() ?: return out

        fun bestCandidate(imgObj: JSONObject?): String {
            val cands = imgObj?.optJSONArray("candidates") ?: return ""
            var best = ""
            var bestArea = -1
            for (i in 0 until cands.length()) {
                val c = cands.optJSONObject(i) ?: continue
                val u = c.optString("url", "")
                if (!u.startsWith("http")) continue
                val area = c.optInt("width", 0) * c.optInt("height", 0)
                if (best.isEmpty() || area > bestArea) {
                    bestArea = area
                    best = u
                }
            }
            return best
        }

        fun bestVideo(vArr: JSONArray?): String {
            if (vArr == null) return ""
            var best = ""
            var bestW = -1
            for (i in 0 until vArr.length()) {
                val v = vArr.optJSONObject(i) ?: continue
                val u = v.optString("url", "")
                if (!u.startsWith("http")) continue
                val w = v.optInt("width", 0)
                if (best.isEmpty() || w > bestW) {
                    bestW = w
                    best = u
                }
            }
            return best
        }

        fun walk(node: Any?, depth: Int) {
            if (node == null || depth > 22) return
            when (node) {
                is JSONArray -> {
                    for (i in 0 until node.length()) walk(node.opt(i), depth + 1)
                }
                is JSONObject -> {
                    // Format A: Instagram v1/xdt media item (`code` + `media_type` / `image_versions2` / `carousel_media`)
                    val code = node.optString("code", "").ifBlank { node.optString("shortcode", "") }
                    val hasV1Media = code.length in 5..30 && (
                        node.has("media_type") ||
                            node.has("carousel_media") ||
                            node.has("image_versions2") ||
                            node.has("video_versions") ||
                            node.has("video_url") ||
                            node.has("display_url") ||
                            node.has("edge_sidecar_to_children")
                        )
                    if (hasV1Media && seenCodes.add(code)) {
                        val user = node.optJSONObject("user")?.optString("username", "")
                            ?.takeIf { it.isNotBlank() }
                            ?: node.optJSONObject("owner")?.optString("username", "")
                                ?.takeIf { it.isNotBlank() }
                            ?: fallbackHandle.ifBlank { "Instagram" }
                        val caption = node.optJSONObject("caption")?.optString("text", "")
                            ?.trim().orEmpty().ifEmpty {
                                node.optJSONObject("edge_media_to_caption")
                                    ?.optJSONArray("edges")
                                    ?.optJSONObject(0)
                                    ?.optJSONObject("node")
                                    ?.optString("text", "")
                                    ?.trim().orEmpty()
                            }

                        val mediaUrls = ArrayList<String>()
                        var thumb = bestCandidate(node.optJSONObject("image_versions2"))
                            .ifEmpty { node.optString("display_url", "") }
                            .ifEmpty { node.optString("thumbnail_src", "") }
                        var photoCount = 0
                        var videoCount = 0

                        val carousel = node.optJSONArray("carousel_media")
                        val sidecar = node.optJSONObject("edge_sidecar_to_children")?.optJSONArray("edges")
                        if (carousel != null && carousel.length() > 0) {
                            for (ci in 0 until carousel.length()) {
                                val slide = carousel.optJSONObject(ci) ?: continue
                                val sv = bestVideo(slide.optJSONArray("video_versions"))
                                val si = bestCandidate(slide.optJSONObject("image_versions2"))
                                if (thumb.isEmpty() && si.isNotEmpty()) thumb = si
                                if (sv.isNotEmpty()) {
                                    mediaUrls.add(sv)
                                    videoCount++
                                } else if (si.isNotEmpty()) {
                                    mediaUrls.add(si)
                                    photoCount++
                                }
                            }
                        } else if (sidecar != null && sidecar.length() > 0) {
                            for (ci in 0 until sidecar.length()) {
                                val sn = sidecar.optJSONObject(ci)?.optJSONObject("node") ?: continue
                                val sv = sn.optString("video_url", "")
                                val si = sn.optString("display_url", "")
                                if (thumb.isEmpty() && si.isNotEmpty()) thumb = si
                                if (sn.optBoolean("is_video", false) && sv.startsWith("http")) {
                                    mediaUrls.add(sv)
                                    videoCount++
                                } else if (si.startsWith("http")) {
                                    mediaUrls.add(si)
                                    photoCount++
                                }
                            }
                        } else {
                            val vUrl = bestVideo(node.optJSONArray("video_versions"))
                                .ifEmpty { node.optString("video_url", "") }
                            val isVid = node.optInt("media_type", 0) == 2 ||
                                node.optBoolean("is_video", false) ||
                                vUrl.startsWith("http")
                            if (isVid) {
                                if (vUrl.startsWith("http")) mediaUrls.add(vUrl)
                                videoCount++
                            } else if (thumb.startsWith("http")) {
                                mediaUrls.add(thumb)
                                photoCount++
                            }
                        }

                        val isReel = node.optString("product_type", "").equals("clips", true) ||
                            (videoCount > 0 && photoCount == 0 && carousel == null && sidecar == null)
                        val postPath = if (isReel) "reel" else "p"
                        val totalSlides = photoCount + videoCount
                        val badge = when {
                            totalSlides > 1 -> "$totalSlides Slide"
                            isReel -> "Reel"
                            videoCount > 0 -> "Video"
                            else -> "Foto"
                        }
                        if (thumb.startsWith("http") || mediaUrls.isNotEmpty()) {
                            out.add(
                                mapOf(
                                    "id" to code,
                                    "url" to "https://www.instagram.com/$postPath/$code/",
                                    "title" to (if (caption.isNotEmpty()) caption else "Instagram_$code"),
                                    "thumbnail" to thumb,
                                    "badge" to badge,
                                    "kind" to (if (videoCount > 0 && photoCount == 0) "video" else "image"),
                                    "author" to user,
                                    "mediaUrls" to mediaUrls,
                                ),
                            )
                        }
                    }

                    val iter = node.keys()
                    while (iter.hasNext()) {
                        val k = iter.next()
                        if (k == "extensions" || k == "rsrcMap" || k == "styles") continue
                        walk(node.opt(k), depth + 1)
                    }
                }
            }
        }

        walk(root, 0)
        return out
    }

    /**
     * Parses Douyin `/aweme/v1/web/aweme/post/` (and SSR `RENDER_DATA`) JSON
     * supporting BOTH mixed no-watermark videos AND multi-photo slideshows/notes!
     */
    private fun parseDouyinProfileJson(rawJson: String, fallbackHandle: String): List<Map<String, Any?>> {
        val out = ArrayList<Map<String, Any?>>()
        val seenIds = HashSet<String>()
        val root = runCatching { JSONObject(rawJson) }.getOrNull() ?: return out

        fun firstHttpUrl(urlObj: JSONObject?): String {
            val arr = urlObj?.optJSONArray("url_list") ?: return ""
            for (i in 0 until arr.length()) {
                val u = arr.optString(i, "").trim()
                if (u.startsWith("http")) return u.replaceFirst("http://", "https://")
            }
            return ""
        }

        fun pickBestPhoto(urlArr: JSONArray?): String {
            if (urlArr == null) return ""
            var fallback = ""
            for (i in 0 until urlArr.length()) {
                val u = urlArr.optString(i, "").trim()
                if (!u.startsWith("http")) continue
                val https = u.replaceFirst("http://", "https://")
                if (fallback.isEmpty()) fallback = https
                if (https.contains(".jpeg", true) || https.contains(".jpg", true) || https.contains(".png", true)) {
                    return https
                }
            }
            return fallback
        }

        fun pickBestDouyinVideo(videoObj: JSONObject?): String {
            if (videoObj == null) return ""
            val bitRates = videoObj.optJSONArray("bit_rate")
            if (bitRates != null && bitRates.length() > 0) {
                var bestUrl = ""
                var bestScore = -1L
                for (i in 0 until bitRates.length()) {
                    val br = bitRates.optJSONObject(i) ?: continue
                    val u = firstHttpUrl(br.optJSONObject("play_addr"))
                    if (u.isEmpty()) continue
                    val score = br.optLong("bit_rate", 0L)
                    if (bestUrl.isEmpty() || score > bestScore) {
                        bestScore = score
                        bestUrl = u
                    }
                }
                if (bestUrl.isNotEmpty()) return normalizeVideoUrl(bestUrl, "douyin")
            }
            val direct = firstHttpUrl(videoObj.optJSONObject("play_addr"))
            return if (direct.isNotEmpty()) normalizeVideoUrl(direct, "douyin") else ""
        }

        fun processAweme(aweme: JSONObject) {
            val awemeId = aweme.optString("aweme_id", "").trim()
            if (awemeId.length < 10 || !seenIds.add(awemeId)) return
            val desc = aweme.optString("desc", "").replace(Regex("\\s+"), " ").trim()
            val authorObj = aweme.optJSONObject("author")
            val author = authorObj?.optString("nickname", "")?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?: fallbackHandle.ifBlank { "Douyin" }

            val videoObj = aweme.optJSONObject("video")
            var thumb = firstHttpUrl(videoObj?.optJSONObject("origin_cover"))
                .ifEmpty { firstHttpUrl(videoObj?.optJSONObject("cover")) }

            val imagesArr = aweme.optJSONArray("images")
            if (imagesArr != null && imagesArr.length() > 0) {
                val photoUrls = ArrayList<String>()
                for (ii in 0 until imagesArr.length()) {
                    val imgObj = imagesArr.optJSONObject(ii) ?: continue
                    val best = pickBestPhoto(imgObj.optJSONArray("url_list"))
                    if (best.isNotEmpty()) photoUrls.add(best)
                }
                if (photoUrls.isNotEmpty()) {
                    if (thumb.isEmpty()) thumb = photoUrls.first()
                    out.add(
                        mapOf(
                            "id" to awemeId,
                            "url" to "https://www.douyin.com/note/$awemeId",
                            "title" to (if (desc.isNotEmpty()) desc else "Douyin_$awemeId"),
                            "thumbnail" to thumb,
                            "badge" to (if (photoUrls.size > 1) "${photoUrls.size} Foto" else "Foto"),
                            "kind" to "image",
                            "author" to author,
                            "mediaUrls" to photoUrls,
                        ),
                    )
                    return
                }
            }

            val videoUrl = pickBestDouyinVideo(videoObj)
            val durMs = aweme.optInt("duration", 0).takeIf { it > 0 }
                ?: videoObj?.optInt("duration", 0) ?: 0
            val durSec = if (durMs > 1000) durMs / 1000 else durMs
            val badge = if (durSec > 0) {
                String.format("%d:%02d", durSec / 60, durSec % 60)
            } else {
                "Video"
            }
            if (videoUrl.isNotEmpty() || thumb.isNotEmpty()) {
                out.add(
                    mapOf(
                        "id" to awemeId,
                        "url" to "https://www.douyin.com/video/$awemeId",
                        "title" to (if (desc.isNotEmpty()) desc else "Douyin_$awemeId"),
                        "thumbnail" to thumb,
                        "badge" to badge,
                        "kind" to "video",
                        "author" to author,
                        "mediaUrls" to (if (videoUrl.isNotEmpty()) listOf(videoUrl) else emptyList<String>()),
                    ),
                )
            }
        }

        fun walk(node: Any?, depth: Int) {
            if (node == null || depth > 14) return
            when (node) {
                is JSONArray -> {
                    for (i in 0 until node.length()) walk(node.opt(i), depth + 1)
                }
                is JSONObject -> {
                    if (node.has("aweme_id") && (node.has("video") || node.has("images"))) {
                        processAweme(node)
                        return
                    }
                    val list = node.optJSONArray("aweme_list")
                    if (list != null) {
                        for (i in 0 until list.length()) {
                            list.optJSONObject(i)?.let { processAweme(it) }
                        }
                    }
                    val iter = node.keys()
                    while (iter.hasNext()) {
                        val k = iter.next()
                        if (k == "aweme_list" || k == "extra" || k == "log_pb") continue
                        walk(node.opt(k), depth + 1)
                    }
                }
            }
        }

        walk(root, 0)
        return out
    }

    /**
     * Parses TikTok `/api/post/item_list/` JSON responses capturing BOTH videos
     * AND mixed multi-photo slideshows (`imagePost.images`) with zero cap!
     */
    private fun parseTikTokApiJson(rawJson: String, fallbackHandle: String): List<Map<String, Any?>> {
        val out = ArrayList<Map<String, Any?>>()
        val seenIds = HashSet<String>()
        val root = runCatching { JSONObject(rawJson) }.getOrNull() ?: return out
        val itemList = root.optJSONArray("itemList") ?: return out

        for (i in 0 until itemList.length()) {
            val item = itemList.optJSONObject(i) ?: continue
            val id = item.optString("id", "").trim()
            if (id.length < 10 || !seenIds.add(id)) continue

            val authorObj = item.optJSONObject("author")
            val uniqueId = authorObj?.optString("uniqueId", "")?.trim()
                ?.takeIf { it.isNotEmpty() }
                ?: fallbackHandle.ifBlank { "tiktok" }
            val desc = item.optString("desc", "").replace(Regex("\\s+"), " ").trim()
            val videoObj = item.optJSONObject("video")
            var thumb = videoObj?.optString("cover", "").orEmpty()
                .ifEmpty { videoObj?.optString("originCover", "").orEmpty() }

            val imagePost = item.optJSONObject("imagePost")
            val imgArr = imagePost?.optJSONArray("images")
            if (imgArr != null && imgArr.length() > 0) {
                val photoUrls = ArrayList<String>()
                for (ii in 0 until imgArr.length()) {
                    val imgObj = imgArr.optJSONObject(ii) ?: continue
                    val uList = imgObj.optJSONObject("imageURL")?.optJSONArray("urlList")
                    if (uList != null && uList.length() > 0) {
                        val u = uList.optString(0, "").trim()
                        if (u.startsWith("http")) photoUrls.add(u)
                    }
                }
                if (thumb.isEmpty() && photoUrls.isNotEmpty()) thumb = photoUrls.first()
                out.add(
                    mapOf(
                        "id" to id,
                        "url" to "https://www.tiktok.com/@$uniqueId/photo/$id",
                        "title" to (if (desc.isNotEmpty()) desc else "TikTok_$id"),
                        "thumbnail" to thumb,
                        "badge" to (if (photoUrls.size > 1) "${photoUrls.size} Foto" else "Foto"),
                        "kind" to "image",
                        "author" to uniqueId,
                        "mediaUrls" to photoUrls,
                    ),
                )
            } else {
                val dur = videoObj?.optInt("duration", 0) ?: 0
                val badge = if (dur > 0) "${dur}s" else "Video"
                out.add(
                    mapOf(
                        "id" to id,
                        "url" to "https://www.tiktok.com/@$uniqueId/video/$id",
                        "title" to (if (desc.isNotEmpty()) desc else "TikTok_$id"),
                        "thumbnail" to thumb,
                        "badge" to badge,
                        "kind" to "video",
                        "author" to uniqueId,
                        "mediaUrls" to emptyList<String>(),
                    ),
                )
            }
        }
        return out
    }

    private fun buildProfileExtractionJs(platform: String, handleHint: String): String {
        val platLower = platform.lowercase()
        val safeHint = handleHint.replace("'", "")
        return """
        (function() {
          try {
            var platform = '$platLower';
            var creator = '$safeHint';
            var byId = {};
            var loginWall = false;

            var locLower = (location.href || '').toLowerCase();
            if (locLower.indexOf('/i/flow/login') !== -1 || locLower.indexOf('/accounts/login') !== -1) {
              loginWall = true;
            }

            function addItem(id, url, title, thumb, badge, kind, author, mediaUrls) {
              if (!id || !url) return;
              var mArr = Array.isArray(mediaUrls) ? mediaUrls.filter(function(u){ return u && u.indexOf('http') === 0; }) : [];
              var prev = byId[id];
              if (!prev || (!prev.thumbnail && thumb) || (mArr.length > (prev.mediaUrls ? prev.mediaUrls.length : 0))) {
                byId[id] = {
                  id: String(id),
                  url: String(url),
                  title: String(title || ''),
                  thumbnail: String(thumb || (prev ? prev.thumbnail : '') || ''),
                  badge: String(badge || (prev ? prev.badge : '') || ''),
                  kind: String(kind || 'video'),
                  author: String(author || creator || ''),
                  mediaUrls: mArr.length > 0 ? mArr : (prev ? prev.mediaUrls : [])
                };
              }
            }

            function upgradeXImg(src) {
              if (!src || src.indexOf('pbs.twimg.com/media/') === -1) return src;
              var base = src.split('?')[0];
              var fmtMatch = src.match(/[?&]format=([a-z0-9]+)/i);
              var fmt = fmtMatch ? fmtMatch[1] : 'jpg';
              if (base.toLowerCase().endsWith('.' + fmt.toLowerCase())) return base + '?name=orig';
              return base + '?format=' + fmt + '&name=orig';
            }

            if (platform === 'tiktok') {
              var pathMatch = location.pathname.match(/\/@([^\/?#]+)/);
              if (pathMatch && pathMatch[1]) creator = pathMatch[1];

              try {
                var el = document.getElementById('__UNIVERSAL_DATA_FOR_REHYDRATION__') || document.getElementById('SIGI_STATE');
                if (el && el.textContent) {
                  var data = JSON.parse(el.textContent);
                  function scanTk(node, depth) {
                    if (!node || depth > 10) return;
                    if (Array.isArray(node)) {
                      for (var i = 0; i < node.length; i++) scanTk(node[i], depth + 1);
                      return;
                    }
                    if (typeof node !== 'object') return;
                    if (node.id && (node.video || node.imagePost) && (node.desc !== undefined || node.author)) {
                      var uid = (node.author && (node.author.uniqueId || node.author.nickname)) || creator || 'tiktok';
                      if (!creator && uid) creator = uid;
                      var isPhoto = !!node.imagePost;
                      var itemUrl = 'https://www.tiktok.com/@' + uid + (isPhoto ? '/photo/' : '/video/') + node.id;
                      var thumb = (node.video && (node.video.cover || node.video.originCover || node.video.dynamicCover)) || '';
                      var dur = (node.video && node.video.duration) ? (node.video.duration + 's') : (isPhoto ? 'Foto' : 'Video');
                      addItem(node.id, itemUrl, node.desc || ('TikTok_' + node.id), thumb, dur, isPhoto ? 'image' : 'video', uid, []);
                    }
                    var ks = Object.keys(node);
                    for (var k = 0; k < ks.length; k++) {
                      var c = node[ks[k]];
                      if (c && typeof c === 'object') scanTk(c, depth + 1);
                    }
                  }
                  scanTk(data, 0);
                }
              } catch (e) {}

              var anchors = document.querySelectorAll('a[href*="/video/"], a[href*="/photo/"]');
              for (var i = 0; i < anchors.length; i++) {
                var a = anchors[i];
                var href = a.href || '';
                var m = href.match(/\/@([^\/?#]+)\/(video|photo)\/(\d+)/);
                if (!m) continue;
                var u = m[1];
                var kindStr = m[2];
                var vidId = m[3];
                if (!creator) creator = u;
                var img = a.querySelector('img');
                var thumb = (img && (img.currentSrc || img.src)) || '';
                var alt = (img && img.alt) || a.getAttribute('title') || a.innerText || ('TikTok_' + vidId);
                alt = alt.replace(/\s+/g, ' ').trim();
                var cleanHref = 'https://www.tiktok.com/@' + u + '/' + kindStr + '/' + vidId;
                addItem(vidId, cleanHref, alt, thumb, kindStr === 'photo' ? 'Foto' : 'Video', kindStr === 'photo' ? 'image' : 'video', u, []);
              }
            } else if (platform === 'instagram') {
              var igMatch = location.pathname.match(/^\/([^\/?#]+)/);
              if (igMatch && igMatch[1] && igMatch[1] !== 'accounts' && igMatch[1] !== 'p' && igMatch[1] !== 'reel') {
                creator = igMatch[1];
              }
              // Forward any hydrated profile JSON blocks directly to Kotlin parser
              if (!window.__adIgScriptsSent && window.__adProfBridge) {
                window.__adIgScriptsSent = true;
                var scripts = document.querySelectorAll('script[type="application/json"]');
                for (var si = 0; si < scripts.length; si++) {
                  var st = scripts[si].textContent || '';
                  if (st.indexOf('xdt_api__v1__feed__user_timeline') !== -1 ||
                      st.indexOf('xdt_api__v1__clips__user') !== -1 ||
                      st.indexOf('edge_owner_to_timeline_media') !== -1 ||
                      st.indexOf('carousel_media') !== -1 ||
                      st.indexOf('video_versions') !== -1) {
                    try { window.__adProfBridge.onApiJson('dom_script_' + si, st); } catch(e) {}
                  }
                }
              }
              // DOM fallback for ALL grid posts (/p/ photos & carousels AND /reel/ videos)
              var igLinks = document.querySelectorAll('a[href*="/p/"], a[href*="/reel/"]');
              for (var j = 0; j < igLinks.length; j++) {
                var la = igLinks[j];
                var hm = (la.href || '').match(/\/(reel|p)\/([A-Za-z0-9_-]{5,30})/);
                if (!hm) continue;
                var seg = hm[1];
                var code = hm[2];
                var im = la.querySelector('img');
                var th = (im && (im.currentSrc || im.src)) || '';
                var tit = (im && im.alt) || ('Instagram_' + code);
                var isCarouselSvg = !!la.querySelector('svg[aria-label*="Carousel"], svg[aria-label*="carousel"], svg[aria-label*="Slide"], svg[aria-label*="slide"]');
                var isReel = seg === 'reel' || !!la.querySelector('svg[aria-label*="Reel"], svg[aria-label*="Clip"], svg[aria-label*="Video"]');
                var badge = isReel ? 'Reel' : (isCarouselSvg ? 'Carousel' : 'Foto');
                var kind = isReel ? 'video' : 'image';
                addItem(code, 'https://www.instagram.com/' + seg + '/' + code + '/', tit, th, badge, kind, creator, []);
              }
            } else if (platform === 'x') {
              // DOM fallback on x.com/<user>/media grid & tweets (captures thumbnails + original photo URLs!)
              var xLinks = document.querySelectorAll('a[href*="/status/"]');
              for (var x = 0; x < xLinks.length; x++) {
                var xa = xLinks[x];
                var xm = (xa.href || '').match(/\/([^\/?#]+)\/status\/(\d+)(?:\/(photo|video)\/(\d+))?/);
                if (!xm) continue;
                var xUser = xm[1];
                var xId = xm[2];
                var xMediaSeg = xm[3] || '';
                if (!creator && xUser !== 'i') creator = xUser;
                var xImg = xa.querySelector('img[src*="pbs.twimg.com/media/"], img[src*="pbs.twimg.com/ext_tw_video_thumb/"], img[src*="pbs.twimg.com/amplify_video_thumb/"], img[src*="pbs.twimg.com/tweet_video_thumb/"]');
                var rawThumb = (xImg && (xImg.currentSrc || xImg.src)) || '';
                var isVidThumb = rawThumb.indexOf('video_thumb') !== -1 || xMediaSeg === 'video' || !!xa.querySelector('svg[aria-label*="Play"], [data-testid="videoPlayer"]');
                var isMediaItem = rawThumb.length > 0 || xMediaSeg === 'photo' || xMediaSeg === 'video';
                if (!isMediaItem) continue;
                var mUrls = (!isVidThumb && rawThumb.indexOf('pbs.twimg.com/media/') !== -1) ? [upgradeXImg(rawThumb)] : [];
                var xKind = isVidThumb ? 'video' : 'image';
                var xBadge = isVidThumb ? 'Video' : 'Foto';
                addItem(xId, 'https://x.com/' + xUser + '/status/' + xId, 'Post X @' + xUser + ' (' + xId + ')', rawThumb, xBadge, xKind, xUser, mUrls);
              }
            } else if (platform === 'douyin') {
              // Extract Douyin display nickname if present on page
              var h1 = document.querySelector('h1, [data-e2e="user-info"] h1, [data-e2e="user-info"] span');
              if (h1 && h1.innerText && h1.innerText.trim().length > 0 && h1.innerText.trim().length < 50) {
                creator = h1.innerText.trim();
              }
              // Forward SSR RENDER_DATA JSON if present
              if (!window.__adDyRenderSent && window.__adProfBridge) {
                window.__adDyRenderSent = true;
                try {
                  var rdEl = document.getElementById('RENDER_DATA');
                  if (rdEl && rdEl.textContent) {
                    var decodedRd = decodeURIComponent(rdEl.textContent);
                    window.__adProfBridge.onApiJson('douyin_render_data', decodedRd);
                  }
                } catch(e) {}
              }
              // DOM fallback for Douyin video & note (photo slideshow) links
              var dyLinks = document.querySelectorAll('a[href*="/video/"], a[href*="/note/"]');
              for (var d = 0; d < dyLinks.length; d++) {
                var da = dyLinks[d];
                var dm = (da.href || '').match(/\/(video|note)\/(\d{15,22})/);
                if (!dm) continue;
                var dType = dm[1];
                var dId = dm[2];
                var dImg = da.querySelector('img');
                var dThumb = (dImg && (dImg.currentSrc || dImg.src)) || '';
                var dAlt = (dImg && dImg.alt) || da.getAttribute('title') || (da.innerText || '').replace(/\s+/g, ' ').trim();
                var isNote = dType === 'note' || (da.innerText && da.innerText.indexOf('图文') !== -1);
                addItem(
                  dId,
                  'https://www.douyin.com/' + (isNote ? 'note/' : 'video/') + dId,
                  dAlt || ('Douyin_' + dId),
                  dThumb,
                  isNote ? 'Foto' : 'Video',
                  isNote ? 'image' : 'video',
                  creator || 'Douyin',
                  []
                );
              }
            }

            var out = [];
            var ids = Object.keys(byId);
            for (var n = 0; n < ids.length; n++) out.push(byId[ids[n]]);
            return JSON.stringify({ creator: creator, items: out, loginWall: loginWall });
          } catch (err) {
            return JSON.stringify({ creator: '', items: [], loginWall: false });
          }
        })();
        """.trimIndent()
    }

    @SuppressLint("SetJavaScriptEnabled")
    fun openLoginDialog(
        activity: Activity,
        platform: String,
        onDone: (Map<String, Any?>) -> Unit,
    ) {
        mainHandler.post {
            val platLower = platform.lowercase()
            val isX = platLower == "x" || platLower == "twitter"
            val targetUrl = when (platLower) {
                "douyin" -> "https://www.douyin.com/"
                "tiktok" -> "https://www.tiktok.com/login"
                "facebook" -> "https://m.facebook.com/login/"
                "pixiv" -> "https://accounts.pixiv.net/login"
                "x", "twitter" -> "https://x.com/login"
                else -> "https://www.instagram.com/accounts/login/"
            }
            val label = when (platLower) {
                "douyin" -> "Login Douyin"
                "tiktok" -> "Login TikTok"
                "facebook" -> "Login Facebook"
                "pixiv" -> "Login Pixiv (R-18 & Member)"
                "x", "twitter" -> "Login X (Twitter)"
                else -> "Login Instagram"
            }

            val completed = AtomicBoolean(false)
            val dialog = Dialog(activity, android.R.style.Theme_DeviceDefault_NoActionBar_Fullscreen)
            val webView = WebView(activity)
            val webContainer = FrameLayout(activity)
            var activePopupOverlay: ViewGroup? = null
            var activePopupWebView: WebView? = null
            var blankRecoveryCount = 0

            val cookieManager = CookieManager.getInstance()
            cookieManager.setAcceptCookie(true)
            cookieManager.setAcceptThirdPartyCookies(webView, true)

            fun applyLoginWebSettings(wv: WebView) {
                wv.setBackgroundColor(Color.parseColor("#090D16"))
                wv.settings.apply {
                    javaScriptEnabled = true
                    domStorageEnabled = true
                    databaseEnabled = true
                    loadsImagesAutomatically = true
                    useWideViewPort = true
                    loadWithOverviewMode = true
                    javaScriptCanOpenWindowsAutomatically = true
                    setSupportMultipleWindows(true)
                    cacheMode = WebSettings.LOAD_DEFAULT
                    userAgentString = MOBILE_ANDROID_UA
                    mixedContentMode = WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
                }
                cookieManager.setAcceptThirdPartyCookies(wv, true)
            }

            applyLoginWebSettings(webView)

            val root = LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                setBackgroundColor(Color.parseColor("#090D16"))
            }

            val topBar = LinearLayout(activity).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(28, 24, 20, 20)
                setBackgroundColor(Color.parseColor("#111827"))
            }

            val titleCol = LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            }

            val titleView = TextView(activity).apply {
                text = label
                setTextColor(Color.WHITE)
                textSize = 15.5f
            }

            val statusView = TextView(activity).apply {
                text = if (isX) {
                    "Disarankan login pakai Email/Username & Password X"
                } else {
                    "Masuk ke akun lalu ketuk Selesai & Simpan"
                }
                setTextColor(Color.parseColor("#94A3B8"))
                textSize = 11.5f
            }
            titleCol.addView(titleView)
            titleCol.addView(statusView)

            val reloadBtn = Button(activity).apply {
                text = "Muat Ulang"
                setTextColor(Color.parseColor("#E2E8F0"))
                setBackgroundColor(Color.parseColor("#1E293B"))
                textSize = 12f
                setPadding(20, 12, 20, 12)
            }

            val doneBtn = Button(activity).apply {
                text = "Selesai & Simpan"
                setTextColor(Color.WHITE)
                setBackgroundColor(Color.parseColor("#0284C7"))
                textSize = 12.5f
                setPadding(24, 12, 24, 12)
            }

            fun closePopupOverlay() {
                activePopupWebView?.let { pwv ->
                    runCatching {
                        pwv.stopLoading()
                        pwv.webViewClient = WebViewClient()
                        pwv.webChromeClient = null
                        pwv.destroy()
                    }
                }
                activePopupOverlay?.let { overlay ->
                    runCatching { webContainer.removeView(overlay) }
                }
                activePopupWebView = null
                activePopupOverlay = null
            }

            fun updateSessionUi(): Boolean {
                runCatching { cookieManager.flush() }
                if (isX) syncXDomainCookies()
                val loggedIn = hasPlatformCookies(platform)
                if (loggedIn) {
                    statusView.text = "Sesi terdeteksi — ketuk Simpan Sesi"
                    statusView.setTextColor(Color.parseColor("#4ADE80"))
                    doneBtn.text = "Simpan Sesi"
                    doneBtn.setBackgroundColor(Color.parseColor("#16A34A"))
                }
                return loggedIn
            }

            val sessionPoller = object : Runnable {
                override fun run() {
                    if (completed.get() || !dialog.isShowing) return
                    updateSessionUi()
                    mainHandler.postDelayed(this, 1200L)
                }
            }

            fun finishDialog() {
                if (!completed.compareAndSet(false, true)) return
                mainHandler.removeCallbacks(sessionPoller)
                runCatching { cookieManager.flush() }
                if (isX) syncXDomainCookies()
                val cookieFile = exportAllCookiesToNetscapeFile()
                val hasCookies = hasPlatformCookies(platform)
                closePopupOverlay()
                runCatching {
                    webView.stopLoading()
                    webView.webViewClient = WebViewClient()
                    webView.webChromeClient = null
                    webView.destroy()
                }
                runCatching {
                    if (dialog.isShowing) dialog.dismiss()
                }
                onDone(
                    mapOf(
                        "saved" to hasCookies,
                        "cookiesPath" to (cookieFile?.absolutePath ?: ""),
                    ),
                )
            }

            reloadBtn.setOnClickListener {
                if (isX) {
                    val logged = updateSessionUi()
                    val current = webView.url.orEmpty().lowercase()
                    if (logged || current.isBlank() || current == "about:blank" || current.contains("/x/migrate")) {
                        webView.loadUrl("https://x.com/home")
                    } else {
                        webView.reload()
                    }
                } else {
                    webView.reload()
                }
            }

            doneBtn.setOnClickListener { finishDialog() }

            // Handle OAuth popups (Google / Apple Sign-In, X 2FA) preserving window.opener!
            webView.webChromeClient = object : WebChromeClient() {
                override fun onCreateWindow(
                    view: WebView?,
                    isDialog: Boolean,
                    isUserGesture: Boolean,
                    resultMsg: Message?,
                ): Boolean {
                    val transport = resultMsg?.obj as? WebView.WebViewTransport ?: return false
                    closePopupOverlay()

                    val popupWv = WebView(activity)
                    applyLoginWebSettings(popupWv)

                    val popupOverlay = LinearLayout(activity).apply {
                        orientation = LinearLayout.VERTICAL
                        setBackgroundColor(Color.parseColor("#090D16"))
                    }
                    val popupBar = LinearLayout(activity).apply {
                        orientation = LinearLayout.HORIZONTAL
                        gravity = Gravity.CENTER_VERTICAL
                        setPadding(24, 14, 18, 14)
                        setBackgroundColor(Color.parseColor("#1E293B"))
                    }
                    val popupTitle = TextView(activity).apply {
                        text = "Verifikasi Login"
                        setTextColor(Color.WHITE)
                        textSize = 13.5f
                        layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
                    }
                    val popupCloseBtn = Button(activity).apply {
                        text = "Tutup"
                        setTextColor(Color.WHITE)
                        setBackgroundColor(Color.parseColor("#475569"))
                        textSize = 12f
                        setOnClickListener {
                            closePopupOverlay()
                            updateSessionUi()
                        }
                    }
                    popupBar.addView(popupTitle)
                    popupBar.addView(popupCloseBtn)
                    popupOverlay.addView(
                        popupBar,
                        LinearLayout.LayoutParams(
                            ViewGroup.LayoutParams.MATCH_PARENT,
                            ViewGroup.LayoutParams.WRAP_CONTENT,
                        ),
                    )
                    popupOverlay.addView(
                        popupWv,
                        LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f),
                    )

                    popupWv.webChromeClient = object : WebChromeClient() {
                        override fun onCloseWindow(window: WebView?) {
                            closePopupOverlay()
                            updateSessionUi()
                            if (isX && hasPlatformCookies("x")) {
                                mainHandler.postDelayed({
                                    if (!completed.get() && dialog.isShowing) {
                                        webView.loadUrl("https://x.com/home")
                                    }
                                }, 600L)
                            }
                        }
                    }
                    popupWv.webViewClient = object : WebViewClient() {
                        override fun shouldOverrideUrlLoading(
                            v: WebView?,
                            request: WebResourceRequest?,
                        ): Boolean {
                            val u = request?.url?.toString() ?: return false
                            return !u.startsWith("http://") && !u.startsWith("https://")
                        }

                        override fun onPageFinished(v: WebView?, url: String?) {
                            super.onPageFinished(v, url)
                            updateSessionUi()
                        }
                    }

                    activePopupWebView = popupWv
                    activePopupOverlay = popupOverlay
                    webContainer.addView(
                        popupOverlay,
                        FrameLayout.LayoutParams(
                            ViewGroup.LayoutParams.MATCH_PARENT,
                            ViewGroup.LayoutParams.MATCH_PARENT,
                        ),
                    )
                    transport.webView = popupWv
                    resultMsg.sendToTarget()
                    return true
                }
            }

            webView.webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(
                    view: WebView?,
                    request: WebResourceRequest?,
                ): Boolean {
                    val u = request?.url?.toString() ?: return false
                    if (!u.startsWith("http://") && !u.startsWith("https://")) {
                        // Prevent X app deep links (twitter://, x://, intent://) from stranding
                        // the WebView on a white redirect screen after login!
                        if (isX && (u.startsWith("twitter://") || u.startsWith("x://") || u.startsWith("intent://"))) {
                            mainHandler.post {
                                if (!completed.get() && dialog.isShowing) {
                                    updateSessionUi()
                                    view?.loadUrl("https://x.com/home")
                                }
                            }
                        }
                        return true
                    }
                    return false
                }

                override fun onPageFinished(view: WebView?, loadedUrl: String?) {
                    super.onPageFinished(view, loadedUrl)
                    if (completed.get()) return
                    val logged = updateSessionUi()

                    // Auto-recover post-login blank white screen on X (e.g. stalled SPA / migrate redirect)
                    if (isX && blankRecoveryCount < 2) {
                        val lowerUrl = loadedUrl.orEmpty().lowercase()
                        mainHandler.postDelayed({
                            if (completed.get() || !dialog.isShowing) return@postDelayed
                            val nowLogged = updateSessionUi() || logged
                            webView.evaluateJavascript(
                                "(function(){var t=(document.body&&document.body.innerText||'').trim().length;var inp=document.querySelectorAll('input,button').length;return t+':'+inp;})()",
                            ) { res ->
                                if (completed.get() || !dialog.isShowing) return@evaluateJavascript
                                val cleaned = res?.replace("\"", "").orEmpty()
                                val parts = cleaned.split(':')
                                val textLen = parts.getOrNull(0)?.toIntOrNull() ?: 1
                                val ctrlCount = parts.getOrNull(1)?.toIntOrNull() ?: 1
                                val isBlankDom = textLen == 0 && ctrlCount == 0
                                if (isBlankDom && blankRecoveryCount < 2) {
                                    blankRecoveryCount++
                                    if (nowLogged || lowerUrl.contains("/x/migrate") || lowerUrl.contains("/home")) {
                                        webView.loadUrl("https://x.com/home")
                                    } else if (lowerUrl.contains("x.com") || lowerUrl.contains("twitter.com")) {
                                        webView.loadUrl("https://x.com/i/flow/login")
                                    }
                                }
                            }
                        }, 1800L)
                    }
                }
            }

            topBar.addView(titleCol)
            val btnGap = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                marginEnd = 12
            }
            topBar.addView(reloadBtn, btnGap)
            topBar.addView(doneBtn)

            webContainer.addView(
                webView,
                FrameLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                ),
            )

            root.addView(topBar, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
            root.addView(webContainer, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))

            dialog.setContentView(root)
            dialog.setOnKeyListener { _, keyCode, event ->
                if (keyCode == KeyEvent.KEYCODE_BACK && event.action == KeyEvent.ACTION_UP) {
                    when {
                        activePopupWebView != null -> {
                            if (activePopupWebView!!.canGoBack()) {
                                activePopupWebView!!.goBack()
                            } else {
                                closePopupOverlay()
                            }
                            true
                        }
                        webView.canGoBack() -> {
                            webView.goBack()
                            true
                        }
                        else -> {
                            finishDialog()
                            true
                        }
                    }
                } else {
                    false
                }
            }
            dialog.setOnCancelListener { finishDialog() }

            dialog.show()
            updateSessionUi()
            webView.loadUrl(targetUrl)
            mainHandler.postDelayed(sessionPoller, 1200L)
        }
    }

    /**
     * X/Twitter login may write `auth_token` / `ct0` / `twid` on `twitter.com`,
     * `mobile.x.com`, or `x.com` depending on redirect path. Mirrors any auth
     * cookies onto `https://x.com` so both `hasPlatformCookies("x")` and the
     * profile `/media` scraper always use the authenticated session.
     */
    private fun syncXDomainCookies() {
        runCatching {
            val cm = CookieManager.getInstance()
            val xSources = listOf(
                "https://x.com",
                "https://x.com/home",
                "https://www.x.com",
                "https://mobile.x.com",
                "https://api.x.com",
                "https://twitter.com",
                "https://www.twitter.com",
                "https://mobile.twitter.com",
                "https://api.twitter.com",
            )
            val xExisting = cm.getCookie("https://x.com").orEmpty()
            val twExisting = cm.getCookie("https://twitter.com").orEmpty()
            val merged = LinkedHashMap<String, String>()
            for (src in xSources) {
                val raw = cm.getCookie(src).orEmpty()
                if (raw.isBlank()) continue
                for (pair in raw.split(";")) {
                    val eq = pair.indexOf('=')
                    if (eq <= 0) continue
                    val k = pair.substring(0, eq).trim()
                    val v = pair.substring(eq + 1).trim()
                    if (k.isNotEmpty() && v.isNotEmpty()) {
                        merged[k] = v
                    }
                }
            }
            val authKeys = listOf("auth_token", "ct0", "twid", "kdt", "att")
            var wroteAny = false
            for (k in authKeys) {
                val v = merged[k] ?: continue
                if (!xExisting.contains("$k=$v")) {
                    cm.setCookie("https://x.com", "$k=$v; Domain=.x.com; Path=/; Secure; SameSite=None")
                    wroteAny = true
                }
                if (!twExisting.contains("$k=$v")) {
                    cm.setCookie("https://twitter.com", "$k=$v; Domain=.twitter.com; Path=/; Secure; SameSite=None")
                    wroteAny = true
                }
            }
            if (wroteAny) cm.flush()
        }
    }

    fun hasPlatformCookies(platform: String): Boolean {
        val cm = CookieManager.getInstance()
        return when (platform.lowercase()) {
            "instagram" -> {
                val c = cm.getCookie("https://www.instagram.com").orEmpty() + "; " +
                    cm.getCookie("https://instagram.com").orEmpty()
                c.contains("sessionid=")
            }
            "douyin" -> {
                val c = cm.getCookie("https://www.douyin.com").orEmpty() + "; " +
                    cm.getCookie("https://www.iesdouyin.com").orEmpty()
                c.contains("ttwid=") || c.contains("sessionid=") || c.contains("odin_tt=")
            }
            "facebook" -> cm.getCookie("https://www.facebook.com").orEmpty().contains("c_user=") ||
                cm.getCookie("https://m.facebook.com").orEmpty().contains("c_user=")
            "pixiv" -> {
                val c = cm.getCookie("https://www.pixiv.net").orEmpty() + "; " +
                    cm.getCookie("https://pixiv.net").orEmpty()
                c.contains("PHPSESSID=")
            }
            "tiktok" -> {
                val c = cm.getCookie("https://www.tiktok.com").orEmpty()
                c.contains("sessionid=") || c.contains("sid_tt=") || c.contains("tt_chain_token=")
            }
            "x", "twitter" -> {
                val allX = listOf(
                    "https://x.com",
                    "https://x.com/home",
                    "https://www.x.com",
                    "https://mobile.x.com",
                    "https://api.x.com",
                    "https://twitter.com",
                    "https://www.twitter.com",
                    "https://mobile.twitter.com",
                    "https://api.twitter.com",
                ).joinToString("; ") { cm.getCookie(it).orEmpty() }
                val hasAuth = Regex("(?:^|;\\s*)auth_token=[^;\\s]+").containsMatchIn(allX)
                val hasTwid = Regex("(?:^|;\\s*)twid=[^;\\s]+").containsMatchIn(allX)
                val hasCt0AndKdt = Regex("(?:^|;\\s*)ct0=[^;\\s]+").containsMatchIn(allX) &&
                    Regex("(?:^|;\\s*)kdt=[^;\\s]+").containsMatchIn(allX)
                val result = hasAuth || hasTwid || hasCt0AndKdt
                val keysPresent = allX.split(";").mapNotNull {
                    val eq = it.indexOf('=')
                    if (eq > 0) it.substring(0, eq).trim() else null
                }.toSet()
                Log.i(TAG, "hasPlatformCookies(x)=$result keys=$keysPresent")
                result
            }
            else -> false
        }
    }

    fun getCookieHeaderForUrl(url: String): String {
        return runCatching {
            val cm = CookieManager.getInstance()
            fun mergeFrom(sources: List<String>): String {
                val merged = LinkedHashMap<String, String>()
                for (src in sources) {
                    val raw = cm.getCookie(src).orEmpty()
                    if (raw.isBlank()) continue
                    for (pair in raw.split(";")) {
                        val eq = pair.indexOf('=')
                        if (eq <= 0) continue
                        val k = pair.substring(0, eq).trim()
                        val v = pair.substring(eq + 1).trim()
                        if (k.isNotEmpty()) merged[k] = v
                    }
                }
                return merged.entries.joinToString("; ") { "${it.key}=${it.value}" }
            }
            when {
                url.contains("pixiv.net", ignoreCase = true) -> mergeFrom(
                    listOf("https://accounts.pixiv.net", "https://pixiv.net", "https://www.pixiv.net", url),
                )
                url.contains("x.com", ignoreCase = true) || url.contains("twitter.com", ignoreCase = true) -> mergeFrom(
                    listOf("https://x.com", "https://www.x.com", "https://mobile.x.com", "https://twitter.com", "https://mobile.twitter.com", url),
                )
                url.contains("instagram.com", ignoreCase = true) -> mergeFrom(
                    listOf("https://instagram.com", "https://www.instagram.com", "https://i.instagram.com", url),
                )
                url.contains("douyin.com", ignoreCase = true) || url.contains("iesdouyin.com", ignoreCase = true) -> mergeFrom(
                    listOf("https://www.douyin.com", "https://www.iesdouyin.com", url),
                )
                else -> cm.getCookie(url).orEmpty()
            }
        }.getOrDefault("")
    }

    fun clearWebViewCookies(onDone: () -> Unit) {
        mainHandler.post {
            CookieManager.getInstance().removeAllCookies {
                CookieManager.getInstance().flush()
                runCatching { File(context.filesDir, "webview_cookies.txt").delete() }
                onDone()
            }
        }
    }

    fun exportAllCookiesToNetscapeFile(): File? {
        return runCatching {
            val cm = CookieManager.getInstance()
            val domainMap = listOf(
                ".instagram.com" to "https://www.instagram.com",
                ".douyin.com" to "https://www.douyin.com",
                ".iesdouyin.com" to "https://www.iesdouyin.com",
                ".tiktok.com" to "https://www.tiktok.com",
                ".youtube.com" to "https://www.youtube.com",
                ".x.com" to "https://x.com",
                ".x.com" to "https://mobile.x.com",
                ".x.com" to "https://twitter.com",
                ".twitter.com" to "https://x.com",
                ".twitter.com" to "https://twitter.com",
                ".twitter.com" to "https://mobile.twitter.com",
                ".facebook.com" to "https://www.facebook.com",
                ".pixiv.net" to "https://www.pixiv.net",
            )
            val lines = mutableListOf("# Netscape HTTP Cookie File")
            val seen = HashSet<String>()
            val expiry = (System.currentTimeMillis() / 1000L) + 86400L * 180L

            for ((domain, url) in domainMap) {
                val raw = cm.getCookie(url).orEmpty()
                if (raw.isBlank()) continue
                for (pair in raw.split(";")) {
                    val idx = pair.indexOf('=')
                    if (idx <= 0) continue
                    val name = pair.substring(0, idx).trim()
                    val value = pair.substring(idx + 1).trim()
                    if (name.isEmpty()) continue
                    val key = "$domain|$name"
                    if (seen.add(key)) {
                        lines.add("$domain\tTRUE\t/\tTRUE\t$expiry\t$name\t$value")
                    }
                }
            }

            if (lines.size <= 1) return@runCatching null
            val outFile = File(context.filesDir, "webview_cookies.txt")
            outFile.writeText(lines.joinToString("\n"))
            outFile
        }.getOrNull()
    }

    private fun collectCookieHeader(finalUrl: String, originalUrl: String, platform: String): String {
        val cm = CookieManager.getInstance()
        val parts = LinkedHashSet<String>()
        val urls = mutableListOf(finalUrl, originalUrl)
        when (platform.lowercase()) {
            "douyin" -> {
                urls.add("https://www.douyin.com")
                urls.add("https://www.iesdouyin.com")
                urls.add("https://aweme.snssdk.com")
            }
            "instagram" -> urls.add("https://www.instagram.com")
            "facebook" -> {
                urls.add("https://www.facebook.com")
                urls.add("https://m.facebook.com")
            }
            "pixiv" -> urls.add("https://www.pixiv.net")
            "x", "twitter" -> {
                urls.add("https://x.com")
                urls.add("https://twitter.com")
            }
        }
        for (u in urls) {
            val c = cm.getCookie(u).orEmpty().trim()
            if (c.isNotEmpty()) {
                c.split(";").map { it.trim() }.filter { it.contains("=") }.forEach { parts.add(it) }
            }
        }
        return parts.joinToString("; ")
    }

    private fun inspectNetworkUrl(
        rawUrl: String,
        platform: String,
        videos: MutableSet<String>,
        images: MutableSet<String>,
    ) {
        val lower = rawUrl.lowercase()
        if (!lower.startsWith("http://") && !lower.startsWith("https://")) return

        if (platform.equals("douyin", ignoreCase = true)) {
            val isDouyinVideo = (lower.contains("douyinvod.com") ||
                lower.contains("aweme.snssdk.com/aweme/v1/play") ||
                lower.contains("snssdk.com/aweme/v1/play") ||
                (lower.contains("zjcdn.com") && lower.contains("video")) ||
                (lower.contains("bytegoofy.com") && lower.contains(".mp4")) ||
                (lower.contains("amemv.com") && lower.contains("play")) ||
                (lower.contains(".mp4") && !lower.contains("static"))) &&
                !lower.contains(".js") && !lower.contains(".css")
            if (isDouyinVideo) {
                videos.add(normalizeVideoUrl(rawUrl, platform))
                return
            }
            if ((lower.contains("douyinpic.com") || lower.contains("byteimg.com")) &&
                !lower.contains("avatar") && !lower.contains("100x100") &&
                !lower.contains("tos-cn-i-0813c001") &&
                (lower.contains("tplv-dy") || lower.contains("noop") || lower.contains(".jpeg") || lower.contains(".jpg"))
            ) {
                images.add(rawUrl.replaceFirst("http://", "https://"))
            }
        } else if (platform.equals("instagram", ignoreCase = true) ||
            platform.equals("facebook", ignoreCase = true)
        ) {
            val isMetaHost = lower.contains("cdninstagram.com") || lower.contains("fbcdn.net")
            if (!isMetaHost || lower.contains("/rsrc.php/") || lower.contains("static.")) return

            // Skip tiny DASH audio-only segments if identifiable, keep progressive MP4 streams
            if ((lower.contains(".mp4") || lower.contains("mime_type=video") ||
                    lower.contains("/v/t50.") || lower.contains("/o1/v/t16/")) &&
                !lower.contains("bytestart=")
            ) {
                videos.add(stripRangeParams(rawUrl))
                return
            }

            if (isValidMediaImage(rawUrl, platform)) {
                images.add(rawUrl)
            }
        }
    }

    private fun normalizeVideoUrl(url: String, platform: String): String {
        var clean = url.replaceFirst("http://", "https://")
        if (platform.equals("douyin", ignoreCase = true)) {
            clean = clean.replace("playwm", "play")
        }
        return clean
    }

    private fun stripRangeParams(rawUrl: String): String {
        return runCatching {
            val uri = Uri.parse(rawUrl)
            if (uri.getQueryParameter("bytestart") == null && uri.getQueryParameter("byteend") == null) {
                return@runCatching rawUrl
            }
            val builder = uri.buildUpon().clearQuery()
            for (name in uri.queryParameterNames) {
                if (name != "bytestart" && name != "byteend") {
                    uri.getQueryParameters(name).forEach { v ->
                        builder.appendQueryParameter(name, v)
                    }
                }
            }
            builder.build().toString()
        }.getOrDefault(rawUrl)
    }

    private fun isValidMediaImage(url: String, platform: String): Boolean {
        val lower = url.lowercase()
        if (!lower.startsWith("http")) return false
        if (lower.contains("/rsrc.php/") || lower.contains("static.") || lower.contains(".svg") ||
            lower.contains("favicon") || lower.contains("logo") || lower.contains("avatar") ||
            lower.contains("150x150") || lower.contains("s150x150") || lower.contains("p150x150") ||
            lower.contains("100x100") || lower.contains("emoji") || lower.contains("sprite") ||
            lower.contains("profile_pic")
        ) {
            return false
        }
        if (platform.equals("instagram", ignoreCase = true) ||
            platform.equals("facebook", ignoreCase = true)
        ) {
            return (lower.contains("cdninstagram.com") || lower.contains("fbcdn.net")) &&
                (lower.contains("t51.2885-15") || lower.contains("t51.29350-15") ||
                    lower.contains("scontent") || lower.contains(".jpg") || lower.contains(".webp"))
        }
        if (platform.equals("douyin", ignoreCase = true)) {
            return lower.contains("douyinpic.com") || lower.contains("byteimg.com")
        }
        return true
    }

    /**
     * Extracts direct media URLs from rendered DOM + embedded `<script type="application/json">`
     * (crucial for Instagram Reels where `<video src>` is an MSE `blob:` URL, while the real
     * progressive MP4 lives inside Instagram's embedded `video_versions` JSON!).
     */
    private fun buildDomExtractionJs(): String {
        return """
        (function() {
          try {
            var videos = [];
            var images = [];
            var title = '';
            var author = '';
            var thumbnail = '';

            var ogTitle = document.querySelector('meta[property="og:title"]');
            var ogDesc = document.querySelector('meta[property="og:description"]');
            var ogVideo = document.querySelector('meta[property="og:video"], meta[property="og:video:secure_url"]');
            var ogImage = document.querySelector('meta[property="og:image"]');

            if (ogDesc && ogDesc.content) title = ogDesc.content;
            if (!title && ogTitle && ogTitle.content) title = ogTitle.content;
            if (!title && document.title) title = document.title;
            if (ogImage && ogImage.content) thumbnail = ogImage.content;
            if (ogVideo && ogVideo.content && ogVideo.content.indexOf('http') === 0) {
              videos.push(ogVideo.content);
            }

            // 1. Inspect <video> elements (ignoring blob: MSE placeholders)
            var vEls = document.querySelectorAll('video');
            for (var i = 0; i < vEls.length; i++) {
              var v = vEls[i];
              if (v.currentSrc && v.currentSrc.indexOf('http') === 0) videos.push(v.currentSrc);
              if (v.src && v.src.indexOf('http') === 0) videos.push(v.src);
              if (v.poster && v.poster.indexOf('http') === 0 && !thumbnail) thumbnail = v.poster;
              var sources = v.querySelectorAll('source');
              for (var j = 0; j < sources.length; j++) {
                if (sources[j].src && sources[j].src.indexOf('http') === 0) videos.push(sources[j].src);
              }
            }

            // 2. Scan embedded JSON script blocks (Instagram Reels video_versions / carousel_media / Facebook playable_url)
            function walkJson(node, depth) {
              if (!node || depth > 14) return;
              if (Array.isArray(node)) {
                for (var idx = 0; idx < node.length; idx++) {
                  walkJson(node[idx], depth + 1);
                }
                return;
              }
              if (typeof node !== 'object') return;

              // Instagram / Facebook video_versions array (pick highest resolution)
              if (Array.isArray(node.video_versions) && node.video_versions.length > 0) {
                var best = node.video_versions[0];
                for (var vi = 1; vi < node.video_versions.length; vi++) {
                  var cand = node.video_versions[vi];
                  if (cand && cand.url && ((cand.width || 0) > (best.width || 0))) {
                    best = cand;
                  }
                }
                if (best && best.url && best.url.indexOf('http') === 0) {
                  videos.push(best.url);
                }
              }

              // Direct video_url / playable_url_quality_hd / playable_url
              var vKeys = ['video_url', 'playable_url_quality_hd', 'playable_url', 'browser_native_hd_url', 'browser_native_sd_url'];
              for (var vk = 0; vk < vKeys.length; vk++) {
                var val = node[vKeys[vk]];
                if (typeof val === 'string' && val.indexOf('http') === 0) {
                  videos.push(val);
                }
              }

              // Author / username
              if (!author && node.user && typeof node.user.username === 'string' && node.user.username) {
                author = node.user.username;
              }
              if (!author && node.owner && typeof node.owner.username === 'string' && node.owner.username) {
                author = node.owner.username;
              }
              if (!title && node.caption && typeof node.caption.text === 'string' && node.caption.text) {
                title = node.caption.text;
              }

              // Instagram carousel_media photos & videos
              if (Array.isArray(node.carousel_media) && node.carousel_media.length > 0) {
                for (var ci = 0; ci < node.carousel_media.length; ci++) {
                  var item = node.carousel_media[ci];
                  if (item && Array.isArray(item.video_versions) && item.video_versions.length > 0 && item.video_versions[0].url) {
                    videos.push(item.video_versions[0].url);
                  } else if (item && item.image_versions2 && Array.isArray(item.image_versions2.candidates) && item.image_versions2.candidates.length > 0) {
                    images.push(item.image_versions2.candidates[0].url);
                  }
                }
              }

              // Single post image_versions2 thumbnail/photo
              if (node.image_versions2 && Array.isArray(node.image_versions2.candidates) && node.image_versions2.candidates.length > 0) {
                var imgUrl = node.image_versions2.candidates[0].url;
                if (imgUrl && imgUrl.indexOf('http') === 0) {
                  if (!thumbnail) thumbnail = imgUrl;
                  if (!node.video_versions) images.push(imgUrl);
                }
              }

              var keys = Object.keys(node);
              for (var k = 0; k < keys.length; k++) {
                var key = keys[k];
                if (key === 'extensions' || key === 'styles' || key === 'rsrcMap') continue;
                var child = node[key];
                if (child && typeof child === 'object') {
                  walkJson(child, depth + 1);
                }
              }
            }

            var scripts = document.querySelectorAll('script[type="application/json"]');
            for (var s = 0; s < scripts.length; s++) {
              var txt = scripts[s].textContent || '';
              if (txt.indexOf('video_versions') !== -1 || txt.indexOf('video_url') !== -1 ||
                  txt.indexOf('playable_url') !== -1 || txt.indexOf('carousel_media') !== -1 ||
                  txt.indexOf('xdt_shortcode_media') !== -1) {
                try {
                  walkJson(JSON.parse(txt), 0);
                } catch (e) {}
              }
            }

            // 3. Try Douyin _ROUTER_DATA if hydrated
            try {
              if (window._ROUTER_DATA && window._ROUTER_DATA.loaderData) {
                var ld = window._ROUTER_DATA.loaderData;
                for (var dk in ld) {
                  var page = ld[dk];
                  if (page && page.videoInfoRes && page.videoInfoRes.item_list && page.videoInfoRes.item_list.length > 0) {
                    var dItem = page.videoInfoRes.item_list[0];
                    if (dItem.desc) title = dItem.desc;
                    if (dItem.author && dItem.author.nickname) author = dItem.author.nickname;
                    if (dItem.video && dItem.video.play_addr && dItem.video.play_addr.url_list && dItem.video.play_addr.url_list.length > 0) {
                      videos.push(dItem.video.play_addr.url_list[0]);
                    }
                    if (dItem.video && dItem.video.cover && dItem.video.cover.url_list && dItem.video.cover.url_list.length > 0) {
                      thumbnail = dItem.video.cover.url_list[0];
                    }
                    if (dItem.images && dItem.images.length > 0) {
                      for (var dm = 0; dm < dItem.images.length; dm++) {
                        if (dItem.images[dm].url_list && dItem.images[dm].url_list.length > 0) {
                          images.push(dItem.images[dm].url_list[0]);
                        }
                      }
                    }
                  }
                }
              }
            } catch (e) {}

            // 4. Fallback large DOM images
            var imgEls = document.querySelectorAll('article img, main img, img');
            for (var n = 0; n < imgEls.length; n++) {
              var im = imgEls[n];
              var src = im.currentSrc || im.src || '';
              if (src.indexOf('http') === 0 && (im.naturalWidth >= 400 || im.width >= 300)) {
                images.push(src);
                if (!thumbnail) thumbnail = src;
              }
            }

            return JSON.stringify({
              title: title,
              author: author,
              thumbnail: thumbnail,
              videos: videos,
              images: images
            });
          } catch (err) {
            return JSON.stringify({ title: '', author: '', thumbnail: '', videos: [], images: [] });
          }
        })();
        """.trimIndent()
    }
}
