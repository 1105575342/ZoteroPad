# ZoteroPad (HarmonyOS NEXT)

独立鸿蒙平板 Zotero 客户端（原生手写体验）。

## 当前阶段：Phase 0 可行性双探针与核心底座

- `tools/zotero-ink-probe/` (`T0.1`)：独立 Node.js CLI 探针，用于验证 Zotero Web API v3 文件上传与原生 `ink` 批注在 Mac 官方 Zotero 的精确渲染与坐标校准。
- `entry/src/main/ets/pages/ProbeStylusPage.ets` (`T0.2`)：真机设备信息、M-Pencil Pro 事件隔离（`doubleTap` / `squeeze` / 笔尾键 `onKeyEvent` 探测）、`SourceTool.Pen` vs `SourceTool.Finger` 分离与 `@kit.PDFKit` 探测页。
- `entry/src/main/ets/core/` & `features/reader/pdf/PdfCoordinateMapper.ets` (`T0.3`)：核心模型、PDF 坐标变换矩阵、DP 抽稀、可插拔字迹美化适配器、SQLite Outbox 与 Asset Store Kit 凭据存储。
- `entry/src/main/ets/features/reader/ink/` (`T0.4`)：ArkUI 自绘矢量墨迹层（支持 `getHistoricalPoints()` + 条件启用 `PointPredictor`）、橡皮擦命中检测与双击工具切换状态机。

## 快速验证命令

### 1. 运行 T0.1 坐标变换单元测试
```bash
cd tools/zotero-ink-probe
npm test
```

### 2. 编译 HarmonyOS HAP（使用本机 DevEco CLI）
```bash
/Applications/DevEco-Studio.app/Contents/tools/ohpm/bin/ohpm install
/Applications/DevEco-Studio.app/Contents/tools/hvigor/bin/hvigorw assembleHap --no-daemon
```

> 安全提醒：测试 Zotero 账号凭据仅通过环境变量 `ZOTERO_TEST_API_KEY` / `ZOTERO_TEST_USER_ID` 传入，严禁写入代码库或日志，严禁使用主文献库进行开发调试。
