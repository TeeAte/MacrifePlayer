#!/bin/zsh
set -euo pipefail

project_dir=${0:A:h}
log_dir="$project_dir/build/DMG"
model_archive="$project_dir/Resources/models.dat"

if [[ ! -s "$model_archive" ]]; then
    print -u2 -- "缺少模型文件：$model_archive"
    exit 1
fi

/bin/mkdir -p "$log_dir"
work_dir=$(/usr/bin/mktemp -d "$log_dir/.package.XXXXXX")
build_id="$(/bin/date +%Y%m%d-%H%M%S)-${work_dir##*.}"
build_log="$log_dir/$build_id.log"

cleanup() {
    local result=$?
    /bin/rm -rf -- "$work_dir"
    if (( result != 0 )); then
        print -u2 -- "打包失败。构建日志：$build_log"
    fi
}
trap cleanup EXIT

source_dir="$work_dir/source"
derived_data="$work_dir/DerivedData"
staging_dir="$work_dir/image"
app_name="Macrife Player.app"
staged_app="$staging_dir/$app_name"
/bin/mkdir -p "$source_dir" "$staging_dir"

# Xcode 的构建阶段会把 App 复制回工程目录，使用临时源码副本以保护根目录的 App。
print -- "正在构建 Macrife Player（Release）…"
for entry in MacrifePlayer.xcodeproj MacrifePlayer Playback Resources FFmpegShim Frameworks ThirdParty; do
    /usr/bin/ditto "$project_dir/$entry" "$source_dir/$entry"
done
if ! /usr/bin/xcodebuild -project "$source_dir/MacrifePlayer.xcodeproj" -scheme MacrifePlayer \
    -configuration Release -destination 'generic/platform=macOS' -derivedDataPath "$derived_data" \
    CODE_SIGN_IDENTITY=- build >"$build_log" 2>&1; then
    /usr/bin/tail -n 25 "$build_log" >&2
    exit 1
fi

print -- "正在嵌入模型并校验应用签名…"
/usr/bin/ditto "$derived_data/Build/Products/Release/$app_name" "$staged_app"
/bin/cp -L "$model_archive" "$staged_app/Contents/Resources/models.dat"
/usr/bin/codesign --force --sign - "$staged_app"
/usr/bin/codesign --verify --deep --strict "$staged_app"
/bin/ln -s /Applications "$staging_dir/Applications"

version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$staged_app/Contents/Info.plist")
image_name="Macrife-Player-$version-$build_id.dmg"

print -- "正在生成并校验 DMG…"
/usr/bin/hdiutil create -volname "Macrife Player" -format UDZO -fs HFS+ \
    -srcfolder "$staging_dir" "$work_dir/$image_name"
/usr/bin/hdiutil verify "$work_dir/$image_name"
/bin/mv "$work_dir/$image_name" "$project_dir/$image_name"

print -- "打包完成：$project_dir/$image_name"
