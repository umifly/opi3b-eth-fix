#!/usr/bin/env bash
# Orange Pi 3B (v1.1.1) 网口一键修复脚本（限制 100Mbps/Full + 拉高 GMAC1 TX 驱动强度）
# 适用：Rockchip RK3566 Orange Pi 3B (v1.1.1, YT8531 PHY)，兼容 Orange Pi 官方镜像与 Armbian
# 原理：
#   1. 开机早期将 GMAC1 TX 引脚（TXD0..3 / TXCLK / TXEN）GRF 驱动强度设为最大值 0x3f；
#   2. 通过 SIOCETHTOOL 在内核 phylib 层关闭 1000baseT 自协商通告（保留 autoneg=1，仅通告 10/100Mbps）。
# 零外部依赖：仅使用系统自带 python3 与 systemd（不依赖 io / ethtool）。
#
# 用法：
#   sudo bash opi3b-eth-100m-fix.sh             # 安装并立即生效（默认）
#   sudo bash opi3b-eth-100m-fix.sh --install   # 同上
#   sudo bash opi3b-eth-100m-fix.sh --status    # 只读查看当前状态
#   sudo bash opi3b-eth-100m-fix.sh --uninstall # 卸载并恢复默认（重启后生效）
#   sudo bash opi3b-eth-100m-fix.sh --force     # 跳过板型校验强行安装

set -euo pipefail

HELPER="/usr/local/sbin/opi3b-eth-fix.py"
SVC_GRF="/etc/systemd/system/opi3b-eth-fix.service"
SVC_100M="/etc/systemd/system/opi3b-eth-100m.service"
ETH_DEV_DIR="/sys/devices/platform/fe010000.ethernet"

MODE="install"
FORCE=0

usage() {
  sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
}

for arg in "$@"; do
  case "$arg" in
    --install)   MODE="install" ;;
    --status)    MODE="status" ;;
    --uninstall) MODE="uninstall" ;;
    --force)     FORCE=1 ;;
    -h|--help)   usage; exit 0 ;;
    *)
      echo "未知参数: $arg" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "请使用 root 权限运行，例如: sudo bash $0" >&2
  exit 1
fi

check_platform() {
  if [[ "$FORCE" -eq 1 ]]; then
    return 0
  fi
  local model=""
  if [[ -r /proc/device-tree/model ]]; then
    model="$(tr -d '\0' < /proc/device-tree/model)"
  fi
  if [[ ! -d "$ETH_DEV_DIR" ]]; then
    echo "错误：未检测到 $ETH_DEV_DIR（当前机型: ${model:-unknown}），已中止。" >&2
    echo "如确认硬件匹配，可附加 --force 参数。" >&2
    exit 1
  fi
  if [[ "$model" != *"OPi 3B"* && "$model" != *"Orange Pi 3B"* ]]; then
    echo "错误：当前机型为 '${model:-unknown}'，并非 Orange Pi 3B，已中止以防误写 GRF 寄存器。" >&2
    echo "如确认硬件匹配，可附加 --force 参数。" >&2
    exit 1
  fi
}

find_iface() {
  if [[ -d "${ETH_DEV_DIR}/net" ]]; then
    ls -1 "${ETH_DEV_DIR}/net" 2>/dev/null | head -n 1 || true
  fi
}

