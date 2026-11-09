package se.undrar.kino;

import android.app.Activity;
import android.graphics.Color;
import android.net.Uri;
import android.os.Bundle;
import android.view.KeyEvent;
import android.view.View;
import android.view.Window;
import android.view.WindowManager;
import android.webkit.CookieManager;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;

/**
 * Mysbion för Google TV / Android TV.
 *
 * En låst helskärms-WebView som bara visar bions egen adress. Inloggningen
 * (skärmens nyckel) sparas i WebViewens lagring/cookies och överlever omstarter.
 * Tillbaka-knappen skickas till webbsidan (stänger filmen/dialoger) och avslutar
 * aldrig appen – barnen kommer inte ut av misstag. Hem-knappen fungerar som vanligt.
 */
public class MainActivity extends Activity {

    private static final String KINO_URL = BuildConfig.KINO_URL;
    private WebView web;
    private boolean showingError = false;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        requestWindowFeature(Window.FEATURE_NO_TITLE);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                | WindowManager.LayoutParams.FLAG_FULLSCREEN);

        web = new WebView(this);
        web.setBackgroundColor(Color.rgb(0x1c, 0x1a, 0x4a));
        web.setFocusable(true);
        web.setFocusableInTouchMode(true);
        setContentView(web);

        WebSettings s = web.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setDatabaseEnabled(true);
        s.setMediaPlaybackRequiresUserGesture(false); // autoplay med ljud på TV:n
        s.setLoadWithOverviewMode(true);
        s.setUseWideViewPort(true);
        s.setSupportZoom(false);
        s.setUserAgentString(s.getUserAgentString() + " MysbionTV/" + BuildConfig.VERSION_NAME);

        CookieManager cookies = CookieManager.getInstance();
        cookies.setAcceptCookie(true);
        cookies.setAcceptThirdPartyCookies(web, true);

        web.setWebChromeClient(new WebChromeClient());
        web.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest req) {
                // Bara bions egen sida får visas – inga länkar vidare till YouTube eller annat.
                Uri u = req.getUrl();
                Uri home = Uri.parse(KINO_URL);
                return u.getHost() == null || !u.getHost().equalsIgnoreCase(home.getHost());
            }

            @Override
            public void onReceivedError(WebView view, WebResourceRequest req, WebResourceError err) {
                if (req.isForMainFrame()) showError();
            }
        });

        if (savedInstanceState != null) {
            web.restoreState(savedInstanceState);
        } else {
            web.loadUrl(withTvFlag(KINO_URL));
        }
        web.requestFocus();
        hideSystemUi();
    }

    private static String withTvFlag(String url) {
        return url + (url.contains("?") ? "&" : "?") + "tv=1";
    }

    private void showError() {
        showingError = true;
        String html = "<html><body style='margin:0;background:#1c1a4a;color:#fff6df;font-family:sans-serif;"
                + "display:flex;flex-direction:column;align-items:center;justify-content:center;height:100vh'>"
                + "<div style='font-size:96px'>📡</div>"
                + "<h1 style='font-size:44px'>Ingen kontakt med bion</h1>"
                + "<p style='font-size:26px;opacity:.8'>Kontrollera internet. Tryck OK för att försöka igen.</p>"
                + "<button autofocus onclick=\"location.href='" + withTvFlag(KINO_URL) + "'\" "
                + "style='font-size:30px;padding:18px 40px;border-radius:40px;border:0;background:#ffc93c'>Försök igen</button>"
                + "</body></html>";
        web.loadDataWithBaseURL(KINO_URL, html, "text/html", "utf-8", null);
    }

    @Override
    public boolean dispatchKeyEvent(KeyEvent event) {
        if (event.getKeyCode() == KeyEvent.KEYCODE_BACK) {
            if (event.getAction() == KeyEvent.ACTION_UP) {
                if (showingError) {
                    showingError = false;
                    web.loadUrl(withTvFlag(KINO_URL));
                } else {
                    web.evaluateJavascript("window.mysbionBack && window.mysbionBack()", null);
                }
            }
            return true; // avsluta aldrig appen med Tillbaka
        }
        return super.dispatchKeyEvent(event);
    }

    @SuppressWarnings("deprecation")
    private void hideSystemUi() {
        getWindow().getDecorView().setSystemUiVisibility(
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                        | View.SYSTEM_UI_FLAG_FULLSCREEN
                        | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                        | View.SYSTEM_UI_FLAG_LAYOUT_STABLE);
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) hideSystemUi();
    }

    @Override
    protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        web.saveState(out);
    }

    @Override
    protected void onPause() {
        super.onPause();
        web.onPause();
        CookieManager.getInstance().flush();
    }

    @Override
    protected void onResume() {
        super.onResume();
        web.onResume();
    }

    @Override
    protected void onDestroy() {
        web.destroy();
        super.onDestroy();
    }
}
