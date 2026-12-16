#!/usr/bin/env bash
#
# update-altstore.sh — 跟踪上游 GitHub Release,自动更新 AltStore 侧载源
#
# 流程:
#   1. 调 GitHub API 拉取各应用最近的 Release,挑出其中版本号最高、且「符合发布
#      状态并带 ipa 资产」的一个,与 altstore.json 中已记录的版本对比(只升不降);
#   2. 有更新时下载 Release 中的 ipa(地址须为 https://github.com/,否则跳过),
#      从 Payload/*.app/Info.plist 提取 bundleIdentifier / buildVersion / minOSVersion;
#      版本号(version/marketingVersion)以上游 Release tag 为准——部分上游 tag
#      是 4 段(如 2.1.6.2)而 ipa 内部版本只有 3 段(2.1.6),以 ipa 内部版本为准
#      会导致版本号不前进、之后一直误判「无更新」;
#   3. 新版本写入对应文件夹的 altstore.json(替换 versions 数组,仅保留最新一条,
#      不写入 localizedDescription),最后统一 commit + push。
#
# 依赖: bash curl jq python3 git (Debian 13: apt-get install -y curl jq git)
# 注意: git 需已配置 user.name / user.email,且对远端有推送权限。
# GitHub API 匿名限流 60 次/小时,每次运行仅需「应用数」次请求,日常足够;
# 如需提升限流,可在 crontab 中导出 GITHUB_TOKEN。
#
# crontab 示例(每天 08:00 运行,0 8 */1 * * 与 0 8 * * * 等价):
#   GITHUB_TOKEN=ghp_xxxx
#   0 8 * * * /opt/A-Miscellaneous/update-altstore.sh >> /var/log/altstore-update.log 2>&1

set -euo pipefail

# ---------------------- 配置 ----------------------
# 应用列表,每行: 文件夹名|GitHub仓库(owner/repo)[|选项,选项...],新增应用在此追加一行即可
# 选项(可选,逗号分隔):
#   unsigned    只认文件名以 -unsigned.ipa 结尾的资产(默认取第一个 .ipa)
#   prerelease  预发布(Pre-release)也参与挑选(默认只认正式发布)
APPS=(
    "PiliPlus|bggRGjQaUbCoE/PiliPlus"
    "1PanelClient|xy2026yi/1PanelClient"
    "PureLive|wzgrx/PureLive|unsigned"
)

# 每个应用拉取最近多少个 Release 来挑选(GitHub 单页上限 100)
RELEASE_PAGE_SIZE=100

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GITHUB_API="https://api.github.com"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
tmpdir="$(mktemp -d)"
# --------------------------------------------------

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

for c in curl jq python3 git; do
    command -v "$c" >/dev/null 2>&1 || { log "错误: 缺少依赖 $c"; exit 1; }
done

# GitHub API 请求(配置了 GITHUB_TOKEN 时自动带上)
gh_api() {
    local -a auth=()
    [[ -n "$GITHUB_TOKEN" ]] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
    curl -fsSL --connect-timeout 15 --max-time 60 ${auth[@]+"${auth[@]}"} "$1"
}

# 从 ipa 提取 Info.plist 关键字段(输出 JSON)
# -I(隔离模式): 这里只用到标准库,不让当前目录、用户 site-packages 和 PYTHON* 环境
# 变量参与导入,防止被同名的 json.py / plistlib.py 之类劫持。
ipa_info() {
    python3 -I - "$1" <<'PY'
import json, plistlib, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as zf:
    path = next(p for p in zf.namelist()
                if p.startswith("Payload/") and p.endswith(".app/Info.plist"))
    with zf.open(path) as fp:
        info = plistlib.load(fp)
print(json.dumps({
    "bundleIdentifier":  str(info.get("CFBundleIdentifier", "")),
    "version":           str(info.get("CFBundleShortVersionString", "")),
    "buildVersion":      str(info.get("CFBundleVersion", "")),
    "minOSVersion":      str(info.get("MinimumOSVersion", "")),
}))
PY
}

