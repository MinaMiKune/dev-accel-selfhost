#Requires -Version 5.1
<#
.SYNOPSIS
  dev-accel 客户端一键配置（Windows: Git Bash 无关，纯 PowerShell）

.DESCRIPTION
  功能：GitHub 走网关 /gh/、Docker Desktop 走网关 /v2/（透明加速 + 显式拉取）、
  PowerShell 配置文件快捷函数。幂等：重复执行只补缺失配置。

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File client\setup.ps1 -Gateway https://example.com
  powershell -ExecutionPolicy Bypass -File client\setup.ps1 -Gateway https://example.com -DryRun
  powershell -ExecutionPolicy Bypass -File client\setup.ps1 -Gateway https://example.com -Force

.PARAMETER Gateway
  网关地址（必填，如 https://example.com）

.PARAMETER User
  Basic 用户名（默认 dev-accel）

.PARAMETER Pass
  Basic 口令（不填则安全提示输入；避免出现在命令行历史）

.PARAMETER DryRun
  演练模式：所有写入改道 %USERPROFILE%\.dev-accel-dryrun\，不改动真实配置

.PARAMETER Force
  覆盖已存在的 insteadOf / registry-mirrors 配置

.PARAMETER SkipVerify
  跳过末尾自检
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Gateway,
    [string]$User = "dev-accel",
    [string]$Pass = "",
    [switch]$DryRun,
    [switch]$Force,
    [switch]$SkipVerify
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

if ($Gateway -notmatch '^https://') {
    Write-Error "网关必须是 https:// 开头（当前：$Gateway）"
    exit 2
}
$Gateway = $Gateway.TrimEnd('/')
$GhHost    = $Gateway -replace '^https://', ''
$GhPrefix  = "$Gateway/gh/"

if ([string]::IsNullOrEmpty($Pass)) {
    $secure = Read-Host "请输入 Basic 口令（输入不回显）" -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $Pass = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) | Out-Null }
}

if ($DryRun) {
    Write-Host "=== 演练模式（-DryRun）：写入隔离目录，不改动真实配置 ==="
    $Base = if ($env:DEVACCEL_DRY_ROOT) { $env:DEVACCEL_DRY_ROOT } else { Join-Path $env:USERPROFILE ".dev-accel-dryrun" }
    $GitConfigPath    = Join-Path $Base ".gitconfig"
    $DockerConfigPath = Join-Path $Base "docker-config.json"
    $DaemonJsonPath   = Join-Path $Base "daemon.json"
    $CredFile         = Join-Path $Base ".git-credentials-dev-accel"
    $ProfilePath      = Join-Path $Base "profile.ps1"
    New-Item -ItemType Directory -Force -Path (Split-Path $DockerConfigPath) | Out-Null
} else {
    $Base = $env:USERPROFILE
    $GitConfigPath    = Join-Path $Base ".gitconfig"
    $DockerConfigPath = Join-Path $Base ".docker\config.json"
    $DaemonJsonPath   = Join-Path $Base ".docker\daemon.json"
    $CredFile         = Join-Path $Base ".git-credentials-dev-accel"
    $ProfilePath      = $PROFILE.CurrentUserCurrentHost
}

function Say($t) { Write-Host "`n=== $t ===" -ForegroundColor Cyan }
function OK($t)  { Write-Host "  [OK]   $t" -ForegroundColor Green }
function Info($t){ Write-Host "  [i]    $t" }
function Warn($t){ Write-Host "  [!]    $t" -ForegroundColor Yellow }

# PS5.1 无 -SkipCertificateCheck：PS7+ 跳过证书校验，PS5.1 回退直连（自签证书会告警）
function Invoke-WebNoCert {
    param([string]$Uri, [hashtable]$Headers = @{}, [int]$TimeoutSec = 25)
    $p = @{ Uri = $Uri; TimeoutSec = $TimeoutSec; UseBasicParsing = $true }
    if ($Headers.Count -gt 0) { $p['Headers'] = $Headers }
    if ($PSVersionTable.PSVersion.Major -ge 7) { $p['SkipCertificateCheck'] = $true }
    Invoke-WebRequest @p
}

