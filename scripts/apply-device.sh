#!/bin/sh
# =============================================================================
#  把 G68 (NSY G68-PLUS / RK3568) 设备层应用到 iStoreOS 源码树
#
#  投递方式：**overlay-only**（不使用任何 u-boot .patch）
#    OpenWrt 的 Build/Prepare/Default 在解压 tarball 后执行：
#        [ ! -d ./src/ ] || cp ./src/. $PKG_BUILD_DIR
#    因此把改动文件放进 package/boot/uboot-rockchip/src/ 即会在编译前进入源码树。
#    我们投递 4 个"上游原版 + patch101 等价改动"的完整文件：
#      arch/arm/mach-rockchip/Makefile          boot_mode.o 编入 SPL
#      arch/arm/mach-rockchip/boot_mode.c       SPL 读 SARADC ch0 → 写 BROM 标志→复位进 MaskROM
#      arch/arm/mach-rockchip/rk3568/rk3568.c   spl_board_init() → setup_boot_mode()
#      arch/arm/dts/Makefile                    登记 rk3568-nsy-g68-plus.dtb
#    其余为纯新增板级文件（dts/dtsi/defconfig）与内核 DTS。
#
#  版本守卫：device/uboot/OVERLAY_BASE 锁定 u-boot 基准版本；iStoreOS 升级
#  u-boot 时直接失败并提示重新生成 overlay，绝不带病构建。
#
#  结束时调用 scripts/verify-maskrom.sh 校验核心功能（长按 Reset→MaskROM），
#  不通过则构建失败。
# =============================================================================
set -eu

ROOT="${1:?用法: apply-device.sh <iStoreOS源码根目录>}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
DEV="$HERE/device"
UB="$ROOT/package/boot/uboot-rockchip"
LOG="$HERE/apply-device.log"
: > "$LOG"

say() { echo "[apply-device] $*" | tee -a "$LOG"; }
die() { echo "[apply-device][FATAL] $*" | tee -a "$LOG" >&2; exit 1; }

[ -d "$UB" ] || die "找不到 $UB（iStoreOS 源码根目录不对？）"
[ -d "$DEV/uboot/overlay" ] || die "缺少 device/uboot/overlay"

# ---------- 0) 版本守卫 ----------
UV=$(sed -n 's/^PKG_VERSION:=//p' "$UB/Makefile" | head -1)
[ -n "$UV" ] || die "无法从 $UB/Makefile 读出 PKG_VERSION"
BASE=$(cat "$DEV/uboot/OVERLAY_BASE" 2>/dev/null || echo "")
[ "$UV" = "$BASE" ] || die "u-boot 版本不匹配：iStoreOS=$UV，overlay 基准=${BASE:-未定义}。
  iStoreOS 升级 u-boot 后请重新生成 device/uboot/overlay（u-boot v$UV 原版 + patch101 等价改动）。"
say "u-boot 版本校验通过：$UV"

# ---------- 1) overlay：4 个上游文件的完整替换 ----------
cp -a "$DEV/uboot/overlay/." "$UB/src/"
say "overlay 已投递到 $UB/src/（Makefile / boot_mode.c / rk3568.c / dts/Makefile）"

# ---------- 2) 纯新增板级文件 ----------
mkdir -p "$UB/src/arch/arm/dts" "$UB/src/configs"
cp -f "$DEV/uboot/static/rk3568-nsy-g68-plus.dts"         "$UB/src/arch/arm/dts/"
cp -f "$DEV/uboot/static/rk3568-nsy-g68-plus-u-boot.dtsi" "$UB/src/arch/arm/dts/"
cp -f "$DEV/uboot/static/nsy-g68-plus-rk3568_defconfig"   "$UB/src/configs/"
say "板级文件已放置（u-boot dts / dtsi / defconfig）"

