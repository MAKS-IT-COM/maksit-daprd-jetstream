# Contributing

## Prerequisites

- PowerShell 7+
- Docker or Podman CLI
- Go is not required locally; the Dockerfile builds daprd inside the image
- Registry credentials as environment variable **`ContainerRegistry`** (base64 `username:password`) when pushing

## Build and release

Orchestration lives in **`utils/`** (synced from [maksit-repoutils](https://git.maks-it.com/MAKS-IT/maksit-repoutils)).

| Entry | Purpose |
|-------|---------|
| `utils\Invoke-ReleasePackage.bat` | Build and push image (release engine) |
| `Build-Image.bat` / `Build-Image-Push.bat` | Optional local docker build/push without full release |

### Version

Bump **`VERSION`** at repo root and **`CHANGELOG.md`**, then tag `v{version}` on the release commit. `ReleasePublishGuard` requires the tag to match `VERSION`. Prerelease / hyphenated tags (e.g. `1.18.4-js-autocreate-r2`) do not push image `:latest`.

### Registry login

```powershell
$env:ContainerRegistry = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("user:pass"))
utils\Invoke-ReleasePackage.bat
```

Image: `cr.maks-it.com/library/daprd:<version>`.

## Commit format

```text
(type): description
```

Types: `(feature):`, `(bugfix):`, `(refactor):`, `(docs):`, `(build):`, `(chore):`, etc. Lowercase description; no trailing period.
