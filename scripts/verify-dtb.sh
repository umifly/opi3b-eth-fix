#!/usr/bin/env bash
# 校验编译产出的 rk3566-orangepi-3b.dtb 是否已正确合入 GMAC1 网口补丁
# 用法：
#   bash scripts/verify-dtb.sh <linux-dtb-*.deb 或 rk3566-orangepi-3b.dtb> <100m|1000m-tuned|none> [legacy|current]

set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "用法: $0 <deb_or_dtb_path> <100m|1000m-tuned|none> [legacy|current]" >&2
  exit 1
fi

INPUT_PATH="$1"
MODE="$2"
BRANCH="${3:-legacy}"

if [[ ! -f "$INPUT_PATH" ]]; then
  echo "错误：未找到输入文件: $INPUT_PATH" >&2
  exit 1
fi

if ! command -v dtc >/dev/null 2>&1; then
  echo "错误：未找到 dtc（请安装 device-tree-compiler）" >&2
  exit 1
fi

TMPDIR_WORK="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_WORK"' EXIT

DTB_PATH="$INPUT_PATH"
if [[ "$INPUT_PATH" == *.deb ]]; then
  echo "正在解包 DTB deb: $INPUT_PATH"
  dpkg-deb -x "$INPUT_PATH" "$TMPDIR_WORK/pkg"
  DTB_PATH="$(find "$TMPDIR_WORK/pkg" -name 'rk3566-orangepi-3b.dtb' | head -n 1 || true)"
  if [[ -z "$DTB_PATH" ]]; then
    echo "错误：在 $INPUT_PATH 中未找到 rk3566-orangepi-3b.dtb" >&2
    exit 1
  fi
fi

DTS_OUT="$TMPDIR_WORK/decompiled.dts"
echo "正在反编译: $DTB_PATH"
dtc -q -I dtb -O dts -o "$DTS_OUT" "$DTB_PATH"

python3 - "$DTS_OUT" "$MODE" "$BRANCH" <<'PY'
import re
import sys

dts_path, mode, branch = sys.argv[1], sys.argv[2], sys.argv[3]
text = open(dts_path, "r", encoding="utf-8", errors="replace").read()


def extract_block(src: str, header_regex: str) -> str:
    m = re.search(header_regex, src)
    if not m:
        return ""
    start = src.find("{", m.start())
    if start == -1:
        return ""
    depth = 0
    for i in range(start, len(src)):
        ch = src[i]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return src[start + 1 : i]
    return ""


def parse_u32_prop(block: str, prop: str):
    m = re.search(rf"\b{re.escape(prop)}\s*=\s*<([^>]+)>;", block)
    if not m:
        return None
    tok = m.group(1).strip().split()[0]
    return int(tok, 0)


# 1. 建立 phandle -> (node_name, drive-strength) 映射
phandle_info = {}
for m in re.finditer(r"([a-zA-Z0-9_,@.-]+)\s*\{([^{}]*?phandle\s*=\s*<([^>]+)>;[^{}]*?)\};", text, re.S):
    name = m.group(1)
    body = m.group(2)
    ph = int(m.group(3).strip().split()[0], 0)
    ds = parse_u32_prop(body, "drive-strength")
    phandle_info[ph] = (name, ds)

# 2. 解析 /ethernet@fe010000
eth_block = extract_block(text, r"\bethernet@fe010000\s*\{")
if not eth_block:
    print("FAIL: 未找到 ethernet@fe010000 节点", file=sys.stderr)
    sys.exit(1)

tx_delay = parse_u32_prop(eth_block, "tx_delay")
rx_delay = parse_u32_prop(eth_block, "rx_delay")
max_speed = parse_u32_prop(eth_block, "max-speed")
mdio_block = extract_block(eth_block, r"\bmdio\s*\{")
phy_block = extract_block(mdio_block, r"\bphy@0\s*\{") if mdio_block else ""
clk_out_hz = parse_u32_prop(phy_block, "motorcomm,clk-out-frequency-hz") if phy_block else None
has_no_sleep = bool(re.search(r"\bmotorcomm,auto-sleep-disabled\s*;", phy_block)) if phy_block else False
has_keep_pll = bool(re.search(r"\bmotorcomm,keep-pll-enabled\s*;", phy_block)) if phy_block else False
print(f"ethernet@fe010000: tx_delay={hex(tx_delay) if tx_delay is not None else None}, "
      f"rx_delay={hex(rx_delay) if rx_delay is not None else None}, "
      f"max-speed={max_speed}")