# ---------- 3) 内核补丁（XPCS / SGMII 2.5G / combphy / dwmac 自适应）----------
if [ -d "$DEV/kernel-patches" ]; then
	mkdir -p "$ROOT/target/linux/rockchip/patches-6.6"
	cp -f "$DEV/kernel-patches/"*.patch "$ROOT/target/linux/rockchip/patches-6.6/"
	say "内核补丁已放置: $(ls "$DEV/kernel-patches" | tr '\n' ' ')"
fi

# ---------- 3.5) 内核驱动文件覆盖（RTL8367S 交换机，swconfig 路线）----------
# iStoreOS 自带的 rtl8367b.c 不支持 RTL8367S；这里用 immortalwrt standalone
# 已验证的驱动替换（并同步 rtl8366_smi.c/h 的新增寄存器读写接口与头文件枚举）。
# 版本守卫：仅在内核 6.6 上覆盖，避免上游升级内核后带病构建。
KMAKE="$ROOT/target/linux/rockchip/Makefile"
KPVER=$(sed -n 's/^KERNEL_PATCHVER:=//p' "$KMAKE" 2>/dev/null | head -1)
[ -n "$KPVER" ] || die "无法从 $KMAKE 读出 KERNEL_PATCHVER"
[ "$KPVER" = "6.6" ] || die "内核版本不匹配：iStoreOS=$KPVER，RTL8367S 驱动 overlay 仅适配 6.6。
  上游升级内核后请基于新版本重新移植 device/kernel-files/generic/。"
if [ -d "$DEV/kernel-files/generic" ]; then
	mkdir -p "$ROOT/target/linux/generic/files"
	cp -a "$DEV/kernel-files/generic/." "$ROOT/target/linux/generic/files/"
	N=$(cd "$DEV/kernel-files/generic" && find . -type f | wc -l)
	say "内核驱动 overlay 已投递到 target/linux/generic/files/（$N 个文件，RTL8367S/swconfig）"
else
	say "警告: 缺 device/kernel-files/generic，跳过交换机驱动覆盖"
fi

# ---------- 4) 内核 DTS ----------
mkdir -p "$ROOT/target/linux/rockchip/files/arch/arm64/boot/dts/rockchip"
cp -f "$DEV/kernel-dts/rk3568-nsy-g68-plus.dts" \
      "$ROOT/target/linux/rockchip/files/arch/arm64/boot/dts/rockchip/"
say "内核 DTS 已放置"

# ---------- 5) uboot-rockchip/Makefile：插入目标定义 + TARGETS ----------
MK="$UB/Makefile"
if ! grep -q "U-Boot/nsy-g68-plus-rk3568" "$MK"; then
	awk '
		/^define U-Boot\/rk3568\/Default/ && !done {
			print "define U-Boot/nsy-g68-plus-rk3568"
			print "  $(U-Boot/rk3568/Default)"
			print "  NAME:=NSY G68 PLUS"
			print "  BUILD_DEVICES:= \\"
			print "    nsy_g68-plus"
			print "endef"
			print ""
			done=1
		}
		{ print }
	' "$MK" > "$MK.new" && mv "$MK.new" "$MK"
	say "uboot-rockchip/Makefile: 已插入 U-Boot/nsy-g68-plus-rk3568"
fi
if ! sed -n '/^UBOOT_TARGETS/,/^$/p' "$MK" | grep -q "nsy-g68-plus-rk3568"; then
	awk '
		/^UBOOT_TARGETS/ { inlist=1 }
		inlist && /-rk3568[ \t]*\\?$/ && !done {
			print; print "  nsy-g68-plus-rk3568 \\"; done=1; next
		}
		{ print }
	' "$MK" > "$MK.new2" && mv "$MK.new2" "$MK"
	sed -n '/^UBOOT_TARGETS/,/^$/p' "$MK" | grep -q "nsy-g68-plus-rk3568" \
		|| die "UBOOT_TARGETS 插入失败（iStoreOS Makefile 结构变化）"
	say "uboot-rockchip/Makefile: UBOOT_TARGETS 已加入 nsy-g68-plus-rk3568"
fi