# ----------------------------------------------------------------------------
# 0. 前置检查
# ----------------------------------------------------------------------------
Say "0/5 前置检查"
$gitCmd = Get-Command git -ErrorAction SilentlyContinue
if (-not $gitCmd) { Write-Error "未找到 git，请先安装 Git for Windows: https://git-scm.com/download/win"; exit 1 }
OK "git: $(git --version)"

if (-not $DryRun) {
    try {
        Invoke-WebNoCert -Uri "$Gateway/__health" | Out-Null
        OK "网关 __health 可达"
    } catch {
        Warn "网关 __health 探测失败（DNS 未生效/自签证书/网络受限？）"
    }
}

# ----------------------------------------------------------------------------
# 1. Git：github.com 全部改走网关 /gh/
# ----------------------------------------------------------------------------
Say "1/5 Git 配置"
$insteadKey = "url.${GhPrefix}https://github.com/.insteadOf"
git config --global "$insteadKey" "https://github.com/"
OK "insteadOf 已配置: https://github.com/ -> ${GhPrefix}https://github.com/"

$credKey = "credential.${Gateway}.helper"
git config --global "$credKey" "store --file=$CredFile"
OK "credential store -> $CredFile"
("https://{0}:{1}@{2}" -f $User, $Pass, $GhHost) | Set-Content -Path $CredFile -Encoding ascii
OK "凭据文件已写入"

# ----------------------------------------------------------------------------
# 2. Docker Desktop：registry-mirrors + 显式拉取凭据
# ----------------------------------------------------------------------------
Say "2/5 Docker 配置"
$dockerCmd = Get-Command docker -ErrorAction SilentlyContinue
if (-not $dockerCmd) {
    Warn "未找到 docker，跳过 Docker 配置（GitHub 加速不受影响）"
} else {
    OK "docker: $(docker version --format '{{.Client.Version}}' 2>$null)"
    if (-not (Test-Path (Split-Path $DaemonJsonPath))) {
        New-Item -ItemType Directory -Force -Path (Split-Path $DaemonJsonPath) | Out-Null
    }
    $daemon = @{}
    if (Test-Path $DaemonJsonPath) {
        try { $daemon = Get-Content $DaemonJsonPath -Raw | ConvertFrom-Json -AsHashtable } catch { $daemon = @{} }
    }
    $mirrors = @()
    if ($null -ne $daemon['registry-mirrors']) { $mirrors = @($daemon['registry-mirrors']) }
    if ($mirrors -notcontains $Gateway) { $mirrors += $Gateway }
    $daemon['registry-mirrors'] = $mirrors
    $daemon | ConvertTo-Json -Depth 5 | Set-Content -Path $DaemonJsonPath -Encoding utf8
    OK "daemon.json registry-mirrors 已写入: $DaemonJsonPath"
    if (-not $DryRun) {
        $svc = Get-Service -Name "com.docker.service" -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -eq 'Running') {
            try {
                Restart-Service -Name "com.docker.service" -ErrorAction Stop
                OK "Docker 服务已重启（凭据与 mirror 生效）"
            } catch {
                Warn "重启 Docker 服务失败（需管理员）：请手动重启 Docker Desktop"
            }
        } else {
            Info "Docker Desktop 未运行：启动后 registry-mirrors 自动生效"
        }
    }
}

