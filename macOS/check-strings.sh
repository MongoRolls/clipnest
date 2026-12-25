#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
/usr/bin/python3 - <<'PY'
import ast
import collections
import concurrent.futures
import json
import os
import pathlib
import re
import subprocess
import sys

# 由 Swift 解析注释、转义与多行字面量，再取出 L 的首个实参。
reference = re.compile(r'\(unresolved_decl_ref_expr [^\n]*\bname="L"[^\n]*\n')
literal = re.compile(r'\s*\(argument_list[^\n]*\n\s*\(argument\s*\n\s*\(string_literal_expr [^\n]*?\bvalue=("(?:\\.|[^"\\])*")')
# 先解析一次 swiftc 路径并用受限线程池并发解析，省去逐文件调用 xcrun 的启动开销。
swiftc = subprocess.check_output(["xcrun", "--find", "swiftc"], text=True).strip()
sources = sorted(pathlib.Path("macOS/Sources").rglob("*.swift"))

def parse_source(source):
    parsed = subprocess.run([swiftc, "-frontend", "-dump-parse", source], capture_output=True, text=True)
    found = []
    error = None
    if parsed.returncode == 0:
        tree = parsed.stdout
        for call in reference.finditer(tree):
            match = literal.match(tree, call.end())
            if not match:
                error = f"{source} 中 L 的首个参数必须是静态文本，请将变量通过格式参数传入。"
                break
            found.append(ast.literal_eval(match[1]))
    return parsed.returncode, parsed.stderr.strip(), found, error

keys = set()
jobs = os.environ.get("CLIPNEST_JOBS", "4")
if not re.fullmatch(r"[1-9][0-9]*", jobs):
    sys.exit("CLIPNEST_JOBS 必须是正整数。")
with concurrent.futures.ThreadPoolExecutor(max_workers=min(int(jobs), max(1, len(sources)))) as executor:
    for returncode, stderr, found, error in executor.map(parse_source, sources):
        if stderr:
            print(stderr, file=sys.stderr)
        if returncode != 0:
            sys.exit(returncode)
        if error:
            sys.exit(error)
        keys.update(found)
if not keys:
    sys.exit("未从源码中读取到本地化文案。")

table = "macOS/Resources/en.lproj/Localizable.strings"
translations = json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", table]))
chinese_table = "macOS/Resources/zh-Hans.lproj/Localizable.strings"
if json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", chinese_table])):
    sys.exit("简体中文直接显示源码中的原文，zh-Hans 不应覆盖这些键。")
specifier = re.compile(r'%(?:([1-9]\d*)\$)?[-+ #0]*\d*(?:\.\d+)?((?:hh|ll|[hlLzjt])?[@diuoxXfFeEgGaAcCsSp])')

def parameters(value):
    result = collections.Counter()
    offset = 0
    implicit = 0
    while (pos := value.find("%", offset)) >= 0:
        if value.startswith("%%", pos):
            offset = pos + 2
            continue
        match = specifier.match(value, pos)
        if not match:
            raise ValueError(f"无效的格式参数：{value!r}")
        implicit += 1
        result[(int(match[1] or implicit), match[2])] += 1
        offset = match.end()
    return result

errors = [f"缺少英文翻译：{key!r}" for key in sorted(keys - translations.keys())]
errors += [f"多余的英文翻译：{key!r}" for key in sorted(translations.keys() - keys)]
for key in sorted(keys & translations.keys()):
    translation = translations[key]
    if not isinstance(translation, str) or not translation.strip():
        errors.append(f"英文翻译为空：{key!r}")
    elif parameters(key) != parameters(translation):
        errors.append(f"英文格式参数不匹配：{key!r} → {translation!r}")
if errors:
    sys.exit("\n".join(errors))
print(f"已核对 {len(keys)} 条英文翻译及格式参数。")
PY
