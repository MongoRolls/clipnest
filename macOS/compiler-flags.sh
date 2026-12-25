sdk_version=$(xcrun --sdk macosx --show-sdk-version)
if [[ ${sdk_version%%.*} -lt 26 ]]; then
    echo "构建 ClipNest 需要 macOS 26 或更新的 SDK，当前版本为 $sdk_version。部署目标为 macOS 13。" >&2
    exit 1
fi
# 限制单次编译并发核数，避免开发机或后台构建打满全部性能核影响交互；可通过 CLIPNEST_JOBS 覆盖。
build_jobs="${CLIPNEST_JOBS:-4}"
if [[ ! "$build_jobs" =~ ^[1-9][0-9]*$ ]]; then
    echo "CLIPNEST_JOBS 必须是正整数，当前值为：${build_jobs}" >&2
    exit 1
fi
swift_flags=(-swift-version 5 -package-name ClipNest -warnings-as-errors -j "$build_jobs" -sdk "$(xcrun --sdk macosx --show-sdk-path)" -module-cache-path .work/macos/module-cache)
swiftpm_flags=(-j "$build_jobs" --scratch-path .work/swiftpm)
# 发布版不使用 Mirror，调试构建保留完整反射信息。
release_flags=(-Osize -whole-module-optimization -Xfrontend -disable-reflection-metadata)
debug_flags=(-Onone -g)

# macOS 系统 Bash 没有 globstar。递归展开数组保留文件名中的空格与目录顺序。
collect_swift_sources() {
    local directory="$1" excluded="${2:-}" path
    for path in "$directory"/*; do
        if [[ -d "$path" && ! -L "$path" ]]; then
            collect_swift_sources "$path" "$excluded"
        elif [[ -f "$path" && "$path" == *.swift && "$path" != "$excluded" ]]; then
            sources+=("$path")
        fi
    done
}

# 防止多个会话同时读写共享的 .work/macos 产物、模块缓存或并跑 GUI 测试互抢焦点。
acquire_build_lock() {
    local label="${1:-构建或测试}"
    local lock_file=".work/macos/build.lock"
    mkdir -p .work/macos
    exec 8>>"$lock_file"
    if ! /usr/bin/lockf -s -t 0 8; then
        local holder
        holder=$(cat "$lock_file" 2>/dev/null || true)
        if [[ -n "$holder" ]]; then
            echo "另一次构建或测试正在进行（${holder}），无法同时运行 ${label}。" >&2
        else
            echo "另一次构建或测试正在进行，无法同时运行 ${label}。" >&2
        fi
        exit 1
    fi
    printf 'PID %s，%s\n' "$$" "$label" > "$lock_file"
}
