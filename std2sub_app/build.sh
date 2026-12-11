#!/usr/bin/env bash
# 构建 std2sub.app 和 std2sub.dmg
# 依赖：Xcode 命令行工具 (swiftc)、本机已安装的 FSL（$FSLDIR，仅构建时需要）
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
FSLDIR="${FSLDIR:-$HOME/fsl}"
VERSION="${VERSION:-1.5.0}"
TEMPLATES_SRC="${TEMPLATES_SRC:-$FSLDIR/data/standard}"   # 放 MNI152_T1_1mm*.nii.gz 的目录（默认取本机 FSL 自带的）

# 在非 iCloud 同步目录里组装和签名（iCloud 会给文件夹加 Finder 属性，导致签名失效）
BUILD="${BUILD:-${TMPDIR:-/tmp}/std2sub_build}"
DIST="$HERE/dist"
APP="$BUILD/std2sub.app"
ARCH="$(lipo -archs "$FSLDIR/bin/flirt")"

echo "==> FSLDIR=$FSLDIR  架构=$ARCH  版本=$VERSION"
rm -rf "$BUILD" "$DIST/std2sub.app"
mkdir -p "$BUILD/fsl/bin" "$BUILD/fsl/lib" "$DIST"

# ---------- 1. 收集 FSL 可执行文件及其全部动态库 ----------
TOOLS=(flirt fnirt std2imgcoord img2stdcoord)
for t in "${TOOLS[@]}"; do cp "$FSLDIR/bin/$t" "$BUILD/fsl/bin/"; done

