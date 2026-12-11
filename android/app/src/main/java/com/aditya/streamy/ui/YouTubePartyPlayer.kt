package com.aditya.streamy.ui

import android.annotation.SuppressLint
import android.os.Handler
import android.os.Looper
import android.view.ViewGroup
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.viewinterop.AndroidView
import com.aditya.streamy.data.WatchPartyStore
import kotlinx.coroutines.launch

@SuppressLint("SetJavaScriptEnabled")
@Composable
fun YouTubePartyPlayer(
    videoId: String,
    store: WatchPartyStore,
    modifier: Modifier = Modifier,
) {
    val scope = rememberCoroutineScope()
    val mainHandler = remember { Handler(Looper.getMainLooper()) }
    val holder = remember { PlayerHolder() }

    DisposableEffect(store) {
        store.onApplyRemotePlayback = { playing, positionSec, playbackRate ->
            mainHandler.post {
                val wv = holder.webView
                if (wv != null && holder.ready) {
                    holder.ignoreLocalUntilMs = System.currentTimeMillis() + 1100L
                    val safePos = positionSec.coerceAtLeast(0.0)
                    val safeRate = playbackRate.coerceIn(0.25, 2.0)
                    wv.evaluateJavascript("window.__streamyApply($playing, $safePos, $safeRate);", null)
                } else {
                    holder.pendingApply = Triple(playing, positionSec, playbackRate)
                }
            }
        }
        onDispose {
            store.onApplyRemotePlayback = null
            holder.webView?.apply {
                stopLoading()
                destroy()
            }
            holder.webView = null
            holder.ready = false
        }
    }

    LaunchedEffect(videoId) {
        if (holder.loadedVideoId != null && holder.loadedVideoId != videoId) {
            holder.loadedVideoId = videoId
            val startSec = store.expectedPositionSec().coerceAtLeast(0.0)
            val shouldPlay = store.party.value?.isPlaying == true
            val wv = holder.webView
            if (wv != null && holder.ready) {
                holder.ignoreLocalUntilMs = System.currentTimeMillis() + 1200L
                val escaped = videoId.replace("'", "\\'")
                wv.evaluateJavascript("window.__streamyLoadVideo('$escaped', $startSec, $shouldPlay);", null)
            } else if (wv != null) {
                wv.loadDataWithBaseURL(
                    "https://streamy.adityakinjawadekar.com/",
                    buildPlayerHtml(videoId, startSec.toInt(), if (shouldPlay) 1 else 0),
                    "text/html",
                    "utf-8",
                    null,
                )
            }
        }
    }

    AndroidView(
        modifier = modifier
            .fillMaxWidth()
            .aspectRatio(16f / 9f)
            .background(Color.Black),
        factory = { ctx ->
            WebView(ctx).apply {
                layoutParams = ViewGroup.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.MATCH_PARENT,
                )
                setBackgroundColor(android.graphics.Color.BLACK)
                settings.javaScriptEnabled = true
                settings.domStorageEnabled = true
                settings.mediaPlaybackRequiresUserGesture = false
                settings.mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
                webChromeClient = WebChromeClient()
                webViewClient = WebViewClient()

                addJavascriptInterface(
                    object {
                        @JavascriptInterface
                        fun onReady() {
                            mainHandler.post {
                                holder.ready = true
                                val pending = holder.pendingApply
                                holder.pendingApply = null
                                val p = store.party.value
                                val triple = pending ?: p?.let {
                                    Triple(it.isPlaying, store.expectedPositionSec(), it.playbackRate)
                                }
                                if (triple != null) {
                                    holder.ignoreLocalUntilMs = System.currentTimeMillis() + 1100L
                                    evaluateJavascript(
                                        "window.__streamyApply(${triple.first}, ${triple.second.coerceAtLeast(0.0)}, ${triple.third.coerceIn(0.25, 2.0)});",
                                        null,
                                    )
                                }
                            }
                        }

                        @JavascriptInterface
                        fun onState(playing: Boolean, position: Double, ended: Boolean) {
                            mainHandler.post {
                                if (ended) {
                                    if (store.hasNextInQueue && store.canControlPlayback) {
                                        scope.launch { store.advanceQueue(store.party.value?.currentQueueItemId) }
                                    }
                                    return@post
                                }
                                store.reportLocalTelemetry(playing, position)
                                if (System.currentTimeMillis() < holder.ignoreLocalUntilMs) return@post
                                val rate = store.party.value?.playbackRate ?: 1.0
                                scope.launch { store.syncPlayback(playing, position, rate) }
                            }
                        }

                        @JavascriptInterface
                        fun onTime(playing: Boolean, position: Double) {
                            mainHandler.post {
                                store.reportLocalTelemetry(playing, position)
                            }
                        }
                    },
                    "StreamyYT",
                )

                holder.webView = this
                holder.loadedVideoId = videoId
                val startSec = store.expectedPositionSec().toInt().coerceAtLeast(0)
                val autoplay = if (store.party.value?.isPlaying == true) 1 else 0
                loadDataWithBaseURL(
                    "https://streamy.adityakinjawadekar.com/",
                    buildPlayerHtml(videoId, startSec, autoplay),
                    "text/html",
                    "utf-8",
                    null,
                )
            }
        },
    )
}

