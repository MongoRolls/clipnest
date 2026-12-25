# ClipNest 分发与上架指南

本文记录将 ClipNest 分发给其他用户的操作步骤，以及未来如需上架 Mac App Store 时针对当前代码库的适配清单。日常本地构建与自签名开发配置见 [README.md](../README.md)。

## 分发方式对比

| 方式 | 费用 | Gatekeeper / 权限体验 | 适用场景 |
| --- | --- | --- | --- |
| 临时签名 ZIP | 免费 | 首次需去隔离属性；每次更新后辅助功能权限均可能需 `−` 移除再 `+` 重加 | 少数熟人内测 |
| 独立分发（Developer ID + 公证） | Apple Developer 付费账号（$99/年） | 零拦截直接打开；升级自动保留辅助功能与钥匙串授权 | **推荐**：公开分发、保留完整功能 |
| Mac App Store（沙箱版） | 同一个 Apple Developer 付费账号 | 商店分发自动更新；需补 App Sandbox 适配并通过苹果审核 | 面向大众商店分发或收费 |


## 一、小范围试用（无付费账号）

1. 使用临时签名构建通用包（不要用个人 `Apple Development` 证书发给别人）：
   ```sh
   CODESIGN_IDENTITY=- bash macOS/build.sh
   ```
2. 分发 `artifacts/macos/ClipNest-macOS-universal.zip`。
3. 对方解压拖入 `/Applications` 后，执行一次去隔离属性再打开：
   ```sh
   xattr -dr com.apple.quarantine /Applications/ClipNest.app
   ```

---

## 二、独立公开发布（Developer ID 签名 + Apple 公证）

独立分发无需开启 App Sandbox，完整保留当前全部功能（包括剪贴板文件存在性校验、默认直接粘贴与置顶贴图）。

### 1. 准备证书

- 加入 Apple Developer Program，在开发者后台或 Xcode 中创建并安装 **Developer ID Application** 证书到登录钥匙串。
- 始终保持相同的 `TeamIdentifier` 与 `CFBundleIdentifier`（`com.clipnest.mac`），避免用户升级后出现辅助功能或钥匙串权限失效。

### 2. 开启 Hardened Runtime 与时间戳签名

运行构建脚本时指定 Developer ID Application 签名身份。脚本核验证书扩展后附加 `--options runtime --timestamp`。联网获取可信时间戳失败时构建会报错。

```sh
CODESIGN_IDENTITY="Developer ID Application: 证书名称 (TEAMID)" bash macOS/build.sh
codesign -dv --verbose=4 artifacts/macos/ClipNest.app
```

> 签名后实机复测全局热键、Vision OCR、钥匙串、直接粘贴和贴图 PNG 保存。

### 3. 提交 Apple 公证与装订票据

```sh
# 首次保存公证凭据到本机钥匙串（App 专用密码或 App Store Connect API Key）
xcrun notarytool store-credentials "clipnest-notary" \
  --apple-id "<Apple ID>" --team-id "<Team ID>" --password "<App 专用密码>"

# 提交带 Hardened Runtime 签名打包的 zip 公证并等待结果
xcrun notarytool submit artifacts/macos/ClipNest-macOS-universal.zip \
  --keychain-profile "clipnest-notary" --wait

# 将公证票据装订到 .app（支持离线校验）
xcrun stapler staple artifacts/macos/ClipNest.app

# 本地校验 Gatekeeper（应输出 accepted / Notarized Developer ID）
spctl -a -vvv -t exec artifacts/macos/ClipNest.app
```

装订完成后，重新把 `artifacts/macos/ClipNest.app` 打包为最终 `.zip` 或 `.dmg` 发布到 GitHub Releases / Homebrew Cask。

### 4. 账号与证书到期影响

- **已发布的旧版本不会失效**：只要签名时带了 `--timestamp` 并完成公证装订，即便付费账号停续或 5 年后证书自然过期，已发布的安装包依然可正常安装运行（除非证书被主动吊销）。
- **付费账号未续费期间**：无法提交新版本公证、无法续签/新申请证书；若上架了 Mac App Store，商店内会暂时下架。续费同一账号后恢复全部能力，且 `TeamIdentifier` 不变。

---

## 三、后续上架 Mac App Store 适配清单