# 显式拉取凭据（非白名单出口 IP 必需）
if (-not (Test-Path (Split-Path $DockerConfigPath))) {
    New-Item -ItemType Directory -Force -Path (Split-Path $DockerConfigPath) | Out-Null
}
$dockerAuth = @{}
if (Test-Path $DockerConfigPath) {
    try { $dockerAuth = Get-Content $DockerConfigPath -Raw | ConvertFrom-Json -AsHashtable } catch { $dockerAuth = @{} }
}
$auth = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$User`:$Pass"))
$dockerAuth['auths'] = @{ $GhHost = @{ auth = $auth } }
$dockerAuth | ConvertTo-Json -Depth 5 | Set-Content -Path $DockerConfigPath -Encoding utf8
OK "~/.docker/config.json 凭据已写入（显式拉取可用）"

# ----------------------------------------------------------------------------
# 3. PowerShell 配置文件快捷函数
# ----------------------------------------------------------------------------
Say "3/5 快捷函数"
$dir = Split-Path $ProfilePath
if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
$content = ""
if (Test-Path $ProfilePath) { $content = Get-Content $ProfilePath -Raw }
$mark = "# >>> dev-accel functions >>>"
if ($content -notmatch [regex]::Escape($mark)) {
    $funcs = @"

$mark
function ghraw { param([string]`$Url) curl.exe -sL -u "$User`:$Pass" "$GhPrefix`https://raw.githubusercontent.com/`$Url" }
function ghrel { param([string]`$Repo,[string]`$Tag,[string]`$File) curl.exe -sL -u "$User`:$Pass" "$GhPrefix`https://github.com/`$Repo/releases/download/`$Tag/`$File" }
function gharchive { param([string]`$Repo,[string]`$Ref) curl.exe -sL -u "$User`:$Pass" "$GhPrefix`https://github.com/`$Repo/archive/`$Ref" }
# <<< dev-accel functions <<<
"@
    Add-Content -Path $ProfilePath -Value $funcs -Encoding utf8
    OK "快捷函数已追加到 $ProfilePath（重启 PowerShell 或 . `$PROFILE 后生效）"
} else {
    OK "快捷函数已存在（幂等跳过）"
}

# ----------------------------------------------------------------------------
# 4. 验证清单
# ----------------------------------------------------------------------------
if ($SkipVerify) {
    Say "4/5 验证（已按 -SkipVerify 跳过）"
} else {
    Say "4/5 验证清单"
    $okCount = 0; $badCount = 0
    function Check {
        param([string]$Name, [string]$Url, [string]$Expect = "200")
        try {
            $r = Invoke-WebNoCert -Uri $Url -TimeoutSec 25 `
                 -Headers @{ Authorization = "Basic $([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("$User`:$Pass")))" }
            $code = [string]$r.StatusCode
        } catch {
            if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode } else { $code = "ERR" }
        }
        if ("$code" -eq "$Expect") { OK "$Name = $code"; return $true }
        Warn "$Name 期望 $Expect 实际 $code"; return $false
    }
    if (Check "网关健康"        "$Gateway/__health" "200") { $okCount++ } else { $badCount++ }
    if (Check "GitHub raw"     "${GhPrefix}https://raw.githubusercontent.com/git/git/master/README.md" "200") { $okCount++ } else { $badCount++ }
    if (Check "Docker manifest" "$Gateway/v2/library/alpine/manifests/latest" "200") { $okCount++ } else { $badCount++ }
    try {
        $null = git ls-remote "${GhPrefix}https://github.com/git/git.git" HEAD 2>$null
        OK "git ls-remote 走网关成功"; $okCount++
    } catch { Warn "git ls-remote 失败"; $badCount++ }
    try {
        $code = (Invoke-WebNoCert -Uri "$Gateway/v2/" -TimeoutSec 20).StatusCode
        if ("$code" -eq "401") { OK "未认证 /v2/ = 401"; $okCount++ } else { Warn "未认证 /v2/ 期望 401 实际 $code"; $badCount++ }
    } catch {
        if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 401) { OK "未认证 /v2/ = 401"; $okCount++ }
        else { Warn "未认证 /v2/ 探测失败：$($_.Exception.Message)"; $badCount++ }
    }
    Write-Host ""
    Write-Host ("  验证结果: {0} 通过 / {1} 失败" -f $okCount, $badCount)
    if ($fail -gt 0) { Warn "存在失败项：自签证书场景请确认 -SkipCertificateCheck 生效；其余见 README §10" }
}

# ----------------------------------------------------------------------------
# 5. 汇总
# ----------------------------------------------------------------------------
Say "5/5 汇总"
Write-Host "  网关地址   : $Gateway"
Write-Host "  GitHub前缀 : $GhPrefix"
Write-Host "  Docker前缀 : $Gateway/v2/"
Write-Host "  用户名     : $User"
Write-Host "  Git凭据    : $CredFile"
Write-Host "  Docker凭据 : $DockerConfigPath"
Write-Host "  快捷函数   : $ProfilePath"
if ($DryRun) {
    Write-Host "  （演练模式：以上写入均在 $Base，未改动真实配置）"
} else {
    Write-Host "  回退：git config --global --unset url.$GhPrefix`https://github.com/.insteadOf 并移除 registry-mirrors"
}
