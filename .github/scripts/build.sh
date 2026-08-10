#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# 🐧 编译并打包 raphael 的 crDroid 内核,CI 和本地都跑这一份。
#
#   用法:build.sh [阶段 ...]
#   阶段:toolchain | patches | config | kernel | package | all(默认 all)

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
KERNEL_DIR=${KERNEL_DIR:-$(cd -- "$SCRIPT_DIR/../.." && pwd)}

# --- 编译什么 ----------------------------------------------------------------
ARCH=${ARCH:-arm64}
DEFCONFIG=${DEFCONFIG:-vendor/sm8150-perf_defconfig}
CONFIG_FRAGMENTS=${CONFIG_FRAGMENTS:-vendor/debugfs.config vendor/xiaomi/sm8150-common.config vendor/xiaomi/raphael.config}
DEVICE=${DEVICE:-raphael}
# 基础设备树 + 本机型的 DT overlay
BASE_DTBS=${BASE_DTBS:-sm8150-xiaomi.dtb sm8150-v2-xiaomi.dtb sm8150p-xiaomi.dtb sm8150p-v2-xiaomi.dtb}
DEVICE_DTBO=${DEVICE_DTBO:-raphael-sm8150-overlay.dtbo}
DTBO_PAGE_SIZE=${DTBO_PAGE_SIZE:-4096}

# --- 东西放哪 ----------------------------------------------------------------
OUT_DIR=${OUT_DIR:-$KERNEL_DIR/out}
ARTIFACT_DIR=${ARTIFACT_DIR:-$OUT_DIR/artifacts}
TOOLCHAIN_DIR=${TOOLCHAIN_DIR:-$KERNEL_DIR/toolchain/clang}
ANYKERNEL_DIR=${ANYKERNEL_DIR:-$OUT_DIR/AnyKernel3}

