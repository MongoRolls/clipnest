#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source macOS/compiler-flags.sh
acquire_build_lock "macOS/test.sh"
bash macOS/check-strings.sh
bash macOS/check-docs.sh
# 在运行原生测试前检查真实用户数据入口。解析树能跳过注释和样本文本。
/usr/bin/python3 - <<'PY'
from pathlib import Path
import re
import subprocess
import sys

def member(owner, name):
    return re.compile(rf'unresolved_dot_expr [^\n]*field="{name}"[^\n]*\n\s*'
                      rf'\(unresolved_decl_ref_expr [^\n]*name="{owner}"')

clipboard_call = r'unresolved_decl_ref_expr [^\n]*name="ClipboardAccess"[^\n]*\n\s*\(argument_list'
forbidden = {
    "NSPasteboard.general": member("NSPasteboard", "general"),
    "AppPaths.defaultDirectory": member("AppPaths", "defaultDirectory"),
    "ClipboardAccess()": re.compile(clipboard_call + r'\)'),
    "ClipboardAccess(.general)": re.compile(clipboard_call + r'\s+\(argument\s+'
                                           r'\(unresolved_member_expr [^\n]*name="general"'),
}
swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True).strip()
errors = []
for root in [Path("Tests"), Path("macOS/Tests")]:
    for source in sorted(root.rglob("*.swift")):
        tree = subprocess.check_output([swiftc, "-frontend", "-dump-parse", source], text=True)
        for symbol, pattern in forbidden.items():
            if pattern.search(tree):
                errors.append(f"{source} 使用 {symbol}，请传入测试剪贴板或测试目录")
if errors:
    sys.exit("\n".join(errors))
print("测试源码中的剪贴板和历史目录入口检查通过。")
PY

shasum -a 256 --check <<'SHA256'
e2b9633e00119c6d5c36c04472b8a5ca4ca39e1786f54aad3ff4d67c8e9d1946  macOS/Tests/Fixtures/App.txt
13c6a26b53847ebc9785e79f79c676ca7dee135fb55bdc0764ca0349f5594d03  macOS/Tests/Fixtures/HistorySearch.txt
91b8b7e6529d5c58477cecd362150be7b956ee594936644f9a1e500e5068c85d  macOS/Tests/Fixtures/HistoryStore.txt
8e1061a2d54a7c6eca93eaf2647c900cc7101998974e765d08650376a6309fa4  macOS/Tests/Fixtures/HistoryViews.txt
61eb348582d6cc516e374751ef88c5777556e92269d8d4a0532a699c91689df9  macOS/Tests/Fixtures/Models.txt
5845a5f12a81e0c9fe8cf55b370bd116252050be98bb702f60df1c7495d87ab7  macOS/Tests/Fixtures/PopupPosition.txt
SHA256

# 原生脚本把 Core 与应用编成一个模块，SwiftPM 分成两个模块；两边都编译并运行核心测试，避免访问级别或纯逻辑回归。
nice -n 10 swift build "${swiftpm_flags[@]}" -Xswiftc -warnings-as-errors
nice -n 10 swift test "${swiftpm_flags[@]}" -Xswiftc -warnings-as-errors
mkdir -p .work/macos/module-cache
sources=()
collect_swift_sources macOS/Sources macOS/Sources/main.swift
collect_swift_sources "$PWD/macOS/Tests"
nice -n 10 xcrun swiftc "${swift_flags[@]}" "${debug_flags[@]}" "${sources[@]}" -o .work/macos/ClipNestTests
.work/macos/ClipNestTests
