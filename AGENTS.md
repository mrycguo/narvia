# Narvia project instructions

- Product: Narvia. Repository: mrycguo/narvia. Independent maintenance; do not open upstream Plezy merge requests or push to upstream.
- Acceptance contract: docs/narvia/feature-parity.json. All 90 requirements are mandatory. Danmaku and smart segment detection are explicitly excluded; manual FN TV intro/outro configuration and existing Plezy skip behavior remain required.
- Reuse Plezy capabilities when they overlap. Preserve all existing backends and platform build machinery. macOS desktop is mandatory for final delivery.
- The owner has started /goal. Current work is continuous feature implementation, regression fixes, distribution wiring and acceptance. Do not reopen preparation/design discussions. Implementation batches do not narrow the final contract.
- Keep SDKs, dependencies, caches, build outputs and temporary files within the project's designated workspace. Never persist credentials, diagnostic reports, operation logs or unrequested backups. Remove task temporary files at completion.
- Credentials are read only from the workspace .secrets directory, mode 700/600; never print secrets or submit them to GitHub or public CI.
- Real media permits reversible favorite, watched, progress, subtitle and identification tests, followed by restoration. Remove/delete only test media created by this task.
- Use CodeGraph before locating or changing code when .codegraph exists. Preserve source attribution and licensing. Generate model and translation code through existing scripts.
- Use the existing GitHub CI, Issues, PRs and milestones for project work. Ordinary implementation decisions and recoverable failures do not require repeated user questions during goal execution.
- Do not report completion until all required protocol, application, regression, release and macOS real-device acceptance criteria pass. No engineer-day estimates.

- NAS mutation exception explicitly required by owner: every NAS write, update or deletion must have a clear workspace record of intent, exact target, reason, prior state, outcome and restoration. These owner-required records override the generic no-operation-log rule. Keep records private, credential-free and off the NAS.
