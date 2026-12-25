"""交替启动两个发布优化版本，按场景比较单次操作耗时的中位数。"""
import argparse
import os
from pathlib import Path
from statistics import median
import subprocess


def run(binary, skip_clipboard):
    command = ["nice", "-n", "15", binary]
    if skip_clipboard:
        command.append("--skip-clipboard")
    output = subprocess.check_output(command, text=True)
    times, checks = {}, {}
    for line in output.splitlines():
        name, ms, check = line.split()
        times[name] = float(ms)
        checks[name] = int(check)
    if not times:
        raise ValueError(f"{binary} 没有返回测量结果")
    return times, checks


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--skip-clipboard", action="store_true")
    parser.add_argument("--baseline", default="baseline")
    parser.add_argument("--optimized", default="optimized")
    args = parser.parse_args()
    os.chdir(Path(__file__).resolve().parents[1])
    root = Path(".work/performance").resolve()
    os.environ["TMPDIR"] = str(root / "temp")
    samples = {"baseline": [], "optimized": []}
    expected = None
    for i in range(9):
        for version in (list(samples) if i % 2 == 0 else reversed(samples)):
            times, checks = run(root / getattr(args, version), args.skip_clipboard)
            if expected is None:
                expected = checks
            elif expected != checks:
                raise ValueError(f"第 {i + 1} 轮 {version} 校验值不同，预期 {expected}，实际 {checks}")
            samples[version].append(times)
            print(i + 1, version, times, flush=True)
    print("场景\t优化前(ms)\t优化后(ms)\t加速比")
    for name in expected:
        before, after = [median(result[name] for result in group) for group in samples.values()]
        print(f"{name}\t{before:.4f}\t{after:.4f}\t{before / after:.2f}x")


if __name__ == "__main__":
    main()