# 版本号比较: $1 >= $2 时返回 0。
# 按「.」分段逐段按数值比较,缺段按 0 计;「+」及其后的 build 号(如 5.8.0+5152)
# 和段内非数字字符一律忽略。
ver_ge() {
    local -a a b
    IFS=. read -r -a a <<<"${1%%+*}"
    IFS=. read -r -a b <<<"${2%%+*}"
    local i x y n
    n=$(( ${#a[@]} > ${#b[@]} ? ${#a[@]} : ${#b[@]} ))
    for ((i = 0; i < n; i++)); do
        x="${a[i]:-}"; x="${x//[^0-9]/}"; x="${x:-0}"
        y="${b[i]:-}"; y="${y//[^0-9]/}"; y="${y:-0}"
        if (( 10#$x > 10#$y )); then return 0; fi
        if (( 10#$x < 10#$y )); then return 1; fi
    done
    return 0
}

# ipa 下载地址白名单: 只认 https://github.com/... 。
# GitHub 的 browser_download_url 固定是这个形态。精确限定协议和主机之后,
# localhost、环回/私有/保留地址以及其他任何主机都请求不到;主机名后必须紧跟 "/",
# 所以带端口、带用户信息(@)或 github.com.evil.example 这类伪装域名也进不来。
allowed_ipa_url() {
    local re='^https://github\.com/[^[:space:][:cntrl:]]+$'
    [[ "$1" =~ $re ]]
}

main() {
    trap 'rm -rf "$tmpdir"' EXIT   # tmpdir 为全局变量,确保 EXIT trap 能引用到

    local -a updated=()   # 本次更新的「应用 旧版本 -> 新版本」列表
    local failed=0

    local entry
    for entry in "${APPS[@]}"; do
        local folder repo opts
        IFS='|' read -r folder repo opts <<<"$entry"
        local json_file="$REPO_ROOT/$folder/altstore.json"
        if [[ ! -f "$json_file" ]]; then
            log "错误: $folder 缺少 $json_file,跳过"
            failed=1
            continue
        fi

        # ---------- 1. 挑选 Release 并与本地对比 ----------
        # 不用 /releases/latest: 它返回「最新的非草稿、非预发布 Release」,与有没有 ipa
        # 无关。上游只要把非应用的东西也按正式发布发出来就会选错——PureLive 的
        # native-libmpv-*(Linux/Android 依赖库)没有 ipa,却顶掉了真正的应用版本。
        # 这里改为拉取最近一批 Release,只在「符合发布状态、且带匹配 ipa 资产」的
        # 里面挑版本号最高的那个。
        local releases
        if ! releases="$(gh_api "$GITHUB_API/repos/$repo/releases?per_page=$RELEASE_PAGE_SIZE")"; then
            log "错误: 获取 $repo Release 列表失败,跳过"
            failed=1
            continue
        fi

        # ipa 资产匹配: unsigned 的应用只认 -unsigned.ipa(PureLive 每个 Release 同时带
        # TrollStore 包,取第一个 .ipa 会选错),其余取第一个 .ipa
        local ipa_suffix=".ipa" allow_pre=false
        if [[ ",$opts," == *",unsigned,"* ]]; then
            ipa_suffix="-unsigned.ipa"
        fi
        # 默认只认正式发布;prerelease 的应用把预发布也算作候选
        if [[ ",$opts," == *",prerelease,"* ]]; then
            allow_pre=true
        fi

        # 挑选条件: 非草稿、(默认)非预发布、带匹配 ipa 资产;取 tag 版本号最高的一个
        local release
        if ! release="$(jq -c --arg suffix "$ipa_suffix" --argjson allow_pre "$allow_pre" '
                [.[] | select(.draft == false
                              and ($allow_pre or (.prerelease | not))
                              and any(.assets[]?; .name | endswith($suffix)))]
                | max_by(.tag_name | ltrimstr("v") | split("+")[0] | split(".")
                         | map(tonumber? // 0))
                | . // empty' <<<"$releases")"; then
            log "错误: 解析 $repo 的 Release 列表失败,跳过"
            failed=1
            continue
        fi
        if [[ -z "$release" ]]; then
            log "错误: $repo 最近 $RELEASE_PAGE_SIZE 个 Release 中没有带 $ipa_suffix 资产的可用版本,跳过"
            failed=1
            continue
        fi

        local tag latest
        tag="$(jq -r '.tag_name // ""' <<<"$release")"
        latest="${tag#v}"        # 去掉 v 前缀,如 v0.2.1 -> 0.2.1
        latest="${latest%%+*}"   # 去掉 +build 后缀,如 v5.8.0+5152 -> 5.8.0(build 号以 ipa 内的为准;
                                 # 带 + 的版本号与 ipa 内 CFBundleShortVersionString 不一致,
                                 # AltStore 会一直提示有更新)

        # 选中 Release 的 ipa 资产(挑选时已保证存在)
        local ipa_url ipa_size
        ipa_url="$(jq -r --arg suffix "$ipa_suffix" \
            '[.assets[] | select(.name | endswith($suffix))][0].browser_download_url' <<<"$release")"
        ipa_size="$(jq -r --arg suffix "$ipa_suffix" \
            '[.assets[] | select(.name | endswith($suffix))][0].size' <<<"$release")"

        # 下载地址取自接口返回,使用前先过白名单
        if ! allowed_ipa_url "$ipa_url"; then
            log "错误: $repo 的 ipa 下载地址不在允许范围内(仅限 https://github.com/): $ipa_url,跳过"
            failed=1
            continue
        fi

        # 本地已记录的版本(altstore.json versions 数组首项)
        local local_version local_url
        local_version="$(jq -r '.apps[0].versions[0].version // ""' "$json_file")"
        local_url="$(jq -r '.apps[0].versions[0].downloadURL // ""' "$json_file")"

        # 上游挑出的版本不高于已记录版本 → 保持不变,不回退。上游可能事后把已发布
        # 的版本改标为预发布(PureLive 的 v5.7.4、v5.8.0 都是这样),此时正式版候选
        # 会退回更旧的 v5.7.3,不拦住就会把源降级。
        if ! ver_ge "$latest" "$local_version"; then
            log "$folder: 上游最新可用版本 $latest 不高于已记录的 $local_version,保持不变"
            continue
        fi

        # 版本号与 ipa 链接「都」已记录 → 无更新。
        # 不能用「或」:链接相同但版本号落后时(上游 tag 比已记录版本新,如
        # 2.1.6.2 vs 2.1.6),必须重写版本号,否则会永远卡在旧版本、误报无更新。
        if [[ "$latest" == "$local_version" && "$ipa_url" == "$local_url" ]]; then
            log "$folder: 已是最新版本 $local_version"
            continue
        fi

        # ---------- 2. 下载 ipa 并提取信息 ----------
        local ipa="$tmpdir/${folder}.ipa"
        log "$folder: 发现新版本 $local_version -> $latest,开始下载 ipa ..."
        # 白名单只管首跳,--proto / --proto-redir 让重定向(GitHub 会 302 到 CDN)也只走 https
        if ! curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 -o "$ipa" "$ipa_url"; then
            log "错误: 下载 ipa 失败($ipa_url),跳过"
            failed=1
            continue
        fi

        local info
        if ! info="$(ipa_info "$ipa")"; then
            log "错误: 解析 $repo 的 ipa 失败,跳过"
            failed=1
            continue
        fi
        local new_ver new_build min_os bundle_id ipa_ver
        ipa_ver="$(jq -r '.version' <<<"$info")"
        new_build="$(jq -r '.buildVersion' <<<"$info")"
        min_os="$(jq -r '.minOSVersion' <<<"$info")"
        bundle_id="$(jq -r '.bundleIdentifier' <<<"$info")"

        # 版本号以上游 Release tag 为准($latest):ipa 内部的
        # CFBundleShortVersionString 可能落后于 tag(如 tag 2.1.6.2、ipa 内部
        # 2.1.6),以 ipa 为准会让 AltStore 一直显示旧版本号、不再提示更新。
        new_ver="$latest"
        if [[ -n "$ipa_ver" && "$ipa_ver" != "$latest" ]]; then
            log "提示: $folder 上游 tag 为 $latest,ipa 内部版本为 $ipa_ver,以 tag 为准"
        fi

        if [[ -n "$bundle_id" && "$bundle_id" != "$(jq -r '.apps[0].bundleIdentifier // ""' "$json_file")" ]]; then
            log "警告: $folder 的 bundleIdentifier 与 ipa 不一致(ipa=$bundle_id),请人工确认"
        fi

        # ipa 文件大小: 优先使用 API 返回的资产大小
        local size="$ipa_size"
        [[ "$size" =~ ^[0-9]+$ && "$size" -gt 0 ]] || size="$(wc -c < "$ipa" | tr -d ' ')"

        # Release 日期(UTC)
        local release_date
        release_date="$(jq -r '(.published_at // .created_at // "") | split("T")[0]' <<<"$release")"
        release_date="${release_date:-$(date '+%Y-%m-%d')}"

        # ---------- 3. 更新 altstore.json ----------
        local tmp_json="$tmpdir/altstore.json"
        if ! jq --arg version "$new_ver" \
                --arg build "$new_build" \
                --arg date "$release_date" \
                --arg url "$ipa_url" \
                --argjson size "$size" \
                --arg minos "$min_os" '
                .apps[0].versions = [{
                    version:          $version,
                    buildVersion:     $build,
                    marketingVersion: $version,
                    date:             $date,
                    downloadURL:      $url,
                    size:             $size,
                    minOSVersion:     $minos
                }]
            ' "$json_file" > "$tmp_json"; then
            log "错误: 生成 $folder 新 altstore.json 失败,跳过"
            failed=1
            continue
        fi
        mv "$tmp_json" "$json_file"
        git -C "$REPO_ROOT" add "$json_file"
        updated+=("$folder $local_version → $new_ver")
        log "$folder: altstore.json 已更新 $local_version -> $new_ver (build $new_build, minOS $min_os)"
    done

    # ---------- commit + push ----------
    if [[ ${#updated[@]} -gt 0 ]]; then
        local msg="自动更新侧载源: ${updated[*]}"
        if ! git -C "$REPO_ROOT" commit -m "$msg"; then
            log "错误: git commit 失败(检查 user.name/user.email 是否已配置)"
            exit 1
        fi
        git -C "$REPO_ROOT" pull --rebase --quiet || log "警告: pull --rebase 失败,直接尝试 push"
        if git -C "$REPO_ROOT" push; then
            log "已提交并推送: $msg"
        else
            log "错误: push 失败,请检查远端权限或网络(提交已保留在本地)"
            exit 1
        fi
    else
        log "所有应用均无更新,未产生提交"
    fi

    [[ $failed -eq 0 ]] || exit 1
}

main "$@"