独立版与 App Store 版可并存，建议保留当前独立版构建不变，另行通过编译条件（例如 `-DAPP_STORE`）与独立打包脚本（如 `macOS/release-mas.sh`）输出商店版，避免影响独立版行为。

### 1. 沙箱版验收

用实际签名的沙箱包检查数据目录、文件选择与保存、贴图、OCR、登录项，以及授权前后的直接粘贴。

- [ ] 从容器外复制文件，在 ClipNest 中选中该记录，再回到访达粘贴。检查源路径访问权限，验证回填能否完成。
- [ ] **新增沙箱权限文件（如 `macOS/ClipNest-MAS.entitlements`）**：
  - `com.apple.security.app-sandbox = true`
  - `com.apple.security.files.user-selected.read-write = true`（因贴图通过 `NSSavePanel` 另存为 PNG，不能仅申请 `read-only`；`read-write` 同时覆盖 `NSOpenPanel` 读取与 `NSSavePanel` 写出）
- [ ] **补齐 `macOS/Info.plist` 的 App Store 字段**：
  - `LSApplicationCategoryType`（如 `public.app-category.productivity`）
  - `ITSAppUsesNonExemptEncryption`（按实际情况申报：应用使用 `CryptoKit` AES-GCM 加密本地数据库，需同步在 App Store Connect 填写出口合规说明）
  - `NSHumanReadableCopyright`（建议补充）
- [ ] **审视默认直接粘贴策略**：
  - 评估在 `APP_STORE` 构建中是否将 `AppSettings.directPaste` 默认改为 `false`（用户勾选开启时再请求辅助功能权限），确保审核员无辅助功能权限时首次使用体验顺畅、减少审核追问。
- [ ] **复查非标准目录应用元数据读取（`macOS/Sources/Core/AppMetadataCache.swift`）**：
  - 实机确认沙箱下读取 `/Applications` 与用户目录应用的名称回退是否符合预期。
- [ ] **数据隔离说明**：
  - 沙箱容器的数据目录与钥匙串域独立于非沙箱版；若用户从独立版迁到商店版，不会自动继承旧历史与密钥，必要时在文档中注明。

### 2. Apple 后台与提审步骤

- [ ] 在 Apple Developer 注册 App ID（`com.clipnest.mac`），准备：
  - **Apple Distribution** 证书（签名 `.app`）
  - **Mac Installer Distribution** 证书（签名 `.pkg`）
  - **Mac App Store Provisioning Profile**（打包时放入 `ClipNest.app/Contents/embedded.provisionprofile`）
- [ ] 使用 `--entitlements` 签名 `.app`，再通过 `productbuild` 打成 `.pkg`：
  ```sh
  productbuild --component artifacts/macos/ClipNest.app /Applications \
    --sign "3rd Party Mac Developer Installer: <Team>" \
    artifacts/macos/ClipNest-MAS.pkg
  ```
- [ ] 在 App Store Connect 创建应用，补齐商店文案、截图、隐私政策 URL 与隐私标签（声明数据仅存本机、不收集上传）。
- [ ] 在审核备注中说明剪贴板历史功能用途，以及为何可选“直接粘贴”需要用户手动授予辅助功能权限。
- [ ] 通过 Transporter 或 `xcrun altool` 上传 `.pkg` 并提交审核。

---

## 四、排查备忘：辅助功能“开关已开但仍未授权”

- macOS 的**辅助功能**权限（TCC）绑定应用的代码签名要求（`csreq`）。使用临时签名重新编译、从临时签名切到正式证书、或更换签名证书后，系统设置里可能依然显示蓝色开启，但 `AXIsProcessTrusted()` 实际返回 `false`。
- 仅关闭再打开开关不会更新旧 `csreq`，需在「系统设置 → 隐私与安全 → 辅助功能」中选中 ClipNest，点 **`−` 移除** 后重新 **`+` 添加**，或执行：
  ```sh
  tccutil reset Accessibility com.clipnest.mac
  ```
  再重新勾选。
- 切换为固定证书（本地 `ClipNest Local` 或 `Developer ID`）且保持同一 `CFBundleIdentifier`（`com.clipnest.mac`）后，后续同证书版本更新不会再触发此问题；本地运行 `bash macOS/install.sh` 也会自动提取并沿用 `/Applications/ClipNest.app` 已有的签名证书指纹与签名要求。
