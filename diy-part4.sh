#!/bin/bash
# diy-part4.sh —— 编译期预装 Gately + luci-app-gately（https://github.com/wangwanjie/gately）
#
# 背景：Gately 是 Apache-2.0 开源的一体化网络网关（DDNS / Web 反代 / 自动 ACME SSL / Docker 管理），
#       官方在 GitHub Releases 同时提供静态链接的 OpenWrt 安装包（.ipk / .apk）与 luci-app-gately。
#       本脚本在编译期下载官方 .ipk（标准 tar.gz + data.tar.gz），校验 SHA256 后解包到
#       openwrt/files/ 覆盖层，做到刷机后开箱即用，且不依赖 OpenWrt buildroot 的 Go 版本。
#
# 时机：在 feeds install 之后、make defconfig 之前调用（与 diy-part3.sh 一致）。
#
# 写入内容（与官方 apk/ipk 安装结果逐项一致）：
#   /usr/bin/gately                                   静态二进制
#   /etc/init.d/gately                                procd 服务脚本
#   /etc/config/gately                                UCI 配置（LuCI 依赖）
#   /lib/upgrade/keep.d/gately                        sysupgrade 保留 /etc/gately/
#   /usr/libexec/rpcd/luci.gately                     LuCI rpcd 脚本
#   /usr/share/luci/menu.d/luci-app-gately.json       LuCI 菜单
#   /usr/share/rpcd/acl.d/luci-app-gately.json        LuCI ACL
#   /www/luci-static/resources/view/gately/main.js    LuCI 视图
#   /usr/lib/lua/luci/i18n/gately.*.lmo               LuCI 多语言包
#   /etc/uci-defaults/98-gately-enable                首启启用开机自启

set -e

GT_PIN="${GATELY_VERSION:-latest}"
GT_ARCH="${GATELY_ARCH:-amd64}"
GT_MIRRORS="${GATELY_MIRRORS:-${OPENBOX_MIRRORS:-https://gh-proxy.com/}}"
GT_REPO="wangwanjie/gately"

TOPDIR="$(pwd)"
OVERLAY="$TOPDIR/files"
WORK="$(mktemp -d /tmp/gately.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

# ---------- 0. 版本解析（支持 latest 自动解析 + 次新版本降级候选） ----------
_resolve_latest() {
	local t
	t=$(curl -sSL -o /dev/null -m 25 -w '%{url_effective}' \
		"https://github.com/$GT_REPO/releases/latest" 2>/dev/null \
		| sed -n 's#.*/releases/tag/##p' | head -n1)
	if [ -z "$t" ]; then
		for _m in $GT_MIRRORS; do
			t=$(curl -sSL -o /dev/null -m 25 -w '%{url_effective}' \
				"${_m}https://github.com/$GT_REPO/releases/latest" 2>/dev/null \
				| sed -n 's#.*/releases/tag/##p' | head -n1)
			[ -n "$t" ] && break
		done
	fi
	printf '%s' "$t"
}

_resolve_tags_sorted() {
	git ls-remote --tags --refs "https://github.com/$GT_REPO.git" 2>/dev/null \
		| sed 's#.*refs/tags/##' | grep -E '^v[0-9]+(\.[0-9]+)+$' | sort -V
}

GT_CANDIDATES=""
if [ "$GT_PIN" = "latest" ] || [ "$GT_PIN" = "LATEST" ] || [ -z "$GT_PIN" ]; then
	_latest="$(_resolve_latest)"
	_prev=""
	if [ -n "$_latest" ]; then
		GT_CANDIDATES="$_latest"
		_prev="$(_resolve_tags_sorted | tail -n2 | head -n1)"
		if [ -n "$_prev" ] && [ "$_prev" != "$_latest" ]; then
			GT_CANDIDATES="$GT_CANDIDATES $_prev"
		fi
		echo "  Gately 上游最新版本：${_latest}${_prev:+（降级候选 ${_prev}）}"
	else
		echo "  [warn] /releases/latest 解析失败，改用 git tag 枚举"
		GT_CANDIDATES="$(_resolve_tags_sorted | tail -n1)"
	fi
else
	GT_CANDIDATES="$GT_PIN"
fi

[ -n "$GT_CANDIDATES" ] || { echo "::error::无法确定 Gately 版本"; exit 1; }

echo "===== 预装 Gately（候选：${GT_CANDIDATES}）(${GT_ARCH}) ====="

# ---------- 1. 下载辅助函数（直连优先，失败依次走镜像） ----------
_download_file() {
	local url="$1" dest="$2"
	local _prefixes=" $GT_MIRRORS"
	local _p _full
	for _p in "" $GT_MIRRORS; do
		_full="${_p}${url}"
		if curl -fsSL --retry 2 --connect-timeout 15 -m 120 -o "$dest" "$_full" 2>/dev/null; then
			return 0
		fi
	done
	return 1
}

