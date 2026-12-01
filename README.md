# Narvia

Narvia is an independently maintained media client based on [Plezy](https://github.com/edde746/plezy). Its development target is FN TV feature parity with [FlyNarwhal](https://github.com/FNOSP/FlyNarwhal), using Plezy's existing implementation where capabilities overlap.

FN TV integration includes authentication, media browsing and management, direct/HLS playback, subtitle management, cloud/STRM protocol support and IPTV. Actions artifacts are development builds; published distributions belong to this repository's [Releases](https://github.com/mrycguo/narvia/releases).

macOS distributions use the project's ad hoc signing route and are not Apple-notarized. The iOS IPA requires signing with an appropriate Apple identity before installation. Linux package requirements and the matched WebKit runtime are described in [Linux runtime](docs/narvia/linux-runtime.md).

The acceptance contract is [docs/narvia/feature-parity.json](docs/narvia/feature-parity.json). It includes connection and authentication, libraries, search, details, folders, favorites, watch state, media management, direct and transcoded playback, cloud and STRM playback, subtitle playback and management, IPTV, and existing Plezy player controls. Danmaku and smart segment detection are explicitly excluded by the project owner. Manual intro/outro configuration and Plezy's existing skip behavior remain in scope.

Narvia inherits Plezy's release formats and platform build machinery. macOS desktop is a mandatory delivery platform. Upstream history and code licensing are preserved. Narvia is not made or endorsed by the Plezy or FlyNarwhal projects.

See [project governance](docs/narvia/project-governance.md) and [implementation contract](docs/narvia/fntv-adaptation-plan.md). Existing [CONTRIBUTING.md](CONTRIBUTING.md) covers inherited development checks.
