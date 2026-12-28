# Quota 3.0 升级与回滚说明

## 兼容范围

- 直接升级来源：TokenMonitor v2.0.1（main `e92abfb`），并兼容 v1.10 的 DeepSeek/Codex 账号字段。
- 保留：账号 UUID、名称、预警线、启用状态、旧字段 `codexAuthPath` / `codexCredentialKind` / `codexAccountID`、原凭据引用、旧 UserDefaults 键（`menuBarRotateSeconds`、`menuBarPinnedProvider`、`menuBarShowsBalance`、`refreshIntervalMinutes`、`defaultAlertThreshold`、`launchAtLogin`、`grokAutoSeedDone`、`codexAutoSeedDone`、`geminiAutoSeedDone`、`credentialMigrationDone`）。
- 保留数据目录 `~/Library/Application Support/Token查询/`、旧加密凭据文件和旧钥匙串服务名 `com.hdc.tokenmonitor.apikey`。应用标识 `com.hdc.tokenmonitor`、可执行文件名 `TokenMonitor`、LSUIElement 不变。
- 旧 DeepSeek 账号会被识别为 API Key 类型；若本机加密文件里没有对应 Key，界面提示重新录入。不会自动创建、覆盖或静默恢复已删除账号。

## 升级前备份

Quota 首次在真实环境启动且迁移版本低于 3 时，在任何新格式写入之前：

1. 在 `~/Library/Application Support/Token查询/Backups/v2.0.1-<Unix 时间戳>/` 创建备份目录（权限 700）。
2. 复制 `accounts.json`、`accounts.unknown.json`、`credentials.json`、`credentials.vault.json`（存在时），备份文件权限 600。
3. 保存 `preferences.json`（仅本应用相关键，排除系统键）。
4. 备份失败则中止迁移，保留原数据并显示警告，不标记完成。

备份不进入仓库，不进入 DMG/PKG，也不会上传。

## 迁移行为

- 逐条解码账号，未知或损坏记录保留原 JSON 对象并在保存时写回；无法解码的原始文件另存 `accounts.json.broken`。
- 旧设置优先：若旧版使用了轮播间隔，则升级为「轮播」并沿用秒数；若旧版固定了服务商且不轮播，则升级为「固定」并映射到该服务账号；否则使用新安装默认「智能」。
- 写入后回读校验数量一致才设置 `quotaMigrationVersion = 3`；迁移可重复执行，不会重复显示更名提示。
- 更名提示：`Token查询 已更名为 Quota，账号和设置已保留`，仅迁移成功后显示一次（`quotaRenameNoticeShown`）。

## 凭据与钥匙串

- 保留 v2 的 AES-GCM 密文文件格式、HKDF 参数和 `Token查询.credentials.v1` info，确保 v2 凭据可读。
- 新写入的 DeepSeek API Key 使用同一 CredentialStore（文件权限 600）。
- **Keychain 迁移未启用**：在临时 ad-hoc 签名下，程序无法验证重建后稳定读取；因此没有把旧钥匙串条目迁移进新文件，也没有删除旧条目。现有 v2 文件加密路径继续兼容，其局限是同用户进程可解密。
- Grok 续期仍只写回 `auth.json` 的 `key` / `refresh_token` / `expires_at`，使用文件锁、重新读盘和原子替换；Codex 凭据只读，不自动续期；Gemini 凭据只读、不回写。

## 安装（不覆盖现有已安装版本）

未经确认，本次交付不执行安装。验收时：

1. 退出正在运行的 Token查询 和 Quota。
2. 如需保留旧版，先将旧应用移到其他目录或保留原安装包。
3. 从构建脚本打印的输出目录选择 `Quota.app` 拖入「应用程序」，或运行同目录的 `Quota-3.0.0.pkg`。安装包安装路径为 `/Applications/Quota.app`。
4. 首次打开因 ad-hoc 签名需右键「打开」一次；这是本地未公证构建的限制。
5. 不要让旧版和新版同时运行：二者使用同一 bundle id，会争用菜单栏入口、登录项和通知。

## 回滚

1. 退出 Quota。
2. 从 `Backups/v2.0.1-<时间戳>/` 恢复 `accounts.json`、`credentials.json`、`credentials.vault.json`；如需要，恢复 `preferences.json` 中对应键。
3. 启动旧版 Token查询。回滚后的账号文件不包含 Quota 3 的新服务商时可直接使用；若包含 DeepSeek 等旧版不认识的记录，旧版会保留但忽略。
4. 如旧版曾使用 Keychain 中的 Key，旧条目仍在，未被 Quota 删除。

## 验证状态

- 自动测试覆盖：v1/v2 账号字段解码、DeepSeek 旧记录恢复、未知记录保留、空列表防覆盖、备份权限、迁移幂等、旧设置映射、DeepSeek 缺 Key 提示。
- 未用真实用户账号/凭据执行升级；以上为隔离临时目录与假数据验证。安装覆盖与回滚真机演练待用户验收时执行。
