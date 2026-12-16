package com.backroadstatus.sdk.core

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.os.Bundle
import android.util.Log
import android.view.View
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import android.widget.ProgressBar
import android.widget.TextView
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.activity.result.contract.ActivityResultContract
import androidx.core.view.WindowCompat

/**
 * Minimal in-app OAuth browser; the Android analogue of iOS's
 * `ASWebAuthenticationSession`. Hosts a WebView, loads the given
 * authorization URL, and resolves as soon as the WebView is asked to
 * navigate to [EXTRA_REDIRECT_URI_PREFIX] — at which point the full
 * redirect URI (with the authorization code in its query) is returned.
 *
 * Used as the "in-app" fallback to the default Custom-Tabs flow when
 * Chrome / the device browser interferes with the custom-scheme redirect
 * (e.g. Chrome's first-run flow swallows the intent, a JavaScript-based
 * redirect gets blocked, or the redirect URI isn't registered to an app
 * at all). Swappable at the [BackroadStatus] API: pick Custom Tabs for
 * SSO with Chrome, pick this for a self-contained flow.
 */
internal class InAppAuthActivity : ComponentActivity() {

    private lateinit var webView: WebView
    private lateinit var progress: ProgressBar
    private var redirectUriPrefix: String = ""
    private var resolved = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        WindowCompat.setDecorFitsSystemWindows(window, true)

        val authUrl = intent.getStringExtra(EXTRA_AUTH_URL)
        redirectUriPrefix = intent.getStringExtra(EXTRA_REDIRECT_URI_PREFIX).orEmpty()
        if (authUrl.isNullOrBlank() || redirectUriPrefix.isBlank()) {
            Log.w(TAG, "missing EXTRA_AUTH_URL or EXTRA_REDIRECT_URI_PREFIX; cancelling")
            setResult(Activity.RESULT_CANCELED)
            finish()
            return
        }

        setContentView(buildLayout())
        Log.i(TAG, "loading authUrl=$authUrl redirectUriPrefix=$redirectUriPrefix")
        webView.loadUrl(authUrl)

        // Back-press: step through WebView history first (e.g. consent →
        // login page), fall through to cancel-and-finish once we're at the
        // root. Without this, a user who taps Back on the consent screen
        // would lose their whole session and have to retype their password.
        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                if (webView.canGoBack()) {
                    webView.goBack()
                } else {
                    Log.i(TAG, "back pressed at WebView root — cancelling")
                    setResult(Activity.RESULT_CANCELED)
                    finish()
                }
            }
        })
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun buildLayout(): View {
        val root = FrameLayout(this).apply {
            layoutParams = ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            )
            setBackgroundColor(Color.WHITE)
        }

        val progressBar = ProgressBar(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
                android.view.Gravity.CENTER,
            )
            isIndeterminate = true
        }
        progress = progressBar

        webView = WebView(this).apply {
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            )
            // OAuth login forms need JS + DOM storage. Cookies are enabled
            // by default on modern WebViews but set explicitly for clarity.
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            CookieManager.getInstance().setAcceptCookie(true)
            CookieManager.getInstance().setAcceptThirdPartyCookies(this, true)

            webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(
                    view: WebView,
                    request: WebResourceRequest,
                ): Boolean = interceptRedirect(request.url.toString())

                @Deprecated("Deprecated in Java")
                override fun shouldOverrideUrlLoading(view: WebView, url: String): Boolean =
                    interceptRedirect(url)

                override fun onPageStarted(view: WebView?, url: String?, favicon: android.graphics.Bitmap?) {
                    progressBar.visibility = View.VISIBLE
                    Log.i(TAG, "page started: $url")
                }

                override fun onPageFinished(view: WebView?, url: String?) {
                    progressBar.visibility = View.GONE
                }

                override fun onReceivedError(
                    view: WebView?,
                    request: WebResourceRequest?,
                    error: android.webkit.WebResourceError?,
                ) {
                    Log.w(
                        TAG,
                        "onReceivedError — url=${request?.url} code=${error?.errorCode} " +
                            "desc=${error?.description}",
                    )
                }
            }
        }

        val cancelLabel = TextView(this).apply {
            text = "Cancel"
            textSize = 16f
            setTextColor(Color.parseColor("#198754"))
            setPadding(48, 36, 48, 36)
            setOnClickListener {
                Log.i(TAG, "user tapped Cancel")
                setResult(Activity.RESULT_CANCELED)
                finish()
            }
        }

        root.addView(webView)
        root.addView(progress)
        root.addView(
            cancelLabel,
            FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
                android.view.Gravity.TOP or android.view.Gravity.END,
            ),
        )
        return root
    }

    private fun interceptRedirect(url: String): Boolean {
        if (resolved) return true
        // Case-insensitive prefix match on the scheme + host portion only —
        // the query (with the code) is appended by the server and varies.
        if (!url.startsWith(redirectUriPrefix, ignoreCase = true)) return false
        resolved = true
        Log.i(TAG, "intercepted redirect: $url")
        val data = Intent().apply { putExtra(EXTRA_REDIRECT_URI, url) }
        setResult(Activity.RESULT_OK, data)
        finish()
        return true
    }

    override fun onDestroy() {
        if (::webView.isInitialized) {
            (webView.parent as? ViewGroup)?.removeView(webView)
            webView.stopLoading()
            webView.destroy()
        }
        super.onDestroy()
    }

    companion object {
        private const val TAG = "BackroadStatusAuth"
        private const val EXTRA_AUTH_URL = "backroadstatus.authUrl"
        private const val EXTRA_REDIRECT_URI_PREFIX = "backroadstatus.redirectUriPrefix"
        private const val EXTRA_REDIRECT_URI = "backroadstatus.redirectUri"

        /**
         * [ActivityResultContract] the SDK registers from a [ComponentActivity]
         * to kick off the in-app browser and await its result. Input is a
         * `(authUrl, redirectUriPrefix)` pair; output is the full redirect
         * URI (with query) on success, or `null` on cancel / error.
         */
        internal class Contract :
            ActivityResultContract<Pair<String, String>, String?>() {
            override fun createIntent(context: Context, input: Pair<String, String>): Intent =
                Intent(context, InAppAuthActivity::class.java)
                    .putExtra(EXTRA_AUTH_URL, input.first)
                    .putExtra(EXTRA_REDIRECT_URI_PREFIX, input.second)

            override fun parseResult(resultCode: Int, intent: Intent?): String? {
                if (resultCode != Activity.RESULT_OK) return null
                return intent?.getStringExtra(EXTRA_REDIRECT_URI)
            }
        }
    }
}
