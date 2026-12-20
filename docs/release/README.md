# TailDesk 发布 / Releases

[GitHub Releases](https://github.com/tyuan511/TailDesk/releases) · [Actions](https://github.com/tyuan511/TailDesk/actions/workflows/release.yml) · [Release skill](../../.agents/skills/release/SKILL.md)

## 准备版本 / Prepare a version

在支持项目技能的编码助手中请求「使用 release skill 准备 0.0.1-alpha.2，先不推送」。
助手读取上个标签以来的改动，更新根目录 `VERSION`，并在 `docs/release/v<版本>/` 生成 `en.md` 和 `zh-CN.md`。人工核对两种语言后再发布。没有加载技能时可直接按上方 SKILL.md 操作。

Ask the release skill to prepare a version. The agent writes both translations from Git history **before tagging**; CI validates and combines the reviewed Markdown, without an external translation API. A tag without matching notes fails.

```bash
tag="v$(scripts/version.sh)"
scripts/release-notes.sh "$tag"
scripts/test-release.sh "$tag"
./scripts/build.sh
```

版本号只维护在 `VERSION`。标签带 v，App 设置与 /health 使用完整版本，Finder 的 CFBundleShortVersionString 只使用三段数字。构建号来自 Actions run number。

## 发布 / Publish

Only after approval, commit the reviewed changes to main and tag that exact commit. If branch protections require a PR, merge it first. **Pushing the tag makes the release public after all checks pass.**

```bash
tag="v$(scripts/version.sh)"
git tag -a "$tag" -m "TailDesk $tag"
git push --atomic origin HEAD:main "refs/tags/$tag"
gh run list --workflow release.yml
```

- `vX.Y.Z-alpha.N`、`-beta.N`、`-rc.N` → GitHub Pre-release，不占用 Latest。测试版默认接收 Alpha / Beta / RC / 正式版；正式版默认仅接收正式版，用户可手动调整。
- `vX.Y.Z` → 正式版。不要重写已发布标签。
- 仅支持 macOS 26+ 的 Apple 芯片 Mac。发布附件为公证并装订票据的应用 ZIP 和同名 `.sha256`。解压后验证：`xcrun stapler validate TailDesk.app`、`spctl -a -t exec -vv TailDesk.app`。

## 云签名权限不足时 / Locally notarized builds

If Apple denies cloud signing, leave the original annotated version tag in place. Only use a build from that exact source. Sign locally with Developer ID, notarize, staple, verify Gatekeeper and run `scripts/test-updater.sh "$zip" "$version"`. Upload the ZIP and its matching `.zip.sha256` to a **draft** on the existing version tag, using the same reviewed notes and preview flags. Never upload signing keys.

After checking the draft and obtaining release approval, push a separate annotated build tag `vVERSION+notarized.SHA256` on main (replace SHA256 with the full lowercase ZIP digest). This tag is a verification request, not a new app version. For a tooling correction before publication, append a numeric attempt suffix (e.g. `.2`) without moving any existing tag. The workflow checks the source, notes and digest, validates the exact archive on macOS, signs the metadata in the release environment, then publishes only the matching draft and updates the feed. A failed public-feed step must be retried from the existing publish job, not a new build.

## 应用内更新 / In-app updates

Bundle ID: `dev.fastvibe.taildesk`. Older local builds with a different ID require manual installation and may require new macOS permissions.

Actions signs `update.json` after notarization, attaches it to the GitHub Release, then publishes the latest stable and pre-release records on the separate `update-feed` branch in `macos-arm64.json`. CI only advances the feed after publishing, and never rewrites main. If the feed step fails, rerun the failed job with the **same artifacts**. A new build is not a retry of the same bytes.

The fifth environment secret `UPDATE_SIGNING_KEY` is a dedicated base64-encoded Ed25519 private key. The matching public key is pinned in UpdateChecker.swift. Do not replace or lose this secret: existing clients must be able to verify future releases. It is not the Apple API key.

「设置 → 软件更新」可选 GitHub 官方、ghfast.top、gh-proxy.com。版本、说明、校验值、ZIP 全程只用一个来源，禁止跨源重定向和自动回退。镜像可能缓存旧记录；签名可以验证内容，但无法保证镜像最新。自动检查默认开启，自动安装默认关闭；开启后在后台下载，无活跃会话和传输时正常退出才会安装。安装包经 SHA-256、开发者签名、版本和 Gatekeeper 校验后在同卷原子交换，不申请管理员权限。

## 签名配置 / Signing

The GitHub environment **release** accepts only matching version tags (`v*.*.*`). Restrict tag creation to trusted maintainers. The four Apple environment secrets are `APPLE_TEAM_ID`, `ASC_KEY_ID`, `ASC_ISSUER_ID`, and `ASC_PRIVATE_KEY` (raw multiline App Store Connect team API key, not base64). Never commit key files or put their contents in workflow logs.

The macOS runner builds ad hoc, then Xcode exports a Developer ID Application using automatic signing. On a clean runner the API key must have permission for **cloud-managed Developer ID signing** as well as notarization. A successful local export with a keychain certificate does not prove cloud signing access. No local signing private key is exported. The release fails if the signing identity, team, runtime, timestamp, notarization, stapling, Gatekeeper or checksum verification fails.

公证 API 可用不代表一定有云签名权限。若导出失败，先检查 Apple 团队协议、云签名权限及 Xcode 版本。临时故障修复后可用 `gh run rerun RUN_ID --failed` 重试；若已有同名草稿先核对其状态，不覆盖公开版本。需要改源码时准备新版本。公证超时后 Apple 可能仍在处理，重试前先查提交记录。
