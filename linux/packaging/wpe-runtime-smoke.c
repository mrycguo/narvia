// Exercise the same headless WPEPlatform path as flutter_inappwebview_linux.
#include <wpe/webkit.h>
#include <wpe/wpe-platform.h>
#include <wpe/headless/wpe-headless.h>
#include <stdio.h>
#include <string.h>

static GMainLoop *loop;
static int result = 1;

static gboolean timeout_cb(gpointer unused)
{
    (void)unused;
    fprintf(stderr, "WPE page load/JavaScript timed out\n");
    g_main_loop_quit(loop);
    return G_SOURCE_REMOVE;
}

static void evaluated(GObject *object, GAsyncResult *async_result, gpointer unused)
{
    (void)unused;
    GError *error = NULL;
    JSCValue *value = webkit_web_view_evaluate_javascript_finish(WEBKIT_WEB_VIEW(object), async_result, &error);
    char *title = value ? jsc_value_to_string(value) : NULL;
    if (title && strcmp(title, "Narvia WPE 2") == 0) {
        result = 0;
        puts("Relocated WPE worker loaded HTML and executed JavaScript.");
    } else {
        fprintf(stderr, "Unexpected WPE JavaScript result: %s (%s)\\n",
                title ? title : "no value", error ? error->message : "no API error");
    }
    g_free(title);
    g_clear_object(&value);
    g_clear_error(&error);
    g_main_loop_quit(loop);
}

static void load_changed(WebKitWebView *view, WebKitLoadEvent event, gpointer unused)
{
    (void)unused;
    if (event != WEBKIT_LOAD_FINISHED)
        return;
    // The UI-process cached title notification can arrive after load-finished.
    // Query the actual document in the sandboxed Web process instead.
    webkit_web_view_evaluate_javascript(view, "document.title", -1, NULL, NULL, NULL, evaluated, NULL);
}

int main(void)
{
    if (g_getenv("WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS")) {
        fprintf(stderr, "Sandbox disabling is forbidden in this check\n");
        return 1;
    }
    GError *error = NULL;
    WPEDisplay *display = wpe_display_headless_new();
    if (!display || !wpe_display_connect(display, &error)) {
        fprintf(stderr, "WPE headless display could not connect: %s\n", error ? error->message : "no display");
        g_clear_error(&error);
        return 1;
    }
    WebKitWebView *view = WEBKIT_WEB_VIEW(g_object_new(WEBKIT_TYPE_WEB_VIEW, "display", display, NULL));
    loop = g_main_loop_new(NULL, FALSE);
    g_signal_connect(view, "load-changed", G_CALLBACK(load_changed), NULL);
    g_timeout_add_seconds(40, timeout_cb, NULL);
    webkit_web_view_load_html(view,
        "<html><head><title>loading</title></head><body>"
        "<script>document.title='Narvia WPE '+(1+1)</script></body></html>", NULL);
    g_main_loop_run(loop);
    g_object_unref(view);
    g_object_unref(display);
    g_main_loop_unref(loop);
    return result;
}
