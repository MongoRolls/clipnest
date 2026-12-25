#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
/usr/bin/python3 - <<'PY'
import json
import pathlib
import plistlib
import re
import subprocess
import sys

source_root = pathlib.Path("macOS/Sources")
sources = sorted(source_root.rglob("*.swift"))
errors = []

# 读取 SwiftPM 实际解析的清单，避免从注释或目标间依赖推断外部依赖。
manifest = json.loads(subprocess.check_output(["swift", "package", "--scratch-path", ".work/swiftpm", "dump-package"]))
if manifest["dependencies"]:
    errors.append("ClipNest 的发布构建不使用外部 Swift 包，请检查 Package.swift 的 dependencies")

changelog = pathlib.Path("CHANGELOG.md").read_text(encoding="utf-8")
releases = re.findall(r"^## (\d+(?:\.\d+)+)（(\d+)）", changelog, re.MULTILINE)
info = plistlib.loads(pathlib.Path("macOS/Info.plist").read_bytes())
if not releases or releases[0] != (info["CFBundleShortVersionString"], info["CFBundleVersion"]):
    errors.append("CHANGELOG.md 的最新发布版本与 Info.plist 不一致")
if any(int(new[1]) <= int(old[1]) for new, old in zip(releases, releases[1:])):
    errors.append("CHANGELOG.md 中每次发布的构建号须递增")

verification = pathlib.Path("docs/VERIFICATION.md").read_text(encoding="utf-8")
dates = re.findall(r"^## (\d{4}-\d{2}-\d{2})\b", verification, re.MULTILINE)
if dates != sorted(dates, reverse=True):
    errors.append("docs/VERIFICATION.md 的日期应由新到旧排列")

# 验证记录与版本日志描述当时的文件组织。其他文档中的源码路径应能在当前工作区定位。
roots = [source_root, pathlib.Path("macOS/Tests"), pathlib.Path("Tests")]
names = {path.name for root in roots for path in root.rglob("*.swift")}
documents = [pathlib.Path("AGENTS.md"), pathlib.Path("README.md"), *sorted(pathlib.Path("docs").rglob("*.md"))]
reference = re.compile(r"(?<![\w.+/-])((?:[\w.+-]+/)*[\w+-]+\.swift)\b")
for document in documents:
    if document == pathlib.Path("docs/VERIFICATION.md"):
        continue
    text = re.sub(r"https?://[^\s)>]+", "", document.read_text(encoding="utf-8"))
    for mentioned in sorted(set(reference.findall(text))):
        if "/" not in mentioned and mentioned in names:
            continue
        if not any((base / mentioned).is_file() for base in [pathlib.Path("."), document.parent, source_root]):
            errors.append(f"{document} 提到的 {mentioned} 已不存在")

# 文件名应与其中的主要类型一致；`Type+Topic.swift` 放该类型的扩展。
# 以下文件不以单个类型为中心，集中放同一主题的几个小类型或定义领域命名。
exempt = {
    "main.swift", "L10n.swift", "Models.swift",
    "PanelBackground.swift", "PanelCommands.swift"
}
declaration = r"(?:class|struct|enum|protocol|actor|extension)\s+{}\b"
for source in sources:
    text = source.read_text(encoding="utf-8")
    lines = len(text.splitlines())
    if lines > 500:
        errors.append(f"{source} 有 {lines} 行，超过 500 行维护上限")
    if source.name in exempt:
        continue
    type_name = source.stem.split("+")[0]
    if not re.search(declaration.format(re.escape(type_name)), text):
        errors.append(f"{source} 中没有名为 {type_name} 的类型或扩展，请让文件名与主要类型一致")

if errors:
    sys.exit("\n".join(errors))
print(f"已检查包依赖、版本、验证记录日期、文档引用及 {len(sources)} 个源文件的命名和行数。")
PY
