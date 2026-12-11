#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="ChatTrans"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> [1/4] Building release binary..."
cd "$ROOT_DIR"

if [[ "${BUILD_UNIVERSAL:-0}" == "1" ]]; then
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/${APP_NAME}-universal.XXXXXX")"
    trap 'rm -rf "$TMP_DIR"' EXIT

    echo "    -> Building arm64 slice..."
    # shellcheck disable=SC2086
    swift build -c release --arch arm64 ${SWIFT_EXTRA_ARGS:-}
    # shellcheck disable=SC2086
    ARM64_SRC="$(swift build -c release --arch arm64 ${SWIFT_EXTRA_ARGS:-} --show-bin-path)/$APP_NAME"
    if [[ ! -f "$ARM64_SRC" ]]; then
        echo "Error: arm64 binary not found at $ARM64_SRC" >&2
        exit 1
    fi
    cp "$ARM64_SRC" "$TMP_DIR/$APP_NAME-arm64"

    echo "    -> Building x86_64 slice..."
    # shellcheck disable=SC2086
    swift build -c release --arch x86_64 ${SWIFT_EXTRA_ARGS:-}
    # shellcheck disable=SC2086
    X86_SRC="$(swift build -c release --arch x86_64 ${SWIFT_EXTRA_ARGS:-} --show-bin-path)/$APP_NAME"
    if [[ ! -f "$X86_SRC" ]]; then
        echo "Error: x86_64 binary not found at $X86_SRC" >&2
        exit 1
    fi
    cp "$X86_SRC" "$TMP_DIR/$APP_NAME-x86_64"

    echo "    -> Merging arm64 + x86_64 with lipo..."
    lipo -create "$TMP_DIR/$APP_NAME-arm64" "$TMP_DIR/$APP_NAME-x86_64" -output "$TMP_DIR/$APP_NAME"
    BIN_PATH="$TMP_DIR/$APP_NAME"
else
    # shellcheck disable=SC2086
    swift build -c release ${SWIFT_EXTRA_ARGS:-}
    # shellcheck disable=SC2086
    BIN_DIR="$(swift build -c release ${SWIFT_EXTRA_ARGS:-} --show-bin-path)"
    BIN_PATH="$BIN_DIR/$APP_NAME"
fi

if [[ ! -f "$BIN_PATH" ]]; then
    echo "Error: compiled binary not found at $BIN_PATH" >&2
    exit 1
fi

echo "==> [2/4] Assembling $APP_NAME.app bundle..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"

if [[ -n "${APP_VERSION:-}" ]]; then
    CLEAN_VERSION="${APP_VERSION#v}"
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $CLEAN_VERSION" "$CONTENTS_DIR/Info.plist"
fi
if [[ -n "${APP_BUILD:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_BUILD" "$CONTENTS_DIR/Info.plist"
fi

echo "==> [3/4] Generating AppIcon.icns..."
swift - "$RESOURCES_DIR/AppIcon.icns" <<'EOF'
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

let outputPath = CommandLine.arguments[1]
let entries: [(String, Int)] = [
    ("icp4", 16),
    ("ic11", 32),
    ("icp5", 32),
    ("ic12", 64),
    ("ic07", 128),
    ("ic13", 256),
    ("ic08", 256),
    ("ic14", 512),
    ("ic09", 512),
    ("ic10", 1024)
]

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
var body = Data()

func appendUInt32BE(_ value: UInt32, to data: inout Data) {
    var big = value.bigEndian
    withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
}

for (chunkType, px) in entries {
    let s = CGFloat(px)
    guard let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { continue }

    let inset = s * 0.06
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = s * 0.22
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()

    let colors = [
        CGColor(colorSpace: colorSpace, components: [0.14, 0.50, 0.98, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.07, 0.26, 0.78, 1.0])!
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: 0, y: s),
            end: CGPoint(x: s, y: 0),
            options: []
        )
    }
    ctx.restoreGState()

    let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, s * 0.50, nil)
    let white = CGColor(colorSpace: colorSpace, components: [1, 1, 1, 1])!
    let attrs: [CFString: Any] = [
        kCTFontAttributeName: font,
        kCTForegroundColorAttributeName: white
    ]
    let attrStr = CFAttributedStringCreate(nil, "译" as CFString, attrs as CFDictionary)!
    let line = CTLineCreateWithAttributedString(attrStr)
    let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    ctx.textPosition = CGPoint(
        x: (s - bounds.width) / 2 - bounds.origin.x,
        y: (s - bounds.height) / 2 - bounds.origin.y
    )
    CTLineDraw(line, ctx)

    guard let cgImage = ctx.makeImage() else { continue }
    let pngData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(pngData as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
        continue
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest) else { continue }

    let bytes = pngData as Data
    body.append(contentsOf: chunkType.utf8)
    appendUInt32BE(UInt32(8 + bytes.count), to: &body)
    body.append(bytes)
}

var icns = Data("icns".utf8)
appendUInt32BE(UInt32(8 + body.count), to: &icns)
icns.append(body)
try icns.write(to: URL(fileURLWithPath: outputPath))
EOF

SIGN_IDENTITY="${SIGN_IDENTITY:--}"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    echo "==> [4/4] Ad-hoc code signing..."
    codesign --force --deep --sign - "$APP_BUNDLE"
else
    echo "==> [4/4] Code signing with Developer ID ($SIGN_IDENTITY)..."
    codesign --force --deep --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
fi

echo ""
echo "✅ Built successfully: $APP_BUNDLE"
echo "Run with: open \"$APP_BUNDLE\""
echo "Or install to Applications: cp -R \"$APP_BUNDLE\" /Applications/"
