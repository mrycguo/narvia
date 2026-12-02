# Narvia 飞牛影视完整适配实施契约

Narvia 在 Plezy 上增加飞牛影视独立后端，功能范围以 FlyNarwhal 固定基线中已经实现的能力为准。相同功能采用 Plezy 的现有方案。项目所有者明确排除弹幕、智能片段检测和用于这两项功能的飞鲸附加后端；手动片头片尾配置与 Plezy 已有跳过能力保留。功能契约详见 feature-parity.json，包含 12 类、90 项必须通过的要求。

项目在 GitHub 独立维护，不向 Plezy 请求合并。发行类型继承 Plezy，macOS 桌面客户端是必须完成的平台。内部实现顺序不改变完整目标，不将网盘、直播、字幕管理或 FN Connect 划出交付范围，不提供工程师人日估算。

## 固定基线

Plezy 固定提交 b3d4e66da12e340c8653c777f85aef5bb777ad97，版本 2.26.0+160；FlyNarwhal 固定提交 f39566ddb53530ceaa74d5d1220fc8dc4bf63db3，版本 2.4.1。Flutter 固定为 3.47.1，提交 6655482ec06e547f90abf8ae7590466f4415978d，对应 Dart 3.13.1。锁文件、Git 依赖提交和 mpv-build.lock.json 一并固定，SDK 与依赖升级单独审阅。

两个源码库使用 CodeGraph 建立索引，阅读覆盖认证、连接、模型、库、详情、人物、收藏、目录管理、播放、字幕、网盘、直播、设置、构建和发布。Flutter SDK 与工具放在专用工作区，缓存和临时目录由 scripts/env.sh 定向。已有 gh 授权原地使用，不复制令牌，不改变全局代理。

## 架构和改动边界

飞牛接口独立于 MediaBrowser API。新增 MediaBackend.fntv，usesMediaBrowserApi=false，dialect=null；新增 FnTVConnection、FnTVClient、FnTVAuthService、FnTVTransport 和 FnTVSigner。沿用 Plezy 的 http、异常体系、Provider、Drift、媒体浏览与播放器，不引入 FlyNarwhal 的 Dio、Riverpod、Fluent UI 或 media_kit 作为替代栈。

MediaItem 是 Freezed sealed union。新增 FnTVMediaItem，并同步合成条目工厂、backend getter、JSON 往返、模式匹配及生成文件。飞牛 Movie / TV / Season / Episode / Directory / Video / LiveChannel 映射为中性媒体类型；目录保留原始类型供文件夹导航和播放解析使用。

连接接入 ConnectionRegistry、ProfileConnectionRegistry、ActiveProfileBinder 和 MultiServerManager。新增连接、编辑、重新认证、删除、借用、头像、后台任务关闭及无引用连接清理必须保持完整生命周期。服务器身份使用实际 sys/config 响应中的 server_guid，账号身份使用 user/info.guid；两者独立于当前 URL 和 token。客户端、缓存、观看队列按服务器和用户复合身份隔离，profile 切换用 generation/epoch 拒绝旧请求写回。

CredentialVault 扩展 fntv 的 token、Cookie 和网关授权等敏感字段；当前保护机制的密钥位于应用偏好中，不宣称其为系统 Keychain。记住密码功能保持明确开关并加密保存。凭据丢失或校验失败进入重新认证，不清空其他账号的数据。

完整对齐包含 Plezy 当前没有的前端入口：飞牛字幕管理、NAS 文件选取、重识别、不同删除语义和网盘播放模式控制。上述入口沿用 Plezy 的组件、导航、主题、本地化、键盘与遥控焦点体系。

## 官方协议

直接登录 POST /v/api/v1/login，body 为 username、password、app_name=trimemedia-web。成功响应 code=0，token 在 data.token。Authorization 直接使用 token，Cookie 使用 Trim-MC-token；不增加 Bearer 前缀。

Authx 为 nonce、毫秒 timestamp、sign。签名源为 apiKey_path_nonce_timestamp_payloadMd5_apiSecret，再进行 MD5。JSON body 的序列化结果先生成并复用相同字节发送；GET 参数按参考实现排序、过滤 null 并形成 k=v&...。multipart 上传遵循参考实现的非 JSON 签名行为，不能对文件字节套用 JSON 摘要。注入时钟和 nonce，使签名测试具有独立预期值。

x-trim-client=web 和 x-trim-client-version=616 集中定义，并测试 IPTV 库的返回。FN Connect 使用 mode=relay；访问码通过 access_code_verify 建立网关会话；NAS 网页授权码通过 /v/api/v1/auth、source=Trim-NAS 交换影视 token。网关 HTML 与登录失效、无权限、业务错误、离线、取消分别映射为可理解的错误。

认证头只发送到已认可的连接 origin。重定向不得带凭据到其他域名；不全局关闭 TLS 校验。只读操作按语义重试，写操作不盲重试。错误不伪装为成功或空媒体库。

