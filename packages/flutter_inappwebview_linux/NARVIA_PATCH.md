# Narvia patch

Vendored from flutter_inappwebview_linux 0.1.0-beta.1, published by pichillilorenzo.
The original LICENSE and source notices are retained.

Guard the optional theme-color getter with WEBKIT_CHECK_VERSION(2, 50, 0).
WPE WebKit 2.48 supports the browser implementation but has no theme-color API;
on that version the getter returns no color. Authentication behavior is unchanged.
The API introduction is documented in the official release notes:
https://wpewebkit.org/blog/2025-11-27-wpewebkit-2.50.html

When updating this dependency, compare getMetaThemeColor and compile against
WPE WebKit 2.48 before removing the compatibility guard.
