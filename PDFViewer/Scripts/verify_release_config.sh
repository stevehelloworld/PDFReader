#!/bin/bash
# Verify Release config (Run Script build phase of the PDFViewer app target).
#
# Release builds must never silently fall back to a demo/mock/test configuration.
# This script inspects the *built* app (Info.plist + bundle contents) and fails the
# build with "error:" lines when a required item is missing or a QA/test-only hook leaked in.
# Debug (and any non-Release) builds skip it. Works for iOS, iOS Simulator and macOS.
set -u

if [ "${CONFIGURATION:-}" != "Release" ]; then
  echo "Verify Release config: skipped (CONFIGURATION=${CONFIGURATION:-unset})"
  exit 0
fi

PLIST="${TARGET_BUILD_DIR}/${INFOPLIST_PATH}"
WRAPPER="${TARGET_BUILD_DIR}/${WRAPPER_NAME}"
PB=/usr/libexec/PlistBuddy
EXPECTED_BUNDLE_ID="steveyeh.PDFViewer"
fail=0
err() { echo "error: [Verify Release config] $*"; fail=1; }

if [ ! -f "$PLIST" ]; then
  err "built Info.plist not found at $PLIST"
  exit 1
fi

read_key() { "$PB" -c "Print :$1" "$PLIST" 2>/dev/null; }

# 1. Required, non-empty scalar keys.
for key in CFBundleIdentifier CFBundleDisplayName CFBundleShortVersionString CFBundleVersion; do
  val="$(read_key "$key")"
  if [ -z "${val//[[:space:]]/}" ]; then err "Info.plist key $key is missing or empty"; fi
done

# 2. Version formats (App Store: dotted integers).
short="$(read_key CFBundleShortVersionString)"
build="$(read_key CFBundleVersion)"
if [ -n "$short" ] && ! [[ "$short" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then err "CFBundleShortVersionString '$short' is not a dotted-integer version"; fi
if [ -n "$build" ] && ! [[ "$build" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then err "CFBundleVersion '$build' is not a dotted-integer build number"; fi

# 3. Bundle identifier must be the shipping one.
bid="$(read_key CFBundleIdentifier)"
if [ -n "$bid" ] && [ "$bid" != "$EXPECTED_BUNDLE_ID" ]; then err "CFBundleIdentifier is '$bid', expected '$EXPECTED_BUNDLE_ID'"; fi

# 4. PDF document type registration (the app opens PDFs from Files / Open In).
if ! "$PB" -c "Print :CFBundleDocumentTypes" "$PLIST" 2>/dev/null | grep -q "com.adobe.pdf"; then
  err "Info.plist CFBundleDocumentTypes does not declare com.adobe.pdf"
fi

# 5. QA/test-only hooks must not leak into the shipping Info.plist.
#    (QA_* variables are UI-test environment only: QA_SAMPLE_PDF, QA_OUT, QA_FOLD, ...)
leaked="$(plutil -convert xml1 -o - "$PLIST" 2>/dev/null | grep -oE '<key>[^<]*</key>' | sed -E 's/<\/?key>//g' | grep -E '^(QA_|TEST_RUNNER_|XCTest)|SAMPLE_PDF|DEMO|MOCK' || true)"
if [ -n "$leaked" ]; then err "QA/test-only keys leaked into Info.plist: $(echo "$leaked" | tr '\n' ' ')"; fi

# 6. Compiled resources the shipping app needs (asset catalog: AppIcon/AccentColor).
if [ -z "$(find "$WRAPPER" -name Assets.car -print -quit 2>/dev/null)" ]; then
  err "Assets.car (asset catalog with AppIcon) is missing from ${WRAPPER_NAME}"
fi

# 7. No demo/mock/QA payloads or stray secret/config files in the bundle.
stray="$(find "$WRAPPER" \( -iname '*.pdf' -o -iname '.env*' -o -iname 'GoogleService-Info.plist' -o -iname '*mock*' -o -iname '*demo*' -o -iname 'QA*' -o -iname '*.xctest' -o -iname '*.xctestconfiguration' \) -print 2>/dev/null | head -5)"
if [ -n "$stray" ]; then err "unexpected demo/test/config files in app bundle: $(echo "$stray" | tr '\n' ' ')"; fi

if [ "$fail" -ne 0 ]; then
  echo "error: [Verify Release config] FAILED - fix the items above; Release never falls back to demo/mock config."
  exit 1
fi
echo "Verify Release config: OK ($bid $short ($build))"
