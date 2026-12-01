# Linux WebKit runtime

The Linux distribution uses a matched WPE WebKit 2.54.3 SDK for x86_64 and
aarch64, built on Ubuntu 24.04. Portable and system packages therefore require
glibc 2.39 or newer. Flatpak carries the configured Freedesktop runtime.

linux/packaging/wpe-runtime.lock.json pins both the upstream source SHA-256
and the independently built architecture archives. scripts/fetch_wpe_runtime.py
verifies the selected archive before extraction. It also accepts --archive
for an offline copy, with the same mandatory checksum check.

The SDK is a separate dependency release, named wpe-runtime-<version>-r<N>.
It must be marked as a prerelease and not latest. It contains no application
installer and cannot become the application updater's stable release. These
assets remain available after Actions artifacts expire.

## Runtime layout

scripts/bundle_wpe_runtime.py stages the matching shared library, WPEWebProcess,
WPENetworkProcess, WPEGPUProcess, injected bundle and inspector resources.
Workers and resources live under lib/wpe-webkit-2.0. The launcher sources
runtime-env.sh to select these absolute paths through the supported WebKit
environment variables. WebKit read-only mounts the directory already covered by
LD_LIBRARY_PATH into its child sandbox.

The only upstream source adaptation exposes the existing WEBKIT_EXEC_PATH
override in release builds and accepts an absolute directory. Developer mode
remains disabled and the production bubblewrap sandbox remains enabled.
System packages declare bubblewrap and xdg-dbus-proxy. Portable archives and
AppImages require those host sandbox tools as well as the normal graphics stack.
No distribution launcher disables the WebKit sandbox. On Ubuntu hosts that
restrict user namespaces, the distribution's restrictive bwrap AppArmor profile
must be enabled by the administrator. CI loads that packaged profile on its
ephemeral runner; it does not change the global user-namespace restriction.
See Canonical's guidance:
https://discourse.ubuntu.com/t/understanding-apparmor-user-namespace-restriction/58007

The matching source archive, build script, source lock and build inputs travel
under data/licenses/narvia-wpe in each package. These are dependency source
materials for recipients to reproduce the LGPL component.

## Updating the SDK

Run the WPE runtime SDK workflow after reviewing and updating the upstream
version, source checksum and any launcher source changes. Both architectures
must build successfully. Pin the resulting archives and run the separate
WPE relocated runtime check before publishing the dependency release.
That check bundles the SDK, moves it away from the build prefix, hides the SDK
prefix and loads HTML plus JavaScript through the same headless WPEPlatform API
as the Flutter webview plugin. It does not count as graphical application or
media playback acceptance.

Then update the archive pins together with the dependency release assets.
The normal protected distribution workflow consumes the SDK through the locked
fetcher, resolves transitive libraries and checks every packaged ELF dependency
before producing all Linux formats. An SDK build alone does not prove that
those application packages run.

## Reproducing the complete distribution

Use a clean Ubuntu 24.04 builder and the complete LINUX_APT_PACKAGES list in
.github/workflows/build.yml. The Linux JNI plugin requires JDK 21 headers;
JAVA_HOME selects java-21-openjdk-amd64 or java-21-openjdk-arm64 explicitly.
The file utility is also an explicit dependency of appimagetool.

Follow the build-linux job through packaging, rather than stopping after
flutter build linux: stage the locked libmpv and WPE runtime, run the complete
host-library guard, build the three system packages and read their resulting
dependency metadata. Then build and install the Flatpak and run check-flatpak.py
inside its configured Platform runtime. AppImage update information and its
zsync filename must identify this repository; the portable archive includes
the matching WPE workers and source materials.

A local container builder needs both system and session D-Bus for Flatpak
installation, plus nested user/PID namespaces and proc mounts for bubblewrap.
Docker's systempaths=unconfined option removes the outer container's default
masked/read-only paths for this purpose; see the
[Docker container run reference](https://docs.docker.com/reference/cli/docker/container/run/).
Run packaging as a non-root user and keep build mounts scoped to source, SDKs
and caches. These options configure the local builder; the distributed WebKit
runtime retains its production sandbox.
