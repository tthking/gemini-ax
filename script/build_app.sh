#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

signing_name="Gemini AX Local Signing"
signing_identity="$(/usr/bin/security find-identity -p codesigning | awk -F '"' -v name="$signing_name" '
    $2 == name && $3 ~ /^[[:space:]]*(\(CSSMERR_TP_NOT_TRUSTED\))?[[:space:]]*$/ {
        split($1, fields, /[[:space:]]+/)
        for (i in fields) {
            if (length(fields[i]) == 40 && fields[i] ~ /^[0-9A-Fa-f]+$/ && !seen[fields[i]]++) print fields[i]
        }
    }
')"
if [[ ! "$signing_identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    printf '需要钥匙串中唯一的本机签名身份「%s」，现有应用未更新。\n' "$signing_name" >&2
    exit 78
fi

mkdir -p .build dist
staging="$(mktemp -d "$PWD/.build/app.XXXXXXXX")"
trap 'rm -r -- "$staging"' EXIT
bundle="$staging/Gemini AX.app"
destination="$PWD/dist/Gemini AX.app"
bundle_id="local.geminiax.approval-helper"
iconset="$staging/GeminiAX.iconset"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$iconset"

for size in 16 32 128 256 512; do
    retina_size=$((size * 2))
    /usr/bin/sips -z "$size" "$size" Resources/GeminiAXIcon.png \
        --out "$iconset/icon_${size}x${size}.png" >/dev/null
    /usr/bin/sips -z "$retina_size" "$retina_size" Resources/GeminiAXIcon.png \
        --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns -o "$bundle/Contents/Resources/GeminiAX.icns" "$iconset"

xcrun swiftc -O -module-cache-path .build/module-cache \
    main.swift GeminiAX.swift GeminiMenu.swift JevReview.swift ApprovalRules.swift LocalScriptRunner.swift -o "$bundle/Contents/MacOS/GeminiAX"
cat > "$bundle/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDisplayName</key><string>Gemini AX</string>
    <key>CFBundleExecutable</key><string>GeminiAX</string>
    <key>CFBundleIconFile</key><string>GeminiAX.icns</string>
    <key>CFBundleIdentifier</key><string>local.geminiax.approval-helper</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>Gemini AX</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.2.14</string>
    <key>CFBundleVersion</key><string>18</string>
    <key>LSUIElement</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

/usr/bin/plutil -lint "$bundle/Contents/Info.plist"
requirement="identifier \"$bundle_id\" and certificate leaf = H\"$signing_identity\""
/usr/bin/codesign --force --timestamp=none --sign "$signing_identity" \
    --requirements "=designated => $requirement" "$bundle"
/usr/bin/codesign --verify --strict -R "=$requirement" "$bundle"
if [[ -d "$destination" ]]; then
    old_signature="$(/usr/bin/codesign --display --verbose=2 -r- "$destination" 2>&1)"
    if [[ "$old_signature" != *"Signature=adhoc"* ]]; then
        old_requirement="$(printf '%s\n' "$old_signature" | sed -n 's/^designated => //p')"
        if [[ -z "$old_requirement" ]] ||
            ! /usr/bin/codesign --verify --strict -R "=$old_requirement" "$bundle"; then
            printf '新版本与已安装版本的签名身份不兼容，现有应用未更新。\n' >&2
            exit 78
        fi
        /usr/bin/codesign --verify --strict -R "=$requirement" "$destination"
    fi
fi
"$bundle/Contents/MacOS/GeminiAX" --check

installed="/Applications/Gemini AX.app"
if [[ -e "$destination" ]]; then
    /bin/mv "$destination" "$staging/previous.app"
fi
if ! /bin/mv "$bundle" "$destination"; then
    if [[ -e "$staging/previous.app" ]]; then
        /bin/mv "$staging/previous.app" "$destination"
    fi
    exit 1
fi

if [[ "${1:-}" == "--launch" ]]; then
    /usr/bin/pkill -x GeminiAX 2>/dev/null || true
    /bin/sleep 0.3
fi

/bin/rm -rf "$installed"
/usr/bin/ditto "$destination" "$installed"

printf '%s\n%s\n' "$destination" "$installed"
if [[ "${1:-}" == "--launch" ]]; then
    /usr/bin/open -g "$installed"
fi