# 递归解析 @rpath 依赖（以及被写死为 $FSLDIR/lib 绝对路径的依赖）
collect() {
  otool -L "$1" | tail -n +2 | awk '{print $1}' | while read -r dep; do
    case "$dep" in
      @rpath/*) name="${dep#@rpath/}" ;;
      "$FSLDIR"/lib/*) name="$(basename "$dep")" ;;
      *) continue ;;
    esac
    if [ ! -e "$BUILD/fsl/lib/$name" ] && [ ! -L "$BUILD/fsl/lib/$name" ]; then
      src="$FSLDIR/lib/$name"
      real="$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$src")"
      realname="$(basename "$real")"
      if [ "$realname" != "$name" ]; then
        # 用符号链接表示别名（如 libblas.3.dylib -> libopenblas.0.dylib）；先建链接再递归，避免重复
        ln -s "$realname" "$BUILD/fsl/lib/$name"
        if [ ! -f "$BUILD/fsl/lib/$realname" ]; then
          cp "$real" "$BUILD/fsl/lib/$realname"
          collect "$BUILD/fsl/lib/$realname"
        fi
      else
        cp "$real" "$BUILD/fsl/lib/$name"
        collect "$BUILD/fsl/lib/$name"
      fi
    fi
  done
}
for t in "${TOOLS[@]}"; do collect "$BUILD/fsl/bin/$t"; done

# 重要：FSL 运行时会 dlopen("libblas.dylib") 并调用 openblas_set_num_threads(1)，
# 把 OpenBLAS 限制为单线程。若缺少这个别名，macOS 会退回系统的 Accelerate BLAS，
# 调用失败，OpenBLAS 变成多线程：fnirt 明显变慢，且结果与原装 FSL 不一致（约 0.1 mm）。
for alias in libblas.dylib libcblas.dylib liblapack.dylib; do
  [ -e "$BUILD/fsl/lib/$alias" ] || ln -s libopenblas.0.dylib "$BUILD/fsl/lib/$alias"
done
chmod -R u+w "$BUILD/fsl"

# 把写死的绝对路径改成 @rpath，然后重新做 ad-hoc 签名
for f in "$BUILD"/fsl/lib/*; do
  [ -L "$f" ] || /usr/bin/install_name_tool -id "@rpath/$(basename "$f")" "$f" 2>/dev/null
done
for f in "$BUILD"/fsl/lib/* "$BUILD"/fsl/bin/*; do
  [ -L "$f" ] && continue
  otool -L "$f" | tail -n +2 | awk '{print $1}' | { grep "^$FSLDIR/lib/" || true; } | while read -r dep; do
    /usr/bin/install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$f" 2>/dev/null
  done
done
for f in "$BUILD"/fsl/lib/* "$BUILD"/fsl/bin/*; do
  [ -L "$f" ] || codesign -f -s - "$f" 2>/dev/null
done

# 自检：不能再引用 $FSLDIR 或 Homebrew 路径
if otool -L "$BUILD"/fsl/bin/* "$BUILD"/fsl/lib/* 2>/dev/null | grep -v ':$' \
   | awk '{print $1}' | grep -E "^($FSLDIR|/opt/homebrew|/usr/local)" ; then
  echo "!! 仍有外部依赖，见上" >&2; exit 1
fi
env -i "$BUILD/fsl/bin/flirt" -version >/dev/null
echo "==> FSL 组件已收集：$(du -sh "$BUILD/fsl" | cut -f1)"

# ---------- 1b. 许可证与源码 ----------
# FSL 许可证允许免费再分发，条件之一是附上全部源代码：
# 按实际打包的每个 FSL 组件，从牛津官方 GitLab 下载对应版本的源码（有缓存），并附上其他运行库的许可证
echo "==> 收集 FSL 源码与许可证"
LIC="$BUILD/Licenses and source"
mkdir -p "$LIC"
/usr/bin/python3 "$HERE/tools/bundle_sources.py" "$FSLDIR" "$BUILD/fsl" "$LIC" \
  "${SRC_CACHE:-$HOME/Library/Caches/std2sub-build/fsl-source}"
cp "$FSLDIR/LICENCE.FSL" "$LIC/LICENCE.FSL"
cp "$HERE/../LICENSE" "$LIC/LICENSE (std2sub, MIT).txt"
cp "$HERE/../THIRD_PARTY_NOTICES.md" "$LIC/THIRD_PARTY_NOTICES.md"
GUIDE="$HERE/packaging/Read me first 先看我.txt"

# ---------- 2. 编译界面 ----------
echo "==> 编译 Swift"
swiftc -parse-as-library -O -target "$ARCH-apple-macos12.0" \
  "$HERE/src/main.swift" "$HERE/src/nifti.swift" "$HERE/src/viewer.swift" "$HERE/src/l10n.swift" "$HERE/src/registration.swift" "$HERE/src/region.swift" -o "$BUILD/std2sub"

# ---------- 3. 图标 ----------
if [ ! -f "$BUILD/AppIcon.icns" ] || [ "$HERE/src/make_icon.swift" -nt "$BUILD/AppIcon.icns" ]; then
  swiftc -O "$HERE/src/make_icon.swift" -o "$BUILD/make_icon"
  rm -rf "$BUILD/AppIcon.iconset"; mkdir -p "$BUILD/AppIcon.iconset"
  "$BUILD/make_icon" "$BUILD/AppIcon.iconset"
  iconutil -c icns "$BUILD/AppIcon.iconset" -o "$BUILD/AppIcon.icns"
fi

# ---------- 4. 组装 .app ----------
echo "==> 组装 $APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/templates"
cp "$BUILD/std2sub" "$APP/Contents/MacOS/std2sub"
cp -R "$BUILD/fsl" "$APP/Contents/Resources/fsl"
cp "$TEMPLATES_SRC/MNI152_T1_1mm.nii.gz" "$TEMPLATES_SRC/MNI152_T1_1mm_brain.nii.gz" "$APP/Contents/Resources/templates/"
cp "$FSLDIR/LICENCE.FSL" "$APP/Contents/Resources/LICENCE.FSL"
cp -R "$LIC" "$APP/Contents/Resources/Licenses and source"
mkdir -p "$APP/Contents/Resources/atlases"
# Harvard-Oxford 属于 FSL 数据，不放进 git 仓库：缺少时从本机 FSL 生成
if [ ! -f "$HERE/atlases/ho_cort.nii.gz" ] || [ ! -f "$HERE/atlases/ho_sub.nii.gz" ]; then
  echo "==> 从 \$FSLDIR 生成 Harvard-Oxford atlas"
  FSLDIR="$FSLDIR" "$FSLDIR/bin/python3" "$HERE/tools/prepare_atlases.py" --only ho
fi
cp "$HERE"/atlases/*.nii.gz "$HERE"/atlases/*.txt "$APP/Contents/Resources/atlases/"
cp "$BUILD/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>std2sub</string>
  <key>CFBundleDisplayName</key><string>std2sub</string>
  <key>CFBundleIdentifier</key><string>org.std2sub.app</string>
  <key>CFBundleExecutable</key><string>std2sub</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleDevelopmentRegion</key><string>zh_CN</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>NIfTI image</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>CFBundleTypeExtensions</key><array><string>nii</string><string>gz</string></array>
    </dict>
  </array>
  <key>NSHumanReadableCopyright</key><string>std2sub by Dr.fufuko. Bundled FSL © University of Oxford (non-commercial use only).</string>
</dict>
</plist>
PLIST

# 整体 ad-hoc 签名（Apple Silicon 必须有签名才能运行）
xattr -cr "$APP"
codesign -f --deep -s - "$APP"
codesign --verify --deep --strict "$APP"
echo "==> 签名校验通过"

# ---------- 5. 打 DMG ----------
echo "==> 生成 DMG"
STAGE="$BUILD/dmg"
rm -rf "$STAGE"; mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp "$GUIDE" "$STAGE/"
cp "$HERE/README.md" "$STAGE/使用说明 README.md"
cp -R "$LIC" "$STAGE/"
DMG="$DIST/std2sub-$VERSION-macOS-$ARCH.dmg"
rm -f "$DMG"
hdiutil create -quiet -volname "std2sub $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

# ---------- 6. 打 zip（解压后直接双击运行，内容与 DMG 相同）----------
echo "==> 生成 zip"
ZSTAGE="$BUILD/zip/std2sub-$VERSION"
rm -rf "$BUILD/zip"; mkdir -p "$ZSTAGE"
cp -R "$APP" "$ZSTAGE/"
cp "$GUIDE" "$ZSTAGE/"
cp "$HERE/README.md" "$ZSTAGE/使用说明 README.md"
cp -R "$LIC" "$ZSTAGE/"
ZIP="$DIST/std2sub-$VERSION-macOS-$ARCH.zip"
rm -f "$ZIP"
(cd "$BUILD/zip" && ditto -c -k --norsrc --noextattr --noacl --keepParent "std2sub-$VERSION" "$ZIP")

ditto "$APP" "$DIST/std2sub.app"
echo "==> 完成"
du -sh "$DIST/std2sub.app" "$DMG" "$ZIP"