## 接口映射

| 功能 | 飞牛端点 | Narvia 接入 |
| --- | --- | --- |
| 用户与退出 | user/info、user/logout | 认证、健康与退出 |
| 库与统计 | mediadb/list、mediadb/sum | 媒体库 |
| 库分页 | POST item/list | 库、分类和文件夹 |
| 分类标签 | tag/list、tag/genres、tag/{name} | 题材、技术属性、地区、年份、识别与已看过滤 |
| 用户偏好 | user/getData、user/setData | 库、文件夹和 IPTV 排序布局 |
| 搜索 | search/list | 影片、剧、人物、频道及其他 |
| 详情与人物 | item/{guid}、person/{guid}、person/item/list、person/list/{guid} | 详情、演职员与人物作品 |
| 季与集 | season/list/{guid}、episode/list/{guid} | 季集层级与队列 |
| 收藏与已看 | favorite/list、item/favorite、item/watched | 收藏分类与状态操作 |
| 继续观看 | play/list、DELETE play/record | 续播与移除记录 |
| 管理 | item/refresh、scrap/rescrap、DELETE item/{guid} | 元数据刷新、重新识别及两种删除语义 |
| 媒体与播放 | play/info、stream/list/{guid}、stream、play/play | 版本、轨道和播放协商 |
| 原画 | media/range/{mediaGuid} | 标准 HTTP Range 直连 |
| 转码 | media/p | 状态、画质、音轨、字幕和退出 |
| 进度 | play/record | 点播与直播记录 |
| 手动片头片尾 | play/setConfigByItem | 手动跳过配置 |
| 字幕播放 | subtitle/dl/{guid} | 外挂 sidecar |
| 字幕管理 | subtitle/search、download、predownload、mark、del、upload/{mediaGuid} | 搜索、下载关联、其他集任务、NAS关联、删除和本地上传 |
| NAS 文件 | server/getAppAuthorizedDir、server/path | 授权目录和字幕文件选取 |
| 海报 | sys/img | 图片资源、宽度参数和缓存 |

除访问码网关外，表中官方端点前缀为 /v/api/v1。具体 HTTP 方法、参数与响应以固定基线的 RemoteDataSource 调用点为准。itemDetail 常量并不等于实际调用的 item/{guid}；subtitle/download 管理操作与 subtitle/dl 内容读取分开实现。

page/page_size 从 1 开始，适配层将 Plezy 的任意 start/size 窗口转换为足够的服务端页并裁剪，处理分页大小变化和取消。普通库用 ancestor_guid，fv_* 文件夹用 parent_guid 和 exclude_grouped_video=0。其他视频包含 Directory 和 Video。

guid 保留字符串。音视频及字幕 index 与 guid 保存双向映射。播放秒数转为应用 Duration/毫秒，bps 转应用 kbps；添加时间等字段按各自时间单位单独处理。媒体元数据不保存 token、Cookie、带认证的 URL 或过期 CDN URL。

## 播放与网盘

初始化为 play/info → stream → 原画 media/range 或转码 play/play。FnTVPlaybackSession 保存 item/media/video/audio/subtitle guid、实际轨道 index、播放方式、playLink、直连记录 UUID 与时间基准。统一 PlaybackInitializationResult 只承载中性结果及必要资源契约，播放器继续由 Plezy 管理。

media/p 的 req 使用 media.transcodeStatis、media.resetQuality、media.resetAudio、media.resetSubtitle、media.quit。转码目标按后端和设备能力选择 h264/hevc；强制 H264/SDR、原画恢复、预设和自定义质量均纳入契约。seek、换版本、切集、打开失败、取消和退出释放对应会话，直连不发送转码退出。

play/record 携带正确各级 guid、轨道、质量、秒位置、时长、设备和 play_link。直连记录使用独立会话 UUID，转码使用服务端 playLink。PlaybackReportSession 负责开始、心跳、暂停和最终停止的顺序。服务器已看阈值和自动标记行为通过测试媒体对照确认，再设置 watchedThreshold 与 marksWatchedOnPlaybackStopped，避免双重标记。

网盘与 STRM 全部保留：百度和夸克 NAS range 代理；阿里和 123 原始 CDN；115 原始直连及 wp/m3u8 音轨路径；夸克 CDN 分片预取、取消、Range、背压；STRM 服务端解析 URL；其他和未知类型的容错。网盘模式与质量按用户和提供方持久化，保持原始质量索引。

扩展按播放资源提供请求头的契约。NAS token/Cookie 不传给第三方 CDN；验证 HLS 清单、分片与重定向的原生播放器行为。对无法由播放器保证头部隔离的路径使用应用内受控资源代理，测试 Range、连接关闭、背压及 URL 有效期，不用关闭安全验证换取播放成功。

## 字幕与直播