# ---------- 6) image/armv8.mk：追加 Device 块 ----------
IMG="$ROOT/target/linux/rockchip/image/armv8.mk"
[ -f "$IMG" ] || die "找不到 $IMG"
if ! grep -q "Device/nsy_g68-plus" "$IMG"; then
	cat >> "$IMG" <<'IMGBLOCK'

# ---- NSY G68-PLUS (RK3568) ----
define Device/nsy_g68-plus
  DEVICE_VENDOR := NSY
  DEVICE_MODEL := G68-PLUS
  SOC := rk3568
  DEVICE_DTS := rockchip/rk3568-nsy-g68-plus
  UBOOT_DEVICE_NAME := nsy-g68-plus-rk3568
endef
TARGET_DEVICES += nsy_g68-plus
IMGBLOCK
	say "image/armv8.mk: 已追加 Device/nsy_g68-plus"
fi

# ---------- 7) gen_image_generic.sh：rootfs_data 默认 4096 MiB ----------
GEN="$ROOT/scripts/gen_image_generic.sh"
[ -f "$GEN" ] || die "找不到 $GEN"
if ! grep -q 'ROOTFS_DATA_PARTSIZE' "$GEN"; then
	sed -i 's/^USERDATASIZE="2048"$/USERDATASIZE="${ROOTFS_DATA_PARTSIZE:-4096}"/' "$GEN"
	grep -q 'ROOTFS_DATA_PARTSIZE' "$GEN" \
		|| die "gen_image_generic.sh 结构变化：未找到 USERDATASIZE=\"2048\""
	say "gen_image_generic.sh: rootfs_data 默认 4096 MiB"
fi

# ---------- 7.5) 自定义 files/（Argon 必应壁纸等）----------
if [ -d "$DEV/files" ]; then
	mkdir -p "$ROOT/files"
	cp -a "$DEV/files/." "$ROOT/files/"
	say "自定义文件已放置到 $ROOT/files/（$(cd "$DEV/files" && find . -type f | wc -l) 个文件）"
fi

# ---------- 7.52) 板级网络映射（独立 board.d 脚本，不改上游 02_network）----------
# board_detect 按字母序 source /etc/board.d/*，02_network_g68 排在 02_network 之后，
# 因此可覆盖 G68 映射而不触碰上游文件；上游更新 02_network 时本脚本照旧生效。
BDSRC="$DEV/board.d/02_network_g68"
BDDST="$ROOT/target/linux/rockchip/armv8/base-files/etc/board.d"
if [ -f "$BDSRC" ]; then
	mkdir -p "$BDDST"
	cp -f "$BDSRC" "$BDDST/02_network_g68"
	chmod 0755 "$BDDST/02_network_g68"
	say "board.d: 已投递 02_network_g68（switch0: 0-3=lan / 4=wan / 6u@eth0 / 7u@eth1）"
else
	die "缺少 $BDSRC（G68 网络映射会缺失，LAN/WAN 不可用）"
fi

# ---------- 7.54) 内核 swconfig LED 选项（规避上游 6.6.144 -Werror）----------
NETDEV_MK="$ROOT/package/kernel/linux/modules/netdevices.mk"
if [ -f "$NETDEV_MK" ] && grep -q 'CONFIG_SWCONFIG_LEDS=y' "$NETDEV_MK"; then
	sed -i 's/CONFIG_SWCONFIG_LEDS=y/CONFIG_SWCONFIG_LEDS=n/' "$NETDEV_MK"
	grep -q 'CONFIG_SWCONFIG_LEDS=n' "$NETDEV_MK" || die "netdevices.mk 结构变化：无法关闭 SWCONFIG_LEDS"
	say "netdevices.mk: 已关闭 CONFIG_SWCONFIG_LEDS（kernel 6.6.144 swconfig_leds.c -Werror 枚举缺失）"
fi

