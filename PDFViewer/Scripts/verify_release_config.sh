#!/bin/bash
set -euo pipefail

config="${CONFIGURATION:-}"
if [[ "$config" != "Release" ]]; then
  echo "Verify Release config: skipped (CONFIGURATION=${config})"
  exit 0
fi

error_count=0
report_error() {
  echo "error: [Verify Release config] $1" >&2
  error_count=$((error_count + 1))
}

target_build_dir="${TARGET_BUILD_DIR:-}"
infoplist_rel="${INFOPLIST_PATH:-}"
wrapper_name="${WRAPPER_NAME:-}"

plist_path=""
bundle_path=""
bundle_id=""
short_version=""
bundle_version=""

plist_ok=0
if [[ -z "$target_build_dir" || -z "$infoplist_rel" ]]; then
  report_error "TARGET_BUILD_DIR or INFOPLIST_PATH is not set."
else
  plist_path="${target_build_dir%/}/${infoplist_rel#/}"
  if [[ ! -f "$plist_path" ]]; then
    report_error "Built Info.plist not found at: $plist_path"
  elif ! /usr/bin/plutil -lint -s "$plist_path" >/dev/null 2>&1; then
    report_error "Built Info.plist is not a valid property list: $plist_path"
  else
    plist_ok=1
  fi
fi

read_plist_key() {
  /usr/libexec/PlistBuddy -c "Print :$1" "$plist_path" 2>/dev/null || true
}

if [[ "$plist_ok" -eq 1 ]]; then
  bundle_id="$(read_plist_key "CFBundleIdentifier")"
  if [[ -z "${bundle_id//[[:space:]]/}" ]]; then
    report_error "CFBundleIdentifier is missing or empty in Info.plist."
  elif [[ "$bundle_id" != "steveyeh.PDFViewer" ]]; then
    report_error "CFBundleIdentifier must be 'steveyeh.PDFViewer' (found '$bundle_id')."
  fi

  display_name="$(read_plist_key "CFBundleDisplayName")"
  if [[ -z "${display_name//[[:space:]]/}" ]]; then
    report_error "CFBundleDisplayName is missing or empty in Info.plist."
  fi

  version_regex='^[0-9]+(\.[0-9]+){0,2}$'

  short_version="$(read_plist_key "CFBundleShortVersionString")"
  if [[ -z "${short_version//[[:space:]]/}" ]]; then
    report_error "CFBundleShortVersionString is missing or empty in Info.plist."
  elif [[ ! "$short_version" =~ $version_regex ]]; then
    report_error "CFBundleShortVersionString must be 1 to 3 dot-separated integers (found '$short_version')."
  fi

  bundle_version="$(read_plist_key "CFBundleVersion")"
  if [[ -z "${bundle_version//[[:space:]]/}" ]]; then
    report_error "CFBundleVersion is missing or empty in Info.plist."
  elif [[ ! "$bundle_version" =~ $version_regex ]]; then
    report_error "CFBundleVersion must be 1 to 3 dot-separated integers (found '$bundle_version')."
  fi

  doc_types_xml="$(/usr/bin/plutil -extract CFBundleDocumentTypes xml1 -o - "$plist_path" 2>/dev/null || true)"
  if [[ -z "$doc_types_xml" ]]; then
    report_error "CFBundleDocumentTypes is missing from Info.plist."
  else
    if ! printf '%s\n' "$doc_types_xml" | /usr/bin/grep -Fq '<string>com.adobe.pdf</string>'; then
      report_error "CFBundleDocumentTypes must declare 'com.adobe.pdf'."
    fi
    if ! printf '%s\n' "$doc_types_xml" | /usr/bin/grep -Fq '<string>steveyeh.PDFViewer.cbz</string>'; then
      report_error "CFBundleDocumentTypes must declare 'steveyeh.PDFViewer.cbz'."
    fi
  fi

  imported_types_xml="$(/usr/bin/plutil -extract UTImportedTypeDeclarations xml1 -o - "$plist_path" 2>/dev/null || true)"
  if [[ -z "$imported_types_xml" ]]; then
    report_error "UTImportedTypeDeclarations is missing from Info.plist."
  else
    cbz_uti_found=0
    cbz_ext_found=0
    uti_idx=0
    while /usr/libexec/PlistBuddy -c "Print :UTImportedTypeDeclarations:${uti_idx}" "$plist_path" >/dev/null 2>&1; do
      uti_id="$(/usr/libexec/PlistBuddy -c "Print :UTImportedTypeDeclarations:${uti_idx}:UTTypeIdentifier" "$plist_path" 2>/dev/null || true)"
      if [[ "$uti_id" == "steveyeh.PDFViewer.cbz" ]]; then
        cbz_uti_found=1
        ext_xml="$(/usr/libexec/PlistBuddy -x -c "Print :UTImportedTypeDeclarations:${uti_idx}:UTTypeTagSpecification:public.filename-extension" "$plist_path" 2>/dev/null || true)"
        if printf '%s\n' "$ext_xml" | /usr/bin/grep -Fq '<string>cbz</string>'; then
          cbz_ext_found=1
        fi
      fi
      uti_idx=$((uti_idx + 1))
    done

    if [[ "$cbz_uti_found" -eq 0 ]]; then
      report_error "UTImportedTypeDeclarations must declare 'steveyeh.PDFViewer.cbz'."
    elif [[ "$cbz_ext_found" -eq 0 ]]; then
      report_error "UTImportedTypeDeclarations entry 'steveyeh.PDFViewer.cbz' must declare filename extension 'cbz'."
    fi
  fi

  forbidden_keys="$(
    /usr/bin/plutil -convert xml1 -o - "$plist_path" 2>/dev/null \
      | /usr/bin/sed -n 's#^[[:space:]]*<key>\(.*\)</key>[[:space:]]*$#\1#p' \
      | /usr/bin/awk '/^(QA_|TEST_RUNNER_|XCTest)/ { print; next } { u = toupper($0); if (u ~ /SAMPLE_PDF|DEMO|MOCK/) print }' \
      | /usr/bin/sort -u \
      || true
  )"
  if [[ -n "$forbidden_keys" ]]; then
    old_ifs="$IFS"
    IFS=$'\n'
    set -f
    for bad_key in $forbidden_keys; do
      [[ -z "$bad_key" ]] && continue
      report_error "Forbidden QA/test/demo/mock key found in Info.plist: '$bad_key'"
    done
    set +f
    IFS="$old_ifs"
  fi