private class PlayerHolder {
    var webView: WebView? = null
    var loadedVideoId: String? = null
    var ready: Boolean = false
    var ignoreLocalUntilMs: Long = 0L
    var pendingApply: Triple<Boolean, Double, Double>? = null
}

private fun buildPlayerHtml(videoId: String, startSec: Int, autoplay: Int): String {
    val safeId = videoId.replace("\\", "\\\\").replace("'", "\\'")
    return """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta name="referrer" content="strict-origin-when-cross-origin">
          <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
          <style>
            html, body, #player { margin: 0; padding: 0; width: 100%; height: 100%; background: #000; overflow: hidden; }
          </style>
        </head>
        <body>
          <div id="player"></div>
          <script src="https://www.youtube.com/iframe_api"></script>
          <script>
            let player = null;
            let remoteGuardUntil = 0;
            let lastReportedPos = 0;

            function onYouTubeIframeAPIReady() {
              player = new YT.Player('player', {
                host: 'https://www.youtube.com',
                videoId: '$safeId',
                playerVars: {
                  playsinline: 1,
                  autoplay: $autoplay,
                  start: $startSec,
                  rel: 0,
                  modestbranding: 1,
                  enablejsapi: 1,
                  origin: 'https://streamy.adityakinjawadekar.com',
                  widget_referrer: 'https://streamy.adityakinjawadekar.com'
                },
                events: {
                  onReady: function() {
                    try { StreamyYT.onReady(); } catch (_) {}
                  },
                  onStateChange: function(e) {
                    if (!player || typeof player.getCurrentTime !== 'function') return;
                    const s = e.data;
                    const pos = Number(player.getCurrentTime() || 0);
                    lastReportedPos = pos;
                    if (Date.now() < remoteGuardUntil && (s === YT.PlayerState.PLAYING || s === YT.PlayerState.PAUSED || s === YT.PlayerState.BUFFERING)) {
                      return;
                    }
                    if (s === YT.PlayerState.PLAYING || s === YT.PlayerState.PAUSED || s === YT.PlayerState.ENDED) {
                      try { StreamyYT.onState(s === YT.PlayerState.PLAYING, pos, s === YT.PlayerState.ENDED); } catch (_) {}
                    }
                  }
                }
              });
            }

            window.__streamyApply = function(playing, positionSec, playbackRate) {
              if (!player || typeof player.getCurrentTime !== 'function') return;
              remoteGuardUntil = Date.now() + 900;
              try {
                const cur = Number(player.getCurrentTime() || 0);
                if (Math.abs(cur - positionSec) > 1.25) {
                  player.seekTo(positionSec, true);
                }
                if (typeof player.setPlaybackRate === 'function' && Math.abs((player.getPlaybackRate() || 1) - playbackRate) > 0.05) {
                  player.setPlaybackRate(playbackRate);
                }
                const st = player.getPlayerState();
                if (playing && st !== YT.PlayerState.PLAYING && st !== YT.PlayerState.BUFFERING) {
                  player.playVideo();
                } else if (!playing && st === YT.PlayerState.PLAYING) {
                  player.pauseVideo();
                }
              } catch (_) {}
            };

            window.__streamyLoadVideo = function(videoId, startSec, shouldPlay) {
              if (!player) return;
              remoteGuardUntil = Date.now() + 1200;
              try {
                if (shouldPlay) {
                  player.loadVideoById({ videoId: videoId, startSeconds: startSec });
                } else {
                  player.cueVideoById({ videoId: videoId, startSeconds: startSec });
                }
              } catch (_) {}
            };

            setInterval(function() {
              if (!player || typeof player.getCurrentTime !== 'function') return;
              const st = player.getPlayerState();
              if (st !== YT.PlayerState.PLAYING && st !== YT.PlayerState.PAUSED) return;
              const pos = Number(player.getCurrentTime() || 0);
              const jumped = Math.abs(pos - lastReportedPos) > 2.2 && Date.now() >= remoteGuardUntil;
              lastReportedPos = pos;
              try {
                if (jumped) {
                  StreamyYT.onState(st === YT.PlayerState.PLAYING, pos, false);
                } else {
                  StreamyYT.onTime(st === YT.PlayerState.PLAYING, pos);
                }
              } catch (_) {}
            }, 1000);
          </script>
        </body>
        </html>
    """.trimIndent()
}