# ---------- 7.55) 中文覆盖数据（按已安装应用条件投递）----------
if [ -d "$DEV/i18n-overlay" ]; then
	mkdir -p "$ROOT/files/usr/share/g68/i18n-overlay"
	cp -a "$DEV/i18n-overlay/." "$ROOT/files/usr/share/g68/i18n-overlay/"
	say "中文覆盖数据已放置: files/usr/share/g68/i18n-overlay/（$(cd "$DEV/i18n-overlay" && find . -type f | wc -l) 个文件）"
fi

# ---------- 7.6) 设备内核配置对齐（交换机驱动符号，仅供审计/自检核对）----------
if [ -f "$DEV/kernel-config" ]; then
	KCONF="$ROOT/target/linux/rockchip/armv8/config-6.6"
	[ -f "$KCONF" ] || { say "警告: 找不到 $KCONF，跳过内核配置对齐"; }
	if [ -f "$KCONF" ]; then
		if grep -q "G68 设备内核配置" "$KCONF"; then
			say "内核配置已对齐（跳过）"
		else
			{ echo ""; echo "# --- G68 设备内核配置（RTL8367S / swconfig）---"; cat "$DEV/kernel-config"; } >> "$KCONF"
			say "已向 config-6.6 追加 G68 内核配置（SWCONFIG / RTL8366_SMI / RTL8367B_PHY）"
		fi
	fi
fi

# ---------- 7.7) 第三方 feed：iStoreOS 官方 feeds 缺失的 quickstart / 网络向导 ----------
# 官方 feeds（packages / luci / store / third）不含 quickstart、luci-app-quickstart，
# config 中对应项会被 defconfig 静默丢弃 → 固件既无 iStoreOS 首页也无"网络向导"。
# 这里只声明 small 源；安装由 build.yml 按名执行，避免 install -a 覆盖官方同名包。
FCL="$ROOT/feeds.conf"
[ -f "$FCL" ] || cp "$ROOT/feeds.conf.default" "$FCL"
if ! grep -q '^src-git small ' "$FCL"; then
	echo 'src-git small https://github.com/kenzok8/small-package.git;main' >> "$FCL"
	say "feeds.conf: 已追加 small 源（quickstart / 网络向导 / ddns-go）"
else
	say "feeds.conf: small 源已存在"
fi


# ---------- 7.8) 服务菜单排序应用 luci-app-menusort（独立仓库单包）----------
# LuCI 服务菜单默认按英文 A-Z 排，中文界面下看起来杂乱。本包提供按
# 「英文名 A-Z → 中文名拼音」一键排序（/usr/bin/menusort），架构 all，
# 仅依赖 luci-base；与 standalone 固件保持一致。overlay-only 仓库没有
# 完整源码树，构建开始时把该包 clone 进上游 package/ 即可被 config 选中。
MENUDIR="$ROOT/package/luci-app-menusort"
if [ -f "$MENUDIR/Makefile" ] && grep -q 'PKG_NAME:=luci-app-menusort' "$MENUDIR/Makefile"; then
	say "menusort 已存在（$MENUDIR），跳过 clone"
	MENU_COMMIT=$(git ls-remote "https://github.com/iiibeloved/luci-app-menusort" HEAD 2>/dev/null | cut -f1 | cut -c1-12 || true)
else
	rm -rf "$MENUDIR"
	if git clone --depth 1 "https://github.com/iiibeloved/luci-app-menusort" "$MENUDIR"; then
		MENU_COMMIT=$(git -C "$MENUDIR" rev-parse --short=12 HEAD)
		rm -rf "$MENUDIR/.git" "$MENUDIR/.github"
		say "menusort 已投递到 package/luci-app-menusort"
	else
		rm -rf "$MENUDIR"
		die "menusort 克隆失败——服务菜单排序能力不可缺失"
	fi
fi



