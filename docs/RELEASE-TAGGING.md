# 打工作区统一 tag（GitHub Actions）

工作区里的六个独立仓库（`goim`、`goim-business`、`goim-deploy`、`goim-web-chat`、`goim-sdk-core`、`goim-sdk-js`）在发版时打同一个 tag 名，形如 `goim-all-2026.12.21`。本仓库的这批 tag 由
[.github/workflows/create-tag.yml](../.github/workflows/create-tag.yml) 创建。

这条流水线只做一件事：**创建并推送 tag**。它不构建镜像、不生成部署产物、不上传 Release（完整版流水线在 `goim-pc`，与本文无关）。

## 怎么触发

只有手动触发，不监听 push，避免日常提交误打 tag。

1. 仓库页面 → **Actions** → 左侧选 **create-tag** → 右上 **Run workflow**。
2. 填参数：

   | 参数 | 必填 | 默认 | 说明 |
   | --- | --- | --- | --- |
   | `ref` | 是 | `master` | 在哪个分支或提交上打 tag |
   | `tag_name` | 否 | 空 | 留空则自动用 `goim-all-<北京时间当天日期>`；同批发布请**手动填同一个名字** |

3. 点 **Run workflow**，等约十几秒。

命令行等价（`gh` 已登录时）：

```bash
gh workflow run create-tag.yml -f tag_name=goim-all-2026.12.21 -f ref=master
```

> `workflow_dispatch` 只认**默认分支上存在**的 workflow 文件。若 `create-tag.yml` 还没进 `master`，Actions 左侧不会出现 `create-tag`。

## 需要什么权限

| 层面 | 要求 |
| --- | --- |
| 触发人 | 对仓库有 write 权限（`workflow_dispatch` 的硬性要求） |
| `GITHUB_TOKEN` | workflow 内已声明 `permissions: contents: write`，用于 push tag，无需自建 secret |
| 仓库设置 | Settings → Actions → General → Workflow permissions 若被限制为「Read repository contents」，workflow 内的声明无法提权，push 会 403 |
| tag 保护 | 若 Settings → Rules 对 `goim-all-*` 设了 tag ruleset，机器人可能被拒绝，需要把 GitHub Actions 加入放行 |

## tag 名怎么定

- 默认：`goim-all-<YYYY.MM.DD>`，日期取北京时间（`TZ=Asia/Shanghai`），与之前手工打的 tag 完全一致。
- 同一批发布：在六个仓库分别触发时都显式填同一个 `tag_name`，不要依赖各自算日期（跨零点跑批会漂到不同日期）。
- 补丁批次：允许后缀，如 `goim-all-2026.12.21-hotfix1`。
- 校验规则：`^goim-all-\d{4}\.\d{2}\.\d{2}(-[A-Za-z0-9.]+)?$`。不满足直接失败，防止出现 `v1.2.3` 这类与工作区规则冲突的 tag。

## 安全约束

- tag 已存在（本地或远端）→ 直接失败，**不覆盖、不强推**。
- push 命令不带 `--force`：即使检查之后远端被他人抢先创建同名 tag，push 也会失败而不是覆盖。
- `concurrency: create-tag`：同一仓库同一时刻只跑一个，不会并发打同名 tag。
- 流水线不删除、不移动任何已有 tag；要重打只能人工处理。

## 跑完去哪儿看

1. **运行页**：Actions → create-tag → 本次 run，逐步日志齐全。
2. **Summary 卡片**：成功时列出 tag 名、提交 SHA、触发人、tag 列表链接；失败时给出排查方向。
3. **tag 列表**：`https://github.com/PaperMan11/goim-deploy/tags`，或本仓库 **Code → Tags**。
4. **本地同步**：`git fetch --tags`；部署机取某一批时 `git checkout goim-all-2026.12.21`。

## 失败了怎么排查

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `本地已存在 tag ...` | 运行环境里已有同名 tag | 换批次名；或人工清理后重跑 |
| `远端已存在 tag ...` | GitHub 上已有同名 tag | 换批次名；确认要重打时人工删除远端 tag |
| `403` / `Permission to ... denied` | token 只读，或 tag ruleset 拦截 | 检查 Workflow permissions 与 tag ruleset |
| checkout 步骤 128 | `ref` 填错（分支/提交不存在） | 本仓库默认分支是 `master` |
| Actions 里没有 `create-tag` | workflow 文件不在默认分支 | 先把该文件合入 `master` |
| `tag 名不合法` | 不符合 `goim-all-YYYY.MM.DD` | 按规则改名 |

## 本仓库当前情况

- 本仓库：`PaperMan11/goim-deploy`，默认分支 `master`。
- 原先没有 `.github/workflows`，这是本仓库第一条 workflow。
- 本地存在 2026-12-21 手工打的 `goim-all-2026.12.21`，但**远端还没有任何 tag**；该 tag 指向的提交与 `origin/master` 当前 HEAD 是同一个（`bb241c2`）。
- 因此直接跑默认参数会在远端同名重建一份等价的 tag（同提交）。若不想重复，更省事的做法是手工 `git push origin goim-all-2026.12.21`；之后再换批次名时统一用本 workflow 打。