内封文本、位图、外挂文件和烧录字幕分别建模。ASS 定位标签、SRT、PGS/SUP、强制字幕、默认选择、关闭、偏移、位置、字号以及 HLS/WebVTT 时间轴实际渲染通过验收。烧录后不重复绘制客户端字幕。

字幕管理在详情和播放器均提供：在线搜索、下载并关联、其他集相似字幕任务、NAS 目录选取与关联、本地 multipart 上传、外挂删除与轨道刷新。已关联业务码 -50 按已有状态处理，不能当通用网络失败。

直播接入 FnTVLiveTvSupport，保留频道列表、分类搜索、收藏、排序布局、多线路、切台、重试及直播专用记录。直播 UI 复用 Plezy，点播时间轴不用于不可 seek 的直播。FlyNarwhal 没有实现的 DVR 录制接口不虚构为协议能力。

## 完成条件

90 项功能要求逐项关联实现、自动化测试和适用平台验收，不能用关闭入口或标为可选来消除未完成项。新协议测试包含确定性签名、envelope 错误、分页、JSON 往返、时间与码率单位、认证作用域和 multipart。隔离测试包含同 NAS 多账号、切档案、过期凭据、删除连接和离线观看状态归属。

真实服务验证登录、库、搜索、详情、原画/HLS、音轨字幕、续播、观看状态、网盘、IPTV 和管理权限。日常媒体只执行授权的可逆操作并恢复原状态；条目移除与文件删除只对本任务创建的测试媒体执行。所有 NAS 写入、修改和删除均按用户要求在虚拟机工作区私有操作记录中保留意图、具体对象、原状态、结果与恢复情况，不在 NAS 另建日志或备份目录。权限拒绝是受限账号的正确行为，不等于管理员功能已经验收。

macOS 发布包必须在 Mac 上完成连接、渲染、真实播放、字幕音轨、进度回写、退出恢复及升级安装验证。Linux/Windows/Android/iOS/tvOS 继续使用继承的平台测试和构建。代码生成、格式、静态分析、单元与 widget 测试、相应原生测试及原有 Plex/Jellyfin/Emby 回归共同构成合并门禁。

## 开发前输入和自主执行

产品名 Narvia，仓库 mrycguo/narvia，公开、独立维护，upstream 只读。目标发行矩阵沿用 Plezy，macOS 为强制交付。凭据只在虚拟机工作区受限文件读取，公开 GitHub Actions 不接触真实 NAS 凭据。实体设备与签名资源按已授权的访问条件使用；没有付费签名身份时采用独立的 ad hoc / 自有签名渠道，不能宣称已通过 Apple 公证或应用商店审核。

用户开启 /goal 后，代理按功能契约持续实现、验证、修复和维护 GitHub 工作项。常规设计、测试失败、依赖下载和平台构建问题自主排查，不为内部工作批次或普通技术选择请求重复确认。不完成全部必需条件，不将目标标为完成。

### 可复现的协议验收入口

test/services/fntv/fntv_cloud_http_test.dart 使用两个真实 loopback HTTP
来源模拟 NAS 和 CDN，检查来源凭据隔离、各类网盘路由的 Range 字节、质量、
过期回退、NAS 模式恢复和 HLS 音轨切换。这是受控协议证据，不代表真实网盘
账号播放。fntv_range_bridge_cancellation_test.dart 检查停滞 CDN 读流的及时取消、
同一桥上其他读流的可用性及截断响应拒绝。

原生点播、外挂字幕和 HTTP IPTV 由 FnTVResourceProxy 向播放器交付无凭据的
loopback URL。来源地址以会话内 AES-GCM 密钥封装，每次重定向和 HLS 子资源按
目标 origin 重新选取凭据；TLS 沿用准确的服务器证书授权，不允许 HTTPS 降级。
会话关闭回收代理、读流和密钥，进度回报保留原始 GUID 与 playLink。
fntv_resource_proxy_test.dart 覆盖真实 HTTP 重定向、完整 HLS URI 重写、
Range、HEAD、取消和链接失效；fntv_certificate_store_test.dart 通过真实 TLS
验证授权、撤销和降级拒绝。设置 NARVIA_FNTV_NATIVE_PROXY_TEST=true 和环境变量
NARVIA_LIBMPV_PATH 后，同一测试使用真实 libmpv 消费虚构凭据的重定向媒体，
检查时间推进及 CDN 未收到 NAS 凭据；默认 CI 不依赖本机 libmpv。

实服测试保持显式 opt-in，除 NARVIA_FNTV_NAS_TEST 外还必须提供
NARVIA_FNTV_SAMPLE_ID，指定私有创建清单中的自建样本；默认测试不会访问 NAS。
桌面与协议验收共用 scripts/narvia/acceptance_journal.dart，在写入前记录
prepared，随后明确记录 completed 或 failed；补偿尝试不会将失败改写为成功。