fi

bundle_ok=0
if [[ -z "$target_build_dir" || -z "$wrapper_name" ]]; then
  report_error "TARGET_BUILD_DIR or WRAPPER_NAME is not set."
else
  bundle_path="${target_build_dir%/}/${wrapper_name#/}"
  bundle_path="${bundle_path%/}"
  if [[ ! -d "$bundle_path" ]]; then
    report_error "App bundle directory not found at: $bundle_path"
  else
    bundle_ok=1
  fi
fi

if [[ "$bundle_ok" -eq 1 ]]; then
  if [[ ! -f "$bundle_path/Assets.car" && ! -f "$bundle_path/Contents/Resources/Assets.car" ]]; then
    report_error "Assets.car is missing from app bundle ($bundle_path)."
  fi

  forbidden_items="$(
    /usr/bin/find "$bundle_path" -mindepth 1 \( \
      -iname '*.pdf' -o \
      -iname '.env*' -o \
      -iname 'GoogleService-Info.plist' -o \
      -iname '*mock*' -o \
      -iname '*demo*' -o \
      -iname 'QA*' -o \
      -iname '*.xctest' -o \
      -iname '*.xctestconfiguration' \
    \) -print 2>/dev/null | /usr/bin/sort || true
  )"
  if [[ -n "$forbidden_items" ]]; then
    old_ifs="$IFS"
    IFS=$'\n'
    set -f
    for bad_item in $forbidden_items; do
      [[ -z "$bad_item" ]] && continue
      rel_item="${bad_item#"$bundle_path/"}"
      report_error "Forbidden file or bundle found in app bundle: $rel_item"
    done
    set +f
    IFS="$old_ifs"
  fi
fi

if [[ "$error_count" -gt 0 ]]; then
  echo "error: [Verify Release config] Release verification failed with $error_count error(s)." >&2
  exit 1
fi

echo "Verify Release config: OK ($bundle_id $short_version ($bundle_version))"
exit 0
