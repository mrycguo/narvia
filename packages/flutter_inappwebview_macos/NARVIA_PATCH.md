# Narvia patch

Vendored from flutter_inappwebview_macos 1.2.0-beta.3, published by pichillilorenzo.
The original LICENSE and source notices are retained.

The SwiftPM and CocoaPods deployment targets are set to macOS 14.0, matching
Narvia’s existing application target. The upstream 10.14 declaration conflicts
with the 10.15 availability on the ASWebAuthenticationPresentationContextProviding
implementation when compiled with Xcode 26. No authentication behavior is changed.

When updating this dependency, compare the upstream platform declaration and
WebAuthenticationSession implementation, then compile the macOS application
before removing this patch.
