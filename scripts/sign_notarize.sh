#!/bin/bash
# Ký Developer ID + notarize "AI Video Studio.app" để Gatekeeper cho mở không cảnh báo (macOS).
# usage: bash scripts/sign_notarize.sh [--identity "Developer ID Application: …"] [--profile AVS_NOTARY]
#                                     [--out dist] [--no-notarize] [--no-dmg]
#   --identity   chứng chỉ ký (mặc định: Developer ID Application đầu tiên trong keychain)
#   --profile    hồ sơ notarytool đã lưu bằng:
#                  xcrun notarytool store-credentials AVS_NOTARY --apple-id <email> --team-id <TEAMID>
#                (mặc định AVS_NOTARY; hoặc đặt biến môi trường AVS_NOTARY_PROFILE)
#   --out        thư mục xuất app/zip/dmg (mặc định dist/ trong repo)
#   --no-notarize  chỉ ký, không gửi Apple
#   --no-dmg       không đóng gói .dmg
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "$HERE/.." && pwd)"
IDENTITY=""; PROFILE="${AVS_NOTARY_PROFILE:-AVS_NOTARY}"; OUT="$REPO/dist"; NOTARIZE=1; DMG=1
while [ $# -gt 0 ]; do case "$1" in
  --identity) IDENTITY="$2"; shift 2;; --profile) PROFILE="$2"; shift 2;; --out) OUT="$2"; shift 2;;
  --no-notarize) NOTARIZE=0; shift;; --no-dmg) DMG=0; shift;;
  -h|--help) sed -n 2,11p "$0"; exit 0;; *) echo "không hiểu tham số: $1" >&2; exit 1;; esac; done

say() { printf '\033[1;35m▸\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(uname)" = Darwin ] || die "Chỉ chạy trên macOS"
if [ -z "$IDENTITY" ]; then
  IDENTITY="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)"
fi
[ -n "$IDENTITY" ] || die "Không thấy chứng chỉ 'Developer ID Application' trong keychain"
TEAM="$(printf '%s' "$IDENTITY" | sed -n 's/.*(\([A-Z0-9]*\))$/\1/p')"
say "Chứng chỉ: $IDENTITY"

if [ "$NOTARIZE" = 1 ] && ! xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1; then
  die "Chưa có hồ sơ notarytool '$PROFILE'. Chạy một lần (cần app-specific password từ appleid.apple.com):
  xcrun notarytool store-credentials $PROFILE --apple-id <email Apple ID> --team-id ${TEAM:-<TEAMID>}
Hoặc thêm --no-notarize để chỉ ký."
fi

# 1) Dựng app sạch vào thư mục xuất (không ghim đường dẫn máy build; launcher dùng ~/.claude/skills/ai-video-studio)
mkdir -p "$OUT"; APP="$OUT/AI Video Studio.app"
say "Dựng app → $APP"
bash "$HERE/make_app.sh" --dest "$OUT" >/dev/null
rm -f "$APP/Contents/Resources/avs_skill" # đường dẫn máy build không có ý nghĩa trên máy người dùng
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
BUILD="$(git -C "$REPO" rev-list --count HEAD 2>/dev/null || echo 1)"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Info.plist" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $BUILD" "$APP/Contents/Info.plist"
xattr -cr "$APP"

# 2) Ký: hardened runtime + timestamp. Applet AppleScript cần quyền gửi Apple Events (display dialog, open).
ENT="$(mktemp -t avs-ent).plist"; trap 'rm -f "$ENT"' EXIT
cat > "$ENT" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.automation.apple-events</key><true/>
</dict></plist>
EOF
say "Ký app (hardened runtime, timestamp)"
# ký từ trong ra ngoài: script trong MacOS trước, rồi cả bundle
codesign --force --timestamp --options runtime -s "$IDENTITY" "$APP/Contents/MacOS/avs-launch.sh"
codesign --force --timestamp --options runtime --entitlements "$ENT" -s "$IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

ZIP="$OUT/AI-Video-Studio-$VERSION.zip"
rm -f "$ZIP"; ditto -c -k --keepParent "$APP" "$ZIP"

# 3) Notarize + staple
if [ "$NOTARIZE" = 1 ]; then
  say "Gửi Apple notarize (thường 1–10 phút)…"
  LOGJ="$OUT/notary-$VERSION.json"
  xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait --output-format json | tee "$LOGJ"
  if ! grep -q '"status" *: *"Accepted"' "$LOGJ"; then
    ID="$(sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p' "$LOGJ" | head -1)"
    [ -n "$ID" ] && xcrun notarytool log "$ID" --keychain-profile "$PROFILE" || true
    die "Apple từ chối notarize — xem log ở trên"
  fi
  xcrun stapler staple "$APP"
  rm -f "$ZIP"; ditto -c -k --keepParent "$APP" "$ZIP" # zip lại bản đã staple
  spctl -a -vvv -t exec "$APP"
fi

# 4) DMG (ký + notarize luôn để tải về mở không cảnh báo)
if [ "$DMG" = 1 ]; then
  DMGF="$OUT/AI-Video-Studio-$VERSION.dmg"; STAGE="$(mktemp -d)"
  cp -R "$APP" "$STAGE/"; ln -s /Applications "$STAGE/Applications"
  rm -f "$DMGF"; hdiutil create -quiet -volname "AI Video Studio" -srcfolder "$STAGE" -ov -format UDZO "$DMGF"; rm -rf "$STAGE"
  codesign --force --timestamp -s "$IDENTITY" "$DMGF"
  if [ "$NOTARIZE" = 1 ]; then
    say "Notarize DMG…"
    xcrun notarytool submit "$DMGF" --keychain-profile "$PROFILE" --wait
    xcrun stapler staple "$DMGF"
    spctl -a -vvv -t open --context context:primary-signature "$DMGF"
  fi
fi

say "Xong:"; ls -1 "$OUT"