# --- 工具链与打包工具的来源 --------------------------------------------------
CLANG_URL=${CLANG_URL:-https://github.com/bachnxuan/aosp_clang_mirror/releases/download/clang-r563880c-13989888/clang-r563880c.tar.gz}
ANYKERNEL_URL=${ANYKERNEL_URL:-https://github.com/osm0sis/AnyKernel3.git}
ANYKERNEL_BRANCH=${ANYKERNEL_BRANCH:-master}

# --- Droidspaces(容器运行时)支持 -------------------------------------------
# 配置片段在 .github/Droidspaces 里,设 0 就是原版内核
DROIDSPACES=${DROIDSPACES:-1}
DROIDSPACES_DIR=${DROIDSPACES_DIR:-$SCRIPT_DIR/../Droidspaces}

# --- Docker 需要的内核选项 ---------------------------------------------------
# 片段在 .github/docker/docker.config,设 0 就不加这些选项
DOCKER=${DOCKER:-1}
DOCKER_CONFIG=${DOCKER_CONFIG:-$SCRIPT_DIR/../docker/docker.config}

# --- 编译期补丁 --------------------------------------------------------------
# 上面两份片段要能编过就得先打这些补丁,所以不受开关控制
PATCHES_DIR=${PATCHES_DIR:-$SCRIPT_DIR/../patches}

# --- 其他开关 ----------------------------------------------------------------
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}
USE_CCACHE=${USE_CCACHE:-0}
KBUILD_BUILD_USER=${KBUILD_BUILD_USER:-builder}
KBUILD_BUILD_HOST=${KBUILD_BUILD_HOST:-$DEVICE}
export KBUILD_BUILD_USER KBUILD_BUILD_HOST
ZIP_NAME=${ZIP_NAME:-}

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf '\n\033[1;31m❌ 错误:\033[0m %s\n' "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "PATH 里找不到 '$1'${2:+($2)}"; }

# 内核自带的 dtc(1.4.4)编不了小米的 DT overlay,用 DTC_EXT 换成系统的 dtc
resolve_dtc() {
	if [ -n "${DTC_EXT:-}" ]; then
		[ -x "$DTC_EXT" ] || die "DTC_EXT=$DTC_EXT 不可执行"
	else
		need dtc "请安装 device-tree-compiler 包"
		DTC_EXT=$(command -v dtc)
	fi
	local ver major minor
	ver=$("$DTC_EXT" --version | sed -n 's/^Version: DTC \([0-9.]*\).*/\1/p')
	major=${ver%%.*}; minor=$(printf '%s' "$ver" | cut -d. -f2)
	if [ "${major:-0}" -lt 1 ] || { [ "$major" -eq 1 ] && [ "${minor:-0}" -lt 5 ]; }; then
		die "dtc $ver 太旧,编不了小米的 DT overlay(需要 >= 1.5)"
	fi
	info "🌲 dtc:$DTC_EXT($ver)"
	export DTC_EXT
}

# 公共 kbuild 参数。纯 LLVM 编译,不需要额外的 GNU binutils
kbuild_args() {
	MAKE_ARGS=(
		-C "$KERNEL_DIR"
		O="$OUT_DIR"
		ARCH="$ARCH"
		LLVM=1
		LLVM_IAS=1
		CROSS_COMPILE=aarch64-linux-gnu-
		CLANG_TRIPLE=aarch64-linux-gnu-
		DTC_EXT="$DTC_EXT"
	)
	if [ "$USE_CCACHE" = 1 ] && command -v ccache >/dev/null 2>&1; then
		MAKE_ARGS+=(CC="ccache clang" HOSTCC="ccache clang")
	fi
}

stage_toolchain() {
	log "🧰 工具链"
	if [ -x "$TOOLCHAIN_DIR/bin/clang" ]; then
		info "复用已有的 $TOOLCHAIN_DIR"
	else
		need curl
		local dl="$(dirname "$TOOLCHAIN_DIR")/.download"
		mkdir -p "$dl" "$TOOLCHAIN_DIR"
		info "⬇️ 下载 $CLANG_URL"
		curl -fL --retry 3 --retry-delay 5 --connect-timeout 30 \
			-o "$dl/clang.tar.gz" "$CLANG_URL" || die "Clang 下载失败"
		info "📂 解压到 $TOOLCHAIN_DIR"
		tar -xzf "$dl/clang.tar.gz" -C "$TOOLCHAIN_DIR"
		rm -rf "$dl"
		[ -x "$TOOLCHAIN_DIR/bin/clang" ] || die "压缩包里没有 bin/clang"
	fi
	export PATH="$TOOLCHAIN_DIR/bin:$PATH"
	info "$("$TOOLCHAIN_DIR/bin/clang" --version | head -1)"
	info "$("$TOOLCHAIN_DIR/bin/ld.lld" --version | head -1)"
}

# 提醒那些写在片段里、但最终 .config 没生效的选项(一般是依赖没满足)
check_fragments_applied() {
	local frag sym val missing=0
	for frag in "$@"; do
		while IFS= read -r line; do
			case $line in \#*|'') continue;; *=*) ;; *) continue;; esac
			sym=${line%%=*}; val=${line#*=}
			if [ "$val" = n ]; then
				grep -qx "# $sym is not set" "$OUT_DIR/.config" && continue
				grep -qx "$sym=n" "$OUT_DIR/.config" && continue
			else
				grep -qxF "$sym=$val" "$OUT_DIR/.config" && continue
			fi
			printf '    \033[1;33m⚠️ 警告:\033[0m %s 没有生效(来自 %s)\n' \
				"$line" "$(basename "$frag")"
			missing=$((missing + 1))
		done < "$frag"
	done
	[ "$missing" -eq 0 ] && info "✅ 片段里的选项全部生效"
	return 0
}

# 读出编译进内核的 KernelSU-Next / SUSFS 版本(和 drivers/kernelsu/Makefile 一样算)
ksu_versions() {
	KSU_VERSION=; KSU_TAG=; SUSFS_VERSION=
	local mk=$KERNEL_DIR/drivers/kernelsu/Makefile git_ver
	grep -qx 'CONFIG_KSU=y' "$OUT_DIR/.config" 2>/dev/null || return 0
	[ -f "$mk" ] || return 0
	git_ver=$(awk -F= '/^KSU_GIT_VERSION[ \t]*:?=/ {gsub(/[^0-9]/, "", $2); print $2; exit}' "$mk")
	KSU_TAG=$(awk -F= '/^KSU_GIT_TAG[ \t]*:?=/ {gsub(/[ \t]/, "", $2); print $2; exit}' "$mk")
	[ -n "$git_ver" ] && KSU_VERSION=$((30000 + git_ver + 200))
	if grep -qx 'CONFIG_KSU_SUSFS=y' "$OUT_DIR/.config" 2>/dev/null; then
		SUSFS_VERSION=$(awk '/^#define SUSFS_VERSION/ {gsub(/"/, "", $3); print $3; exit}' \
			"$KERNEL_DIR/include/linux/susfs.h" 2>/dev/null)
	fi
}

# 把补丁打进工作树,已经打上的跳过
stage_patches() {
	log "🩹 编译期补丁"
	[ -d "$PATCHES_DIR" ] || die "找不到 $PATCHES_DIR"
	need git
	git -C "$KERNEL_DIR" rev-parse --git-dir >/dev/null 2>&1 \
		|| die "不是 git 仓库,补丁没法打"

	local p applied=0 already=0
	for p in "$PATCHES_DIR"/*.patch; do
		[ -f "$p" ] || continue
		if git -C "$KERNEL_DIR" apply --reverse --check "$p" 2>/dev/null; then
			info "⏭️ $(basename "$p"):已经在树里了"
			already=$((already + 1))
			continue
		fi
		git -C "$KERNEL_DIR" apply --check "$p" \
			|| die "$(basename "$p") 打不到这棵树上,需要重新生成补丁"
		git -C "$KERNEL_DIR" apply "$p"
		info "🩹 $(basename "$p"):已应用"
		applied=$((applied + 1))
	done
	info "共应用 $applied 个补丁,$already 个本来就在树里"
}

stage_config() {
	log "⚙️ 配置"
	local f p frags=()
	[ -f "$KERNEL_DIR/arch/$ARCH/configs/$DEFCONFIG" ] \
		|| die "找不到 defconfig:arch/$ARCH/configs/$DEFCONFIG"
	for f in $CONFIG_FRAGMENTS; do
		p="$KERNEL_DIR/arch/$ARCH/configs/$f"
		[ -f "$p" ] || die "找不到配置片段:arch/$ARCH/configs/$f"
		frags+=("$p")
	done
	# 放最后合并,压过厂商片段
	if [ "$DROIDSPACES" = 1 ]; then
		[ -f "$DROIDSPACES_DIR/droidspaces.config" ] \
			|| die "找不到配置片段:$DROIDSPACES_DIR/droidspaces.config"
		frags+=("$DROIDSPACES_DIR/droidspaces.config")
	fi
	if [ "$DOCKER" = 1 ]; then
		[ -f "$DOCKER_CONFIG" ] || die "找不到配置片段:$DOCKER_CONFIG"
		frags+=("$DOCKER_CONFIG")
	fi

	mkdir -p "$OUT_DIR"
	info "defconfig:$DEFCONFIG"
	make "${MAKE_ARGS[@]}" -s "$DEFCONFIG"
	if [ ${#frags[@]} -gt 0 ]; then
		info "配置片段:$CONFIG_FRAGMENTS"
		[ "$DROIDSPACES" = 1 ] && info "         + Droidspaces/droidspaces.config"
		[ "$DOCKER" = 1 ] && info "         + docker/docker.config"
		( cd "$KERNEL_DIR" && ARCH="$ARCH" \
			./scripts/kconfig/merge_config.sh -m -O "$OUT_DIR" \
				"$OUT_DIR/.config" "${frags[@]}" >/dev/null )
		make "${MAKE_ARGS[@]}" -s olddefconfig
		check_fragments_applied "${frags[@]}"
	fi
	info "$OUT_DIR/.config 里共 $(grep -c '=' "$OUT_DIR/.config") 个选项"
}

stage_kernel() {
	log "🔨 编译内核"
	[ -f "$OUT_DIR/.config" ] || die "没有 $OUT_DIR/.config —— 先跑 config 阶段"
	info "make -j$JOBS Image dtbs"
	make "${MAKE_ARGS[@]}" -j"$JOBS" Image dtbs
	[ -f "$OUT_DIR/arch/$ARCH/boot/Image" ] || die "没有生成 Image"
	KERNEL_RELEASE=$(cat "$OUT_DIR/include/config/kernel.release")
	info "🧩 内核版本:$KERNEL_RELEASE"
	ksu_versions
	if [ -n "$KSU_VERSION" ]; then
		info "🔑 KernelSU-Next:$KSU_VERSION($KSU_TAG)"
		[ -n "$SUSFS_VERSION" ] && info "🛡️ SUSFS:$SUSFS_VERSION"
	else
		info "🔑 KernelSU:未启用"
	fi
	info "🖼️ Image:$(du -h "$OUT_DIR/arch/$ARCH/boot/Image" | cut -f1)"
}

stage_package() {
	log "📦 打包(AnyKernel3)"
	need git; need zip; need python3
	local boot="$OUT_DIR/arch/$ARCH/boot" dts="$OUT_DIR/arch/$ARCH/boot/dts/qcom"
	[ -f "$boot/Image" ] || die "没有 Image —— 先跑 kernel 阶段"
	KERNEL_RELEASE=${KERNEL_RELEASE:-$(cat "$OUT_DIR/include/config/kernel.release")}

	if [ -d "$ANYKERNEL_DIR/.git" ]; then
		info "复用已有的 $ANYKERNEL_DIR"
		git -C "$ANYKERNEL_DIR" clean -qxfd
		git -C "$ANYKERNEL_DIR" checkout -q -- .
	else
		rm -rf "$ANYKERNEL_DIR"
		info "⬇️ 克隆 $ANYKERNEL_URL($ANYKERNEL_BRANCH)"
		git clone -q --depth=1 --branch "$ANYKERNEL_BRANCH" \
			"$ANYKERNEL_URL" "$ANYKERNEL_DIR"
	fi

	# 上游的 anykernel.sh 是示例,换成我们的
	install -m 644 "$SCRIPT_DIR/../anykernel/anykernel.sh" "$ANYKERNEL_DIR/anykernel.sh"
	sed -i "s|^kernel\.string=.*|kernel.string=crDroid kernel $KERNEL_RELEASE ($DEVICE)|" \
		"$ANYKERNEL_DIR/anykernel.sh"

	cp -f "$boot/Image" "$ANYKERNEL_DIR/Image"

	# 基础设备树拼成一个 dtb,引导器按 board id 挑
	local d dtbs=()
	for d in $BASE_DTBS; do
		[ -f "$dts/$d" ] || die "缺少基础 dtb:$d"
		dtbs+=("$dts/$d")
	done
	cat "${dtbs[@]}" > "$ANYKERNEL_DIR/dtb"
	info "🌲 dtb:${#dtbs[@]} 个基础设备树,$(du -h "$ANYKERNEL_DIR/dtb" | cut -f1)"

	# dtbo.img 刷进 dtbo 分区
	[ -f "$dts/$DEVICE_DTBO" ] || die "缺少 DT overlay:$DEVICE_DTBO"
	python3 "$SCRIPT_DIR/../tools/mkdtboimg.py" create "$ANYKERNEL_DIR/dtbo.img" \
		--page_size="$DTBO_PAGE_SIZE" "$dts/$DEVICE_DTBO"
	info "🧱 dtbo.img:$(du -h "$ANYKERNEL_DIR/dtbo.img" | cut -f1)"

	local zip=${ZIP_NAME:-crDroid-kernel-$DEVICE-$KERNEL_RELEASE-$(date -u +%Y%m%d-%H%M).zip}
	mkdir -p "$ARTIFACT_DIR"
	rm -f "$ARTIFACT_DIR/$zip"
	( cd "$ANYKERNEL_DIR" && zip -qr9 "$ARTIFACT_DIR/$zip" . -x '.git/*' '*.zip' )
	cp -f "$boot/Image" "$ANYKERNEL_DIR/dtb" "$ANYKERNEL_DIR/dtbo.img" "$ARTIFACT_DIR/"
	cp -f "$OUT_DIR/.config" "$ARTIFACT_DIR/kernel-config"
	info "🎁 刷机包:$ARTIFACT_DIR/$zip($(du -h "$ARTIFACT_DIR/$zip" | cut -f1))"

	# 把文件名回传给工作流:GITHUB_ENV 给后面的步骤,GITHUB_OUTPUT 给本步骤的 outputs
	ksu_versions
	if [ -n "${GITHUB_ENV:-}" ]; then
		printf 'ZIP_NAME=%s\nKERNEL_RELEASE=%s\nKSU_VERSION=%s\nKSU_TAG=%s\nSUSFS_VERSION=%s\n' \
			"$zip" "$KERNEL_RELEASE" "$KSU_VERSION" "$KSU_TAG" "$SUSFS_VERSION" >> "$GITHUB_ENV"
	fi
	if [ -n "${GITHUB_OUTPUT:-}" ]; then
		printf 'zip_name=%s\nkernel_release=%s\nksu_version=%s\nksu_tag=%s\nsusfs_version=%s\n' \
			"$zip" "$KERNEL_RELEASE" "$KSU_VERSION" "$KSU_TAG" "$SUSFS_VERSION" >> "$GITHUB_OUTPUT"
	fi
}

main() {
	local stages=("$@")
	[ ${#stages[@]} -eq 0 ] && stages=(all)
	case ${stages[0]} in all) stages=(toolchain patches config kernel package);; esac

	info "📁 内核源码:$KERNEL_DIR"
	info "📁 输出目录:$OUT_DIR"
	stage_toolchain
	resolve_dtc
	kbuild_args

	local s
	for s in "${stages[@]}"; do
		case $s in
			toolchain) ;;  # 上面已经跑过了
			patches) stage_patches;;
			config)  stage_config;;
			kernel)  stage_kernel;;
			package) stage_package;;
			*) die "未知阶段 '$s'(toolchain|patches|config|kernel|package|all)";;
		esac
	done
	log "🎉 全部完成"
}

main "$@"
