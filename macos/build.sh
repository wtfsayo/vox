#!/bin/bash
set -euo pipefail
profile=${VOX_PROVISIONING_PROFILE:-}
if [[ -n "$profile" && "$profile" != /* ]]; then
  profile="$PWD/$profile"
fi
cd "$(dirname "$0")"

mkdir -p .build
stage=$(mktemp -d .build/package.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/Vox.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

# Any signing setting opts in. Never silently fall back to ad hoc signing.
if [[ -n "${VOX_ICLOUD_ENVIRONMENT+x}${VOX_SIGNING_IDENTITY+x}${VOX_PROVISIONING_PROFILE+x}" ]]; then
  case "${VOX_ICLOUD_ENVIRONMENT:-}" in
    Development|Production) ;;
    *) echo 'Set VOX_ICLOUD_ENVIRONMENT to Development or Production' >&2; exit 1 ;;
  esac
  if [[ ! "${VOX_SIGNING_IDENTITY:-}" =~ ^[0-9a-fA-F]{40}$ ]]; then
    echo 'Set VOX_SIGNING_IDENTITY to the signing certificate SHA-1 fingerprint' >&2
    exit 1
  fi
  if [[ ! -f "$profile" || ! -r "$profile" ]]; then
    echo 'Set VOX_PROVISIONING_PROFILE to a readable macOS provisioning profile' >&2
    exit 1
  fi
  embedded="$app/Contents/embedded.provisionprofile"
  install -m 644 "$profile" "$embedded"
  xcrun swift CloudSigning.swift "$embedded" "$VOX_SIGNING_IDENTITY" \
    "$VOX_ICLOUD_ENVIRONMENT" "$stage/entitlements.plist"
fi

# Swift Build can stamp the deployment target as the SDK, opting out of modern AppKit.
minimum=$(plutil -extract LSMinimumSystemVersion raw Info.plist)
sdk=$(xcrun --sdk macosx --show-sdk-version)
xcrun swift build -c release -j "${SWIFT_JOBS:-4}" --product Vox \
  -Xlinker -platform_version -Xlinker macos -Xlinker "$minimum" -Xlinker "$sdk"
bin=$(xcrun swift build -c release --show-bin-path)
linked=$(xcrun vtool -show-build "$bin/Vox" | awk '$1 == "sdk" { print $2 }')
if [[ "$linked" != "$sdk" ]]; then
  printf 'Vox linked against SDK %s, expected %s\n' "$linked" "$sdk" >&2
  exit 1
fi
install -m 755 "$bin/Vox" "$app/Contents/MacOS/Vox"
install -m 644 Info.plist "$app/Contents/Info.plist"
if [[ ${sdk%%.*} -ge 26 ]] && xcrun --find actool >/dev/null 2>&1; then
  xcrun actool Vox.icon --compile "$app/Contents/Resources" \
    --platform macosx --minimum-deployment-target "$minimum" --app-icon Vox \
    --output-partial-info-plist "$stage/icons.plist" --output-format human-readable-text
  /usr/libexec/PlistBuddy -c "Merge $stage/icons.plist" "$app/Contents/Info.plist"
else
  # Command Line Tools don't ship actool. Use its last compiled Mac icon.
  install -m 644 Vox.icns "$app/Contents/Resources/Vox.icns"
  plutil -insert CFBundleIconFile -string Vox.icns "$app/Contents/Info.plist"
fi
if [[ -n "$profile" ]]; then
  /usr/bin/codesign --force --sign "$VOX_SIGNING_IDENTITY" --options runtime \
    --entitlements "$stage/entitlements.plist" "$app"
  /usr/bin/codesign --verify --strict "$app"
else
  /usr/bin/codesign --force --sign - "$app"
fi
rm -rf .build/Vox.app
mv "$app" .build/Vox.app
printf 'Built %s/.build/Vox.app\n' "$PWD"
