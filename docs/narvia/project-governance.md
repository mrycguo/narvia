# Narvia GitHub 管理与持续交付

Narvia 使用公开独立仓库 mrycguo/narvia，保留 Plezy 历史与许可证，功能实现以完整飞牛契约为准。源码 remote origin 指向本项目，upstream 指向 Plezy 且 push URL 为 DISABLED。所有变更、测试和发行可追踪到 Git 提交，机器上不另外保存诊断副本。NAS 写入、修改和删除按所有者明确要求保留私有操作记录，该专项规则优先于通用不留操作日志规则。

## 分支和工作项

main 是集成分支，feature/fntv-* 用于功能，fix/* 用于缺陷，upstream/* 用于上游升级。通过 PR 进入 main，使用 squash merge，自动删除已合并分支；禁止 main 强推与删除。单维护者不设置需要另一位审阅者才能满足的规则，合并仍必须通过静态分析、测试和 macOS 构建。

GitHub Issues 保存 12 类功能工作项，正文引用 feature-parity.json 的稳定编号、参考代码、行为与验收条件；总目标用 milestone 关联。Issue 状态是工作进度，验收依据是对应提交的 CI 及真实服务/设备结果。bug、regression、fntv、parity、build、release、upstream 标签用于分类，CODEOWNERS 归项目所有者。PR 写明行为变化、功能编号和实际验证；AI 辅助贡献注明模型系列。

## 工作流

Narvia CI 在 main 推送、PR 和手动触发时运行。SDK 从 Flutter 固定 tag 克隆并验证完整提交，避免依赖浮动 stable 或缺失的下载清单。quality 安装主项目与 vendored wakelock 开发依赖，检查生成代码、翻译、工作流与发行守卫、格式和图标，执行分析并运行继承测试；macOS required build 使用 Plezy 的 Flutter/原生构建链。基线验证 artifact 不作为产品发行。

继承的 ci.yml 保留完整原生、格式、依赖、server 和 website 检查。继承 build.yml 保留 Android、iOS、macOS、Windows x64/arm64、Linux x64/arm64 构建与打包实现；独立发行配置调整其产品身份、签名条件和仓库地址。update-packages.yml 的原有发布权限与外部目标在独立维护版本接好前保持关闭。工作流不得推送 Plezy、使用 Plezy 的私有服务或借用其签名身份。

平台发行格式按 release-contract.json 固定到 Plezy 2.26.0 的实际 GitHub assets：23 个上游资产对应本项目独立前缀。后续上游增加发行格式时，在上游同步 PR 更新此契约。macOS 是 required check，其余平台保持构建与发行覆盖；失败不能用一个成功的平台产物覆盖。

## 发行身份与密钥

展示名 Narvia，仓库名 narvia，URL scheme narvia，包与 bundle 身份使用独立的 io.github.mrycguo.narvia 命名空间。内部不面向用户的 Kotlin/Dart 标识仅在构建与维护需要时保留。图标替换为本项目资产，保留原作者声明。公开发布前检查展示名、安装器、DMG、AppImage、Flatpak、MSIX、IPA/APK 及更新元数据。

更新源只指向 mrycguo/narvia。stable 和 prerelease 使用独立通道，版本与源提交、Plezy 基线和支持的影视版本一起记录。Sparkle/WinSparkle 更新使用项目自己的 Ed25519 密钥，私钥在 .secrets 中并写入 GitHub Actions Secret，公钥进入产品配置。Android 使用本项目自己的长期签名密钥；缺乏付费 Apple 身份时 Mac 采用 ad hoc 签名并如实标示公证状态，不假冒已公证。iOS 的安装与商店发行仍遵守 Apple 签名要求，未签名验证产物与可直接安装的商店产物分开标识。

Release 必须由已通过门禁的本仓库提交生成，校验版本、平台资产完整性、SHA-256、安装包内身份与更新目标；使用 draft release 汇总全部产物后发布，不能半成功就宣布完成。失败重跑只处理失败工作，不复用不匹配提交的产物。已有验证发行产物用于回退，数据库增量迁移维护降级条件，不自行创建用户未要求的备份。

## 安全与外部服务

工作流默认 contents:read，只有受信任发行任务获得 contents:write；不使用 pull_request_target 执行外部 PR 代码，不让 PR 读取发行秘密。外部 Actions 固定完整提交，保留上游的工作流与供应链检查。安全问题使用 GitHub private vulnerability reporting，普通问题使用 Issue 模板，禁止提交真实凭据或带 token 的媒体 URL。

独立版本不向 ice.plezy.app、bugs.plezy.app 或 Plezy 注册的 OAuth/Discord 应用发送流量。未配置自有集成时关闭对应集成的入口与发送路径。源码和依赖许可继续保留；直接复制 FlyNarwhal 的 AGPL 代码须处理许可证和声明，不能改文件头消除原义务。协议实现优先在 Plezy 架构内重写。

## 上游维护

定期检查 upstream/main，并在本项目维护分支合入。重点审查 MediaServerClient、MediaItem、Connection、Vault、档案绑定、缓存作用域、播放资源与能力契约变动。SDK、播放器运行时和依赖升级分别提交并运行全部门禁。FlyNarwhal 基线升级时以新源码对照更新功能契约，不能仅凭版本号声称兼容。

GitHub 运行日志、测试结果和发行资产承担正常的项目维护记录；除所有者明确要求的 NAS 操作记录外，不在虚拟机另建操作日志、诊断报告或临时核验目录。正式接口规范、功能契约、脱敏 fixture 与用户文档作为版本化项目资产维护。

## 已落实的仓库设施

仓库已建立 12 个功能 Issue 并归入 FN TV complete parity milestone。Narvia CI 执行质量门禁与 macOS 必需构建；Narvia draft release 校验受信任 main 构建、tag 与源码提交一致、23 项资产完整、SHA-256 和独立产品身份，再创建 draft release。NARVIA_RELEASE_READY 默认为关闭，完整功能与发行验收通过后由维护流程启用。草稿流程不把基线构建作为正式版本发布。

Android 签名与 Sparkle 更新秘密使用本项目自己的 GitHub Actions Secrets；公开配置仅包含更新公钥。NAS 专项操作记录保存在开发工作区私有 records 目录，不提交到 GitHub。

## 独立版本规则

首个完整适配正式版使用 Narvia 1.0.0，构建号从 1 开始独立递增。修复发布增加 patch，兼容性功能增加 minor，破坏配置或数据兼容性的变更增加 major；预发行采用 -alpha.N、-beta.N、-rc.N。Plezy 与 FlyNarwhal 的来源版本保留在 sources.lock.json 和版本说明中，不沿用上游版本号触发自动更新。Android 长期签名保持固定；更新公钥轮换必须先交付同时信任新旧密钥的过渡版本。

### Apple player binary downloads

All six iOS/macOS/tvOS SwiftPM locks retain the same mpv-build revision.
scripts/apple-binaries.lock.json records the binary URLs/checksums from that
revision's manifest and its SHA-256. scripts/cache_apple_binaries.py --check
rejects a mismatch with any platform pin. CI and release builds prefetch all
25 binary targets into SwiftPM's normal artifact cache before Flutter starts.

Each download uses a fresh query to avoid reusing a stale release redirect,
with four bounded attempts for transient HTTP errors (including the observed
618), timeouts and incomplete transfers. Every restored cache entry is hashed;
each downloaded archive must match the upstream checksum before atomic install.
SwiftPM still verifies the original manifest checksum. No package pin, binary
checksum, signing identity or TLS check is relaxed. Tests cover 618 retries,
truncated downloads, corrupt caches, checksum rejection and platform lock drift.
The observed 618 response alone does not establish its service-side cause.
