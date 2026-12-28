#!/bin/bash
# 打包 Quota：生成 .app、.dmg、.pkg 与 SHA256SUMS.txt（不安装、不覆盖既有应用）
#
# 可移植用法：
#   SCRATCH_PATH=/tmp/quota-build OUT=/tmp/quota-out bash build.sh
#   bash build.sh   # 未指定时使用系统临时目录，不写入源码树
#
# 所有编译缓存、签名暂存、镜像暂存都在仓库外；通用脚本不含本机私有路径。
set -euo pipefail

VERSION="3.0.0"
BUILD="32"

PROJ="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APPNAME="Quota"
VOLNAME="Quota"

# QUOTA_APP_DIR 可由本机入口指定。通用脚本同时识别常见的应用目录。
safe_path() {
  python3 - "$1" "$2" "$PROJ" "${QUOTA_APP_DIR:-}" <<'PYTHON'
import os, sys, unicodedata
from pathlib import Path

name, raw, source, formal = sys.argv[1:]
def reject(reason):
    sys.exit(f"✗ {name} {reason}")
def key(path):
    return unicodedata.normalize("NFC", str(path)).casefold()
if any(c in raw for c in "\r\n"):
    reject("包含换行符")
path = Path(raw).expanduser().absolute()
# macOS 的 /tmp 和 /var 是系统别名。用户提供的目录及其上级不得是软链接。
for part in (*path.parents, path):
    if part.is_symlink() and str(part) not in ("/tmp", "/var"):
        reject("不能经过软链接")
path = path.resolve()
blocked = {key(Path(source).resolve())}
if formal:
    blocked.add(key(Path(formal).expanduser().resolve()))
for part in (path, *path.parents):
    if key(part) in blocked or part.name.casefold().endswith(".app") or part.name.casefold() in ("app", "applications"):
        reject("不能位于源码、正式应用目录或应用包内")
if path.exists() and not path.is_dir():
    reject("需要目录")
print(path)
PYTHON
}

TMPDIR="$(safe_path TMPDIR "${TMPDIR:-/tmp}")"
export TMPDIR
if [[ -n "${OUT:-}" ]]; then OUT="$(safe_path OUT "$OUT")"; fi
if [[ -n "${SCRATCH_PATH:-}" ]]; then SCRATCH_PATH="$(safe_path SCRATCH_PATH "$SCRATCH_PATH")"; fi
OUT="${OUT:-$(mktemp -d "$TMPDIR/quota-out.XXXXXX")}"
SCRATCH_PATH="${SCRATCH_PATH:-$(mktemp -d "$TMPDIR/quota-scratch.XXXXXX")}"
if [[ "$OUT/" == "$SCRATCH_PATH/"* || "$SCRATCH_PATH/" == "$OUT/"* ]]; then
  echo "✗ OUT 和 SCRATCH_PATH 必须相互独立" >&2
  exit 1
fi
for candidate in "$OUT/$APPNAME.app" "$OUT/$APPNAME-$VERSION.dmg" "$OUT/$APPNAME-$VERSION.pkg" "$OUT/SHA256SUMS.txt"; do
  if [[ -e "$candidate" || -L "$candidate" ]]; then
    echo "✗ 输出目标已存在，请使用新的 OUT 目录：$candidate" >&2
    exit 1
  fi