write_helper() {
  cat > "$HELPER" <<'PY'
#!/usr/bin/env python3
"""Orange Pi 3B v1.1.1: raise GMAC1 TX drive strength and cap link at 100Mbps."""
import array
import fcntl
import mmap
import os
import socket
import struct
import sys
import time

GRF_BASE = 0xFDC60000
GRF_SIZE = 0x1000
# (offset, write_value_with_hi16_mask, check_mask, expected_value)
GRF_WRITES = (
    (0x0284, 0x3F3F3F3F, 0x3F3F, 0x3F3F),  # TXD2, TXD3
    (0x028C, 0x003F003F, 0x003F, 0x003F),  # TXCLK
    (0x0298, 0x3F003F00, 0x3F00, 0x3F00),  # TXD0
    (0x029C, 0x3F3F3F3F, 0x3F3F, 0x3F3F),  # TXD1, TXEN
)

NET_DIR = "/sys/devices/platform/fe010000.ethernet/net"
SIOCETHTOOL = 0x8946
ETHTOOL_GSET = 0x00000001
ETHTOOL_SSET = 0x00000002
ADVERTISED_1000MASK = 0x30  # 1000baseT Half (0x10) | Full (0x20)
ADVERTISED_100_10_MASK = 0x0F


def apply_grf():
    fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
    try:
        mm = mmap.mmap(
            fd, GRF_SIZE, mmap.MAP_SHARED,
            mmap.PROT_READ | mmap.PROT_WRITE, offset=GRF_BASE,
        )
        try:
            for off, write_val, _, _ in GRF_WRITES:
                struct.pack_into("<I", mm, off, write_val)
            for off, _, mask, expect in GRF_WRITES:
                cur = struct.unpack_from("<I", mm, off)[0]
                if (cur & mask) != expect:
                    raise RuntimeError(
                        f"GRF 0x{GRF_BASE + off:08x} mismatch: got 0x{cur:08x}, expect masked 0x{expect:04x}"
                    )
                print(f"GRF 0x{GRF_BASE + off:08x} = 0x{cur:08x} (OK)")
        finally:
            mm.close()
    finally:
        os.close(fd)


def read_grf():
    fd = os.open("/dev/mem", os.O_RDONLY | os.O_SYNC)
    try:
        mm = mmap.mmap(fd, GRF_SIZE, mmap.MAP_SHARED, mmap.PROT_READ, offset=GRF_BASE)
        try:
            for off in (0x0284, 0x028C, 0x0298, 0x029C, 0x0388):
                cur = struct.unpack_from("<I", mm, off)[0]
                print(f"GRF 0x{GRF_BASE + off:08x} = 0x{cur:08x}")
        finally:
            mm.close()
    finally:
        os.close(fd)


def find_iface(timeout_s=20):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if os.path.isdir(NET_DIR):
            names = [n for n in os.listdir(NET_DIR) if n]
            if names:
                return sorted(names)[0]
        time.sleep(0.3)
    raise RuntimeError(f"Ethernet interface not found under {NET_DIR}")


def ethtool_ecmd(sock, iface, buf):
    arr = array.array("B", buf)
    addr, _ = arr.buffer_info()
    ifreq = struct.pack("16sP", iface.encode("ascii"), addr)
    fcntl.ioctl(sock.fileno(), SIOCETHTOOL, ifreq)
    return arr.tobytes()


def show_ethtool(iface):
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        gset = struct.pack("<I", ETHTOOL_GSET) + b"\x00" * 40
        raw = ethtool_ecmd(sock, iface, gset)
        supported, advertising = struct.unpack_from("<II", raw, 4)
        autoneg = raw[18]
        print(
            f"{iface}: supported=0x{supported:08x} advertising=0x{advertising:08x} "
            f"autoneg={autoneg} 1000M_adv={'on' if (advertising & ADVERTISED_1000MASK) else 'off'}"
        )
    except OSError as exc:
        print(f"{iface}: ethtool read failed: {exc}")
    finally:
        sock.close()


def cap_100m(timeout_s=25):
    iface = find_iface(timeout_s=timeout_s)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        deadline = time.time() + timeout_s
        last_err = None
        while time.time() < deadline:
            try:
                gset = struct.pack("<I", ETHTOOL_GSET) + b"\x00" * 40
                raw = ethtool_ecmd(sock, iface, gset)
                supported, advertising = struct.unpack_from("<II", raw, 4)
                autoneg = raw[18]
                if supported == 0:
                    time.sleep(0.5)
                    continue
                new_adv = advertising & ~ADVERTISED_1000MASK
                if (new_adv & ADVERTISED_100_10_MASK) == 0:
                    new_adv |= supported & ADVERTISED_100_10_MASK
                if (advertising & ADVERTISED_1000MASK) == 0 and autoneg == 1:
                    print(f"{iface}: already capped at 100Mbps (adv=0x{advertising:08x})")
                    return
                buf = bytearray(raw)
                struct.pack_into("<I", buf, 0, ETHTOOL_SSET)
                struct.pack_into("<I", buf, 8, new_adv)
                buf[18] = 1  # AUTONEG_ENABLE
                ethtool_ecmd(sock, iface, bytes(buf))
                raw2 = ethtool_ecmd(sock, iface, gset)
                _, adv2 = struct.unpack_from("<II", raw2, 4)
                print(
                    f"{iface}: advertising 0x{advertising:08x} -> 0x{adv2:08x} (1000M disabled, autoneg=1)"
                )
                return
            except OSError as exc:
                last_err = exc
                time.sleep(0.5)
        raise RuntimeError(f"Failed to cap {iface} to 100Mbps: {last_err}")
    finally:
        sock.close()


def main():
    if "--status" in sys.argv:
        read_grf()
        try:
            show_ethtool(find_iface(timeout_s=2))
        except RuntimeError as exc:
            print(exc)
        return
    grf_only = "--grf-only" in sys.argv
    speed_only = "--speed-only" in sys.argv
    if not speed_only:
        apply_grf()
    if not grf_only:
        cap_100m()


if __name__ == "__main__":
    main()
PY
  chmod 0755 "$HELPER"
}

write_units() {
  cat > "$SVC_GRF" <<UNIT
[Unit]
Description=Orange Pi 3B GMAC1 TX drive strength fix
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target NetworkManager.service networking.service systemd-networkd.service
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 ${HELPER} --grf-only
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT

  cat > "$SVC_100M" <<UNIT
[Unit]
Description=Orange Pi 3B cap Ethernet advertising to 100Mbps
After=opi3b-eth-fix.service NetworkManager.service networking.service systemd-networkd.service
Wants=opi3b-eth-fix.service

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 ${HELPER}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT
}

