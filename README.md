# Narvia

Narvia is an independently maintained media client based on [Plezy](https://github.com/edde746/plezy). Its development target is FN TV feature parity with [FlyNarwhal](https://github.com/FNOSP/FlyNarwhal), using Plezy's existing implementation where capabilities overlap.

This repository is in development preparation. FN TV integration is not implemented yet. CI artifacts are baseline verification builds, not Narvia releases.

The acceptance contract is [docs/narvia/feature-parity.json](docs/narvia/feature-parity.json). It includes connection and authentication, libraries, search, details, folders, favorites, watch state, media management, direct and transcoded playback, cloud and STRM playback, subtitle playback and management, IPTV, and existing Plezy player controls. Danmaku and smart segment detection are explicitly excluded by the project owner. Manual intro/outro configuration and Plezy's existing skip behavior remain in scope.

Narvia inherits Plezy's release formats and platform build machinery. macOS desktop is a mandatory delivery platform. Upstream history and code licensing are preserved. Narvia is not made or endorsed by the Plezy or FlyNarwhal projects.

See [project governance](docs/narvia/project-governance.md) and [implementation contract](docs/narvia/fntv-adaptation-plan.md). Existing [CONTRIBUTING.md](CONTRIBUTING.md) covers inherited development checks.