done
mkdir -p "$OUT" "$SCRATCH_PATH"
WORK="$(mktemp -d "$TMPDIR/quota-stage.XXXXXX")"
STAGE="$WORK/image"
TMPDMG="$WORK/temp.dmg"
MOUNTED_VOL="$WORK/edit"
DMG_VOL="$WORK/verify"
cleanup() {
  local vol
  for vol in "$DMG_VOL" "$MOUNTED_VOL"; do
    if [[ -d "$vol" ]] && python3 -c 'import os,sys; sys.exit(not os.path.ismount(sys.argv[1]))' "$vol"; then
      hdiutil detach "$vol" >/dev/null || { echo "✗ 无法卸载，保留暂存目录 $WORK" >&2; exit 1; }
    fi
  done
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
mkdir -p "$STAGE" "$MOUNTED_VOL" "$DMG_VOL"

cd "$PROJ"
echo "==> 编译 release（scratch=${SCRATCH_PATH}）"
swift build -c release --disable-sandbox --scratch-path "$SCRATCH_PATH"
BIN_DIR="$(swift build -c release --show-bin-path --scratch-path "$SCRATCH_PATH")"
BIN="$BIN_DIR/TokenMonitor"
[[ -x "$BIN" ]] || { echo "✗ 找不到可执行文件 $BIN" >&2; exit 1; }

APP="$STAGE/$APPNAME.app"
echo "==> 组装 App bundle"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/TokenMonitor"
cp "$PROJ/Resources/Info.plist" "$APP/Contents/"
cp "$PROJ/Resources/AppIcon.icns" "$APP/Contents/Resources/"
cp "$PROJ/Resources/icon_1024.png" "$APP/Contents/Resources/"
printf 'APPL????' > "$APP/Contents/PkgInfo"

/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Info.plist"

echo "==> 临时 ad-hoc 签名（非 Apple Developer ID，未公证）"
xattr -cr "$APP" 2>/dev/null || true
codesign --force --sign - "$APP" >/dev/null 2>&1
codesign --verify --strict "$APP" >/dev/null 2>&1 || { echo "✗ 签名校验失败" >&2; exit 1; }

echo "==> 打包 dmg"
ln -s /Applications "$STAGE/Applications"
if ! diskutil image create from --volumeName "$VOLNAME" --format UDRW "$STAGE" "$TMPDMG" >/dev/null 2>&1; then
  hdiutil create -volname "$VOLNAME" -srcfolder "$STAGE" -ov -format UDRW -fs HFS+ "$TMPDMG" >/dev/null
fi
hdiutil attach "$TMPDMG" -readwrite -noverify -nobrowse -noautoopen -mountpoint "$MOUNTED_VOL" >/dev/null
xattr -cr "$MOUNTED_VOL/$APPNAME.app" 2>/dev/null || true
hdiutil detach "$MOUNTED_VOL" >/dev/null 2>&1

DMG="$OUT/$APPNAME-$VERSION.dmg"
PKG="$OUT/$APPNAME-$VERSION.pkg"
hdiutil convert "$TMPDMG" -format UDZO -o "$DMG" >/dev/null
codesign --force --sign - "$DMG" >/dev/null 2>&1 || true
hdiutil verify "$DMG" >/dev/null || { echo "✗ DMG 校验失败" >&2; exit 1; }

echo "==> 打包 pkg"
PKGROOT="$(mktemp -d "$WORK/pkg.XXXXXX")"
mkdir -p "$PKGROOT/Applications"
ditto --norsrc --noextattr "$APP" "$PKGROOT/Applications/$APPNAME.app"
find "$PKGROOT" -name '._*' -delete 2>/dev/null || true
xattr -cr "$PKGROOT/Applications/$APPNAME.app" 2>/dev/null || true
pkgbuild --root "$PKGROOT" --identifier com.hdc.tokenmonitor --version "$VERSION" --install-location / "$PKG" >/dev/null
rm -rf "$PKGROOT"

echo "==> 输出独立 App"
ditto --norsrc --noextattr "$APP" "$OUT/$APPNAME.app"
xattr -cr "$OUT/$APPNAME.app" 2>/dev/null || true

echo "==> 校验三处 APP 与产物"
hdiutil attach "$DMG" -nobrowse -readonly -noautoopen -mountpoint "$DMG_VOL" >/dev/null
codesign --verify --strict "$DMG_VOL/$APPNAME.app" >/dev/null 2>&1 || { echo "✗ DMG 内 App 签名无效" >&2; exit 1; }
hdiutil detach "$DMG_VOL" >/dev/null
xattr -cr "$OUT/$APPNAME.app" 2>/dev/null || true
if codesign --verify --strict "$OUT/$APPNAME.app" >/dev/null 2>&1; then
  echo "    ✓ 输出位置独立 App 严格签名有效"
else
  # 非同步临时目录复核；若仅因同步目录附加 FinderInfo，保留原件并如实报告。
  CLEANCHECK="$(mktemp -d "$WORK/appcheck.XXXXXX")"
  ditto --norsrc --noextattr "$OUT/$APPNAME.app" "$CLEANCHECK/$APPNAME.app"
  codesign --verify --strict "$CLEANCHECK/$APPNAME.app" >/dev/null 2>&1 || { echo "✗ 输出 App 在非同步目录也签名无效" >&2; exit 1; }
  rm -rf "$CLEANCHECK"
  echo "    ! 输出目录 FileProvider 扩展属性影响严格校验，非同步临时副本有效，原件保留"
fi
PKGEXP="$(mktemp -d "$WORK/pkgcheck.XXXXXX")"
pkgutil --expand-full "$PKG" "$PKGEXP/expanded" >/dev/null
PKGAPP="$(find "$PKGEXP/expanded" -type d -name "$APPNAME.app" | head -1)"
xattr -cr "$PKGAPP" 2>/dev/null || true
codesign --verify --strict "$PKGAPP" >/dev/null 2>&1 || { echo "✗ PKG 内 App 签名无效" >&2; exit 1; }
rm -rf "$PKGEXP"
/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$OUT/$APPNAME.app/Contents/Info.plist" | grep -qx "$VERSION"
/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$OUT/$APPNAME.app/Contents/Info.plist" | grep -qx "$BUILD"

( set -C; cd "$OUT" && shasum -a 256 "$APPNAME-$VERSION.dmg" "$APPNAME-$VERSION.pkg" > SHA256SUMS.txt )
echo "==> 完成（$VERSION build ${BUILD}，未安装、未覆盖）"
echo "    OUT：$OUT"
echo "    SCRATCH_PATH：$SCRATCH_PATH"
echo "    App：$OUT/$APPNAME.app"
echo "    DMG：$DMG"
echo "    PKG：$PKG"