print(f"ethernet@fe010000/mdio/phy@0: clk-out-hz={clk_out_hz}, "
      f"auto-sleep-disabled={has_no_sleep}, keep-pll-enabled={has_keep_pll}")

# 3. 解析 3 个 GMAC1 TX 所在 pinctrl 组中的 6 根 TX 引脚
# (group_node, bank, pin_idx, label)
expected_tx_pins = [
    ("gmac1m0-tx-bus2", 3, 13, "TXD0 (GPIO3_B5)"),
    ("gmac1m0-tx-bus2", 3, 14, "TXD1 (GPIO3_B6)"),
    ("gmac1m0-tx-bus2", 3, 15, "TXEN (GPIO3_B7)"),
    ("gmac1m0-rgmii-clk", 3, 6, "TXCLK (GPIO3_A6)"),
    ("gmac1m0-rgmii-bus", 3, 2, "TXD2 (GPIO3_A2)"),
    ("gmac1m0-rgmii-bus", 3, 3, "TXD3 (GPIO3_A3)"),
]

group_pins = {}
for grp in ("gmac1m0-tx-bus2", "gmac1m0-rgmii-clk", "gmac1m0-rgmii-bus"):
    blk = extract_block(text, rf"\b{re.escape(grp)}\s*\{{")
    if not blk:
        print(f"FAIL: 未找到 pinctrl 节点 {grp}", file=sys.stderr)
        sys.exit(1)
    m = re.search(r"rockchip,pins\s*=\s*<([^>]+)>;", blk, re.S)
    if not m:
        print(f"FAIL: {grp} 缺少 rockchip,pins 属性", file=sys.stderr)
        sys.exit(1)
    nums = [int(tok, 0) for tok in m.group(1).split()]
    if len(nums) % 4 != 0:
        print(f"FAIL: {grp} rockchip,pins 单元数不是 4 的倍数 ({len(nums)})", file=sys.stderr)
        sys.exit(1)
    pins = {}
    for i in range(0, len(nums), 4):
        bank, pin, mux, ph = nums[i : i + 4]
        pins[(bank, pin)] = (mux, ph)
    group_pins[grp] = pins

tx_ds_results = []
for grp, bank, pin, label in expected_tx_pins:
    entry = group_pins[grp].get((bank, pin))
    if not entry:
        print(f"FAIL: {grp} 中未找到引脚 {label}", file=sys.stderr)
        sys.exit(1)
    mux, ph = entry
    pc_name, ds = phandle_info.get(ph, ("<unknown>", None))
    tx_ds_results.append((label, pc_name, ds))
    print(f"  {label:16s} -> phandle={hex(ph)} ({pc_name}), drive-strength={ds}")

errors = []
if mode == "100m":
    if max_speed != 100:
        errors.append(f"max-speed 期望 100，实际为 {max_speed}")
    for label, pc_name, ds in tx_ds_results:
        if ds != 5:
            errors.append(f"{label} drive-strength 期望 5，实际为 {ds} ({pc_name})")
elif mode == "1000m-tuned":
    if tx_delay != 0x49:
        errors.append(f"tx_delay 期望 0x49，实际为 {hex(tx_delay) if tx_delay is not None else None}")
    if rx_delay != 0x00:
        errors.append(f"rx_delay 期望 0x00，实际为 {hex(rx_delay) if rx_delay is not None else None}")
    if max_speed is not None and max_speed < 1000:
        errors.append(f"1000m-tuned 模式不应限制 max-speed={max_speed}")
    for label, pc_name, ds in tx_ds_results:
        if ds != 5:
            errors.append(f"{label} drive-strength 期望 5，实际为 {ds} ({pc_name})")
elif mode == "none":
    print("mode=none：仅校验 DTB 结构可读，不强制要求补丁属性。")
else:
    errors.append(f"未知校验模式: {mode}")

if branch == "current" and mode in ("100m", "1000m-tuned"):
    if clk_out_hz != 125000000:
        errors.append(f"6.6 (current) phy@0 motorcomm,clk-out-frequency-hz 期望 125000000，实际为 {clk_out_hz}")
    if not has_no_sleep:
        errors.append("6.6 (current) phy@0 缺少 motorcomm,auto-sleep-disabled;")
    if not has_keep_pll:
        errors.append("6.6 (current) phy@0 缺少 motorcomm,keep-pll-enabled;")

if errors:
    print("DTB 校验失败：", file=sys.stderr)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    sys.exit(1)

print(f"PASS: rk3566-orangepi-3b.dtb 符合 branch={branch}, mode={mode} 全部预期！")
PY