GT_VERSION=""
for _ver in $GT_CANDIDATES; do
	_base="https://github.com/$GT_REPO/releases/download/${_ver}"
	_pkg_bin="gately_${_ver}_openwrt_${GT_ARCH}.ipk"
	_pkg_luci="luci-app-gately_${_ver}_openwrt_all.ipk"

	echo "--- 尝试下载 ${_ver} ---"
	if _download_file "${_base}/checksums.txt" "$WORK/checksums.txt" \
		&& _download_file "${_base}/${_pkg_bin}" "$WORK/${_pkg_bin}" \
		&& _download_file "${_base}/${_pkg_luci}" "$WORK/${_pkg_luci}"; then
		GT_VERSION="$_ver"
		break
	fi
	echo "  [warn] ${_ver} 下载失败，尝试下一个候选"
	rm -f "$WORK/checksums.txt" "$WORK/${_pkg_bin}" "$WORK/${_pkg_luci}"
done

[ -n "$GT_VERSION" ] || { echo "::error::Gately 下载失败（所有候选与镜像均失败）"; exit 1; }

PKG_BIN="gately_${GT_VERSION}_openwrt_${GT_ARCH}.ipk"
PKG_LUCI="luci-app-gately_${GT_VERSION}_openwrt_all.ipk"

# ---------- 2. SHA256 校验 ----------
echo "--- 校验 SHA256 (${GT_VERSION}) ---"
(
	cd "$WORK"
	grep -E "  (${PKG_BIN}|${PKG_LUCI})$" checksums.txt > verify.sha256
	[ "$(wc -l < verify.sha256)" -eq 2 ] || { echo "::error::checksums.txt 缺少预期条目"; exit 1; }
	sha256sum -c verify.sha256
)

# ---------- 3. 解包 ipk（data.tar.gz）落入 files/ 覆盖层 ----------
mkdir -p "$OVERLAY"
echo "--- 解包 ${PKG_BIN} 与 ${PKG_LUCI} 到 $OVERLAY ---"
tar -xzf "$WORK/$PKG_BIN" -O ./data.tar.gz | tar -xz -C "$OVERLAY"
tar -xzf "$WORK/$PKG_LUCI" -O ./data.tar.gz | tar -xz -C "$OVERLAY"

# 权限兜底
chmod 0755 "$OVERLAY/usr/bin/gately" "$OVERLAY/etc/init.d/gately" "$OVERLAY/usr/libexec/rpcd/luci.gately"
chmod 0644 "$OVERLAY/lib/upgrade/keep.d/gately" \
	"$OVERLAY/usr/share/luci/menu.d/luci-app-gately.json" \
	"$OVERLAY/usr/share/rpcd/acl.d/luci-app-gately.json" \
	"$OVERLAY/www/luci-static/resources/view/gately/main.js"

# ---------- 4. UCI 配置与首启自启（等价官方 postinst） ----------
mkdir -p "$OVERLAY/etc/config" "$OVERLAY/etc/uci-defaults"
if [ ! -f "$OVERLAY/etc/config/gately" ]; then
	printf "\nconfig gately 'main'\n" > "$OVERLAY/etc/config/gately"
	chmod 0644 "$OVERLAY/etc/config/gately"
fi

cat > "$OVERLAY/etc/uci-defaults/98-gately-enable" <<'EOF'
#!/bin/sh
# Gately 首启自启（等价官方 postinst 的 enable）
[ -x /etc/init.d/gately ] && /etc/init.d/gately enable
exit 0
EOF
chmod 0755 "$OVERLAY/etc/uci-defaults/98-gately-enable"

# 写入 GITHUB_ENV，供 release.txt 留痕
if [ -n "${GITHUB_ENV:-}" ]; then
	echo "GATELY_VERSION_RESOLVED=${GT_VERSION}" >> "$GITHUB_ENV"
fi

# ---------- 5. 自检 ----------
echo "--- Gately 预装结果 (${GT_VERSION}) ---"
for _p in \
	usr/bin/gately \
	etc/init.d/gately \
	etc/config/gately \
	lib/upgrade/keep.d/gately \
	usr/libexec/rpcd/luci.gately \
	usr/share/luci/menu.d/luci-app-gately.json \
	usr/share/rpcd/acl.d/luci-app-gately.json \
	www/luci-static/resources/view/gately/main.js \
	usr/lib/lua/luci/i18n/gately.zh-cn.lmo \
	etc/uci-defaults/98-gately-enable
do
	if [ -e "$OVERLAY/$_p" ]; then
		echo "  OK   $_p"
	else
		echo "  MISS $_p"
		exit 1
	fi
done

du -sh "$OVERLAY/usr/bin/gately" 2>/dev/null || true
echo "===== Gately ${GT_VERSION} 预装完成 ====="