# ---------- 7.9) AdGuard Home 管理应用 luci-app-adguardhome（独立仓库单包）----------
# LuCI 服务菜单管理 Docker 版 AdGuard Home：安装插件仅添加菜单，进入页面
# 配置目录并点击「安装」后才真正拉取镜像部署容器（与 Home Assistant 一致）。
# overlay-only 仓库没有完整源码树，构建开始时 clone 进上游 package/ 即可被 config 选中。
AGHDIR="$ROOT/package/luci-app-adguardhome"
if [ -f "$AGHDIR/Makefile" ] && grep -q 'PKG_NAME:=luci-app-adguardhome' "$AGHDIR/Makefile"; then
	say "adguardhome 已存在（$AGHDIR），跳过 clone"
	AGH_COMMIT=$(git ls-remote "https://github.com/iiibeloved/luci-app-adguardhome" HEAD 2>/dev/null | cut -f1 | cut -c1-12 || true)
else
	rm -rf "$AGHDIR"
	if git clone --depth 1 "https://github.com/iiibeloved/luci-app-adguardhome" "$AGHDIR"; then
		AGH_COMMIT=$(git -C "$AGHDIR" rev-parse --short=12 HEAD)
		rm -rf "$AGHDIR/.git" "$AGHDIR/.github"
		say "adguardhome 已投递到 package/luci-app-adguardhome"
	else
		rm -rf "$AGHDIR"
		die "adguardhome 克隆失败——AdGuard Home 服务菜单不可缺失"
	fi
fi

# ---------- 7.10) 内置独立仓库应用版本守卫 + 构建时版本记录 ----------
# 两个单包仓库每次构建都实时拉取 main 最新版，版本是动态的：这里从实际投递的
# Makefile 读出版本，做最低版本守卫（回退即终止），并记录版本与源码 commit。
# 结果写入 files/etc/g68-app-versions 随固件发布，Release 说明再从这里取用。
MENUSORT_MIN_VERSION=1.0.8
ADGUARDHOME_MIN_VERSION=1.0.0

g68_pkg_field() {
	sed -n "s/^$2:=//p" "$1/Makefile" 2>/dev/null | head -n1 | tr -d '[:space:]'
}

g68_version_guard() {
	# $1=包名 $2=包目录 $3=最低版本
	V=$(g68_pkg_field "$2" PKG_VERSION)
	R=$(g68_pkg_field "$2" PKG_RELEASE)
	[ -n "$V" ] && printf '%s' "$V" | grep -Eq '^[0-9]+(\.[0-9]+){1,3}$' \
		|| die "$1 Makefile 缺少合法 PKG_VERSION（读到: '$V'）"
	[ -n "$R" ] && printf '%s' "$R" | grep -Eq '^[0-9]+$' \
		|| die "$1 Makefile 缺少合法 PKG_RELEASE（读到: '$R'）"
	LOWEST=$(printf '%s\n%s\n' "$3" "$V" | sort -V | head -n1)
	[ "$LOWEST" = "$3" ] || die "$1 版本回退: $V < 最低要求 $3"
	G68_VER="${V}-r${R}"
}

g68_version_guard luci-app-menusort "$MENUDIR" "$MENUSORT_MIN_VERSION"
MENUSORT_VERSION="$G68_VER"
g68_version_guard luci-app-adguardhome "$AGHDIR" "$ADGUARDHOME_MIN_VERSION"
ADGUARDHOME_VERSION="$G68_VER"

mkdir -p "$ROOT/files/etc"
{
	echo "# G68 内置独立仓库应用版本（构建时生成，勿手工编辑）"
	echo "MENUSORT_VERSION=$MENUSORT_VERSION"
	echo "MENUSORT_COMMIT=${MENU_COMMIT:-unknown}"
	echo "ADGUARDHOME_VERSION=$ADGUARDHOME_VERSION"
	echo "ADGUARDHOME_COMMIT=${AGH_COMMIT:-unknown}"
} > "$ROOT/files/etc/g68-app-versions"
say "内置应用版本: menusort $MENUSORT_VERSION / adguardhome $ADGUARDHOME_VERSION（已写入 files/etc/g68-app-versions）"

# ---------- 8) 核心功能守卫 ----------
sh "$HERE/scripts/verify-maskrom.sh" "$ROOT" || die "长按 Reset→MaskROM 核心功能校验失败"
say "完成（overlay-only，u-boot $UV，核心功能守卫通过）"