do_status() {
  echo "=== 服务状态 ==="
  for svc in opi3b-eth-fix.service opi3b-eth-100m.service; do
    printf "  %-24s enabled=%s active=%s\n" \
      "$svc" \
      "$(systemctl is-enabled "$svc" 2>/dev/null || echo not-installed)" \
      "$(systemctl is-active "$svc" 2>/dev/null || echo inactive)"
  done

  echo "=== 寄存器与 PHY 通告状态 ==="
  python3 - <<'PY'
import array, fcntl, mmap, os, socket, struct
fd = os.open("/dev/mem", os.O_RDONLY | os.O_SYNC)
mm = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ, offset=0xFDC60000)
for off in (0x0284, 0x028C, 0x0298, 0x029C, 0x0388):
    print(f"  GRF 0x{0xFDC60000 + off:08x} = 0x{struct.unpack_from('<I', mm, off)[0]:08x}")
mm.close()
os.close(fd)
net_dir = "/sys/devices/platform/fe010000.ethernet/net"
names = sorted(os.listdir(net_dir)) if os.path.isdir(net_dir) else []
if names:
    iface = names[0]
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        arr = array.array("B", struct.pack("<I", 1) + b"\x00" * 40)
        addr, _ = arr.buffer_info()
        fcntl.ioctl(sock.fileno(), 0x8946, struct.pack("16sP", iface.encode("ascii"), addr))
        raw = arr.tobytes()
        sup, adv = struct.unpack_from("<II", raw, 4)
        print(f"  {iface}: supported=0x{sup:08x} advertising=0x{adv:08x} autoneg={raw[18]} 1000M_adv={'on' if (adv & 0x30) else 'off'}")
    except OSError as exc:
        print(f"  {iface}: ethtool read failed: {exc}")
    finally:
        sock.close()
PY

  local iface
  iface="$(find_iface)"
  if [[ -n "$iface" ]]; then
    echo "=== 网卡状态 ($iface) ==="
    echo "  speed=$(cat "/sys/class/net/${iface}/speed" 2>/dev/null || echo unknown) duplex=$(cat "/sys/class/net/${iface}/duplex" 2>/dev/null || echo unknown) state=$(cat "/sys/class/net/${iface}/operstate" 2>/dev/null || echo unknown)"
    ip -br addr show "$iface"
  else
    echo "未找到有线网卡（$ETH_DEV_DIR/net）"
  fi
}

do_uninstall() {
  echo "正在卸载 Orange Pi 3B 网口修复..."
  systemctl disable --now opi3b-eth-100m.service opi3b-eth-fix.service 2>/dev/null || true
  rm -f "$SVC_100M" "$SVC_GRF" "$HELPER"
  systemctl daemon-reload
  echo "卸载完成。GRF 寄存器与千兆自协商通告将在重启后恢复默认。"
}

do_install() {
  check_platform
  command -v python3 >/dev/null 2>&1 || { echo "错误：未找到 python3" >&2; exit 1; }
  command -v systemctl >/dev/null 2>&1 || { echo "错误：未找到 systemctl" >&2; exit 1; }
  [[ -e /dev/mem ]] || { echo "错误：未找到 /dev/mem（内核未开放或无权限）" >&2; exit 1; }

  echo "[1/4] 写入修复脚本: $HELPER"
  write_helper

  echo "[2/4] 写入并启用 systemd 服务"
  write_units
  systemctl daemon-reload
  systemctl enable opi3b-eth-fix.service opi3b-eth-100m.service

  echo "[3/4] 立即应用修复"
  systemctl restart opi3b-eth-fix.service
  systemctl restart opi3b-eth-100m.service

  local iface
  iface="$(find_iface)"
  if [[ -n "$iface" ]]; then
    echo "[4/4] 等待 $iface 建链至 100Mbps/Full..."
    for _ in $(seq 1 20); do
      local spd st
      spd="$(cat "/sys/class/net/${iface}/speed" 2>/dev/null || true)"
      st="$(cat "/sys/class/net/${iface}/operstate" 2>/dev/null || true)"
      if [[ "$spd" == "100" && "$st" == "up" ]]; then
        break
      fi
      sleep 0.5
    done
    # 若 NetworkManager 存在且当前无 IPv4 地址，尝试触发一次连接
    if command -v nmcli >/dev/null 2>&1; then
      if ! ip -4 addr show "$iface" | grep -q 'inet '; then
        nmcli device connect "$iface" >/dev/null 2>&1 || true
        sleep 2
      fi
    fi
  fi

  echo
  do_status
  echo
  echo "安装完成，已设为开机自启。建议执行一次 'sudo reboot' 复核重启后自动生效。"
}

case "$MODE" in
  install)   do_install ;;
  status)    do_status ;;
  uninstall) do_uninstall ;;
esac
