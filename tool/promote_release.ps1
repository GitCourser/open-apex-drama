# 预发布 Release 转正脚本。
#
# 用法：powershell -ExecutionPolicy Bypass -File tool\promote_release.ps1 -Version 1.8.3
#
# 前置条件：updates.json 顶层已有该版本条目（notes 非空）。缺条目会被
# 拒绝——没有条目的正式版永远进不了稳定通道的更新检查，这是防漏发闸门。
#
# 做三件事：
#   1. 校验 updates.json 条目并提取 notes；
#   2. gh release edit 去掉 prerelease 标记并标 latest；
#   3. 用正式 notes 覆写 Release 正文（预发布阶段的占位/changelog 被替换）。
# 包不变、tag 不动、不重建：预发布用户已装同一版本号，无感转正。
param(
    [Parameter(Mandatory = $true)]
    [string]$Version
)

$ErrorActionPreference = 'Stop'

if ($Version -notmatch '^\d+\.\d+\.\d+$') {
    Write-Error "版本号必须是 x.y.z 形式，当前为 $Version"
    exit 1
}

# 1. 校验 updates.json 条目。
$repoRoot = Split-Path -Parent $PSScriptRoot
$manifestPath = Join-Path $repoRoot 'updates.json'
if (-not (Test-Path $manifestPath)) {
    Write-Error "找不到 updates.json（应位于仓库根目录）"
    exit 1
}
$manifest = Get-Content $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
$entry = $manifest.$Version
if ($null -eq $entry -or [string]::IsNullOrWhiteSpace([string]$entry.notes)) {
    Write-Error "updates.json 里没有 $Version 的条目（或 notes 为空）。请先补条目再转正，否则稳定通道用户收不到这个版本。"
    exit 1
}

# 2. 提取 notes 到临时文件，等待 gh 消费。
$notesFile = Join-Path $env:TEMP "promote-$Version-notes.md"
[IO.File]::WriteAllText($notesFile, [string]$entry.notes, (New-Object System.Text.UTF8Encoding($false)))

# gh 必须在本仓库里跑，否则从当前目录的 git remote 找仓库：在别处调用会
# 操作错仓库，或直接报 "not a git repository"。用 $repoRoot 钉死（与
# package_windows.ps1 同一手法），不硬编码仓库名，fork 也能用。
Push-Location $repoRoot
try {
    # Windows PowerShell 5.1 下，$ErrorActionPreference='Stop' 时原生命令
    # 写 stderr（哪怕 2>$null）也会抛 NativeCommandError 终止脚本。gh 调用
    # 全部在局部 Continue 里跑，成败只看 $LASTEXITCODE。
    $ErrorActionPreference = 'Continue'
    gh release view "v$Version" --json isPrerelease | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Error "找不到 Release v$Version，请确认已按预发布流程发版"
        exit 1
    }
    $release = gh release view "v$Version" --json isPrerelease | ConvertFrom-Json
    if ($release.isPrerelease -ne $true) {
        Write-Error "v$Version 不是预发布版（isPrerelease=false），无需转正；如需覆写正文请直接用 gh release edit"
        exit 1
    }

    Write-Host "转正 v$Version：去掉 prerelease 标记、标 latest、覆写正文…"
    gh release edit "v$Version" `
        --title "ApexDrama v$Version" `
        --prerelease=false `
        --latest `
        --notes-file $notesFile

    if ($LASTEXITCODE -ne 0) {
        Write-Error "gh release edit 失败（exit $LASTEXITCODE）"
        exit 1
    }
    Write-Host "v$Version 已转正。预发布用户无感（同版本号已是最新），稳定用户将收到更新提示。"
} finally {
    Pop-Location
    Remove-Item $notesFile -ErrorAction SilentlyContinue
}
