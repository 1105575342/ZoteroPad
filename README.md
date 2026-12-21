# ZoteroPad (HarmonyOS NEXT)

面向 **HarmonyOS NEXT 平板（MatePad + M-Pencil）** 的独立开源 Zotero 客户端，专注**原生低延迟手写体验**与**跨端原生 `ink` 批注同步**，不依赖电脑常开，不自建中转服务器。

---

## 核心特性

### 已实现（Phase 0 + Phase 1 MVP）
- **Zotero 账号直登（OAuth 1.0a）**：内置 `@kit.ArkWeb` 隐私模式授权页与 RFC 5849 HMAC-SHA1 签名流程，登录即自动换取 API Key；支持授权前核验实际权限范围（`GET /keys/current`）。
- **安全只读拉取（`pullOnly`）**：首次登录主文献库时默认**仅只读拉取**（全程仅发送 `GET`，不触碰上传队列），安全同步在其他设备添加的论文到本地阅读；确认后可随时开启完整双向同步。
- **测试库写入门禁**：支持按库隔离凭据与显式测试库白名单登记，防止开发/测试阶段误写入个人主库。
- **独立文献管理与 PDF 导入**：支持本地新建文献条目、通过系统 `DocumentViewPicker` 导入本地 PDF、分块 MD5 计算与 Zotero File Uploads v3 三步直传（支持 `exists: 1` 秒传、HTTP `204` 注册确认与 MD5 回读校验）。
- **多页 PDF 阅读与原生手写**：
  - `@kit.PDFKit` 按页懒渲染 + 5 页 LRU `PixelMap` 缓存 + 真实 `CropBox` / `Rotate`（0°/90°/180°/270°）坐标映射。
  - ArkUI 自绘矢量墨迹层 + `TouchEvent.getHistoricalPoints()` + `@kit.Penkit` `PointPredictor` 报点预测 + `stylusInteraction`（笔身双击在「当前工具 ↔ 上次工具」间切换，独立区分轻捏与笔尾键）。
  - **笔手隔离**：手写笔（`SourceTool.Pen`）负责书写/擦除，手指（`SourceTool.Finger`）负责双指缩放与平移，笔尖接触期间锁定视口手势。
  - **可插拔笔迹优化**：支持可选本地平滑拟合与 `@kit.Penkit` `InstantShapeGenerator` 一笔成形，**始终持久化原始 `rawPdfPoints`** 并支持「恢复原迹」，绝不把手写转印刷体（OCR）冒充字迹美化。
- **跨端原生 `ink` 批注同步**：直接写入 Zotero 原生 `annotationType: "ink"` 子条目（不烘焙、不覆盖原 PDF），按 UTF-8 字节数自动拆批（`<= 48,000` 字节，低于 Zotero 服务端 65,535 字节限制），支持断网缓存、崩溃恢复（`IN_FLIGHT` 回收）、`Zotero-Write-Token` 幂等与 `429 Retry-After / Backoff / 409` 退避。

### 规划中（Phase 2 / Phase 3）
- 分类树、标签、HTML 富文本笔记完整编辑与双向同步
- 个人库 **WebDAV** 附件同步（坚果云 / Nextcloud / 群晖，遵循 Zotero `.zip` + `.prop` 规范）
- 导出带批注通用 PDF 副本（可选独立功能）
- 后期受控 AI 辅助（仅处理用户主动选中的片段/批注，不默认上传文献库）

---

## 项目结构

```text
ZoteroPad/
├── AppScope/                             # 应用级配置与图标资源
├── entry/src/main/ets/
│   ├── core/
│   │   ├── AppServices.ets               # 单例服务容器、互斥锁与测试库写入门禁
│   │   ├── model/                        # Zotero 领域模型、Outbox 模型、SyncContracts 契约
│   │   ├── network/                      # ZoteroApiClient (Web API v3 + RCP 下载)、ZoteroOAuthClient (OAuth 1.0a)
│   │   ├── storage/                      # RdbHelper (SQLite 多库隔离)、CredentialStore (AssetStore)、AccountConfigStore
│   │   └── sync/                         # SyncEngine (Push/Pull/pullOnly、412 冲突与退避)
│   ├── features/
│   │   ├── library/                      # LibraryRepository、PdfImportService (MD5 分块计算)
│   │   └── reader/
│   │       ├── pdf/                      # PdfDocumentEngine (LRU 缓存)、PdfCoordinateMapper、PdfProbeHelper
│   │       ├── ink/                      # InkCanvasLayer、InkSyncMapper、StrokeCompressor、BeautifierAdapter、ToolStateMachine
│   │       └── stylus/                   # StylusEventBridge (doubleTap / squeeze)
│   └── pages/                            # Index、LibraryPage、ReaderPage、SettingsPage、OAuthLoginPage、ProbeStylusPage
└── tools/zotero-ink-probe/               # 独立 Node.js CLI 探针与坐标变换单元测试
```

---

## 快速开始

### 1. 使用 DevEco Studio 运行到真机
1. 使用 **DevEco Studio**（HarmonyOS SDK `26.0.0` / `modelVersion 6.1.0`）打开本目录。
2. 连接 HarmonyOS 平板（如 MatePad Pro 13.2 + M-Pencil Pro），在 `File > Project Structure > Signing Configs` 勾选自动签名。
3. 点击 **Run (`entry`)** 安装到平板。

### 2. 配置 Zotero 账号直登（OAuth 1.0a，仅首次需要）
1. 访问 [https://www.zotero.org/oauth/apps](https://www.zotero.org/oauth/apps) 创建一个 OAuth 应用：
   - **Application Name**：任意不含 `Zotero` 的名称（如 `ScholarPad`）
   - **Application Type**：`Client`
   - **Callback URL**：`https://localhost/zoteropad/oauth/callback`
2. 打开平板上的 **ZoteroPad -> 账号设置 -> OAuth 应用配置**，填入申请到的 `Client Key` 与 `Client Secret` 并保存（仅加密存入本机系统 **Asset Store Kit**，不写入配置文件或代码库）。
3. 保持默认勾选 **仅只读拉取**，点击 **使用 Zotero 账号登录** 即可直接输入 Zotero 账号密码授权并拉取云端文献。

### 3. 命令行编译与单元测试
```bash
# 运行 PDF 坐标变换单元测试
cd tools/zotero-ink-probe && npm test

# 使用本机 DevEco CLI 构建 HAP
cd ..
export DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk
export JAVA_HOME=/Applications/DevEco-Studio.app/Contents/jbr/Contents/Home
export PATH="$JAVA_HOME/bin:$PATH"
/Applications/DevEco-Studio.app/Contents/tools/ohpm/bin/ohpm install
/Applications/DevEco-Studio.app/Contents/tools/hvigor/bin/hvigorw assembleHap --no-daemon
```

---

## 安全与隐私说明
- 所有敏感凭据（Zotero API Key、OAuth Client Key / Client Secret）均通过 HarmonyOS **`@kit.AssetStoreKit`**（`DEVICE_UNLOCKED`）加密存储，不写入 SQLite、`Preferences`、`rawfile` 或日志。
- 仅申请最小网络权限 `ohos.permission.INTERNET`；本地 PDF 导入与导出均通过系统文件选择器临时授权，不申请全局存储读写权限。
- 附件下载重定向经由 `@kit.RemoteCommunicationKit` 手动处理，绝不向第三方对象存储转发 `Zotero-API-Key`。
