#!/usr/bin/env bash
set -euo pipefail

# Builds the distributable .app via the Xcode project (generated from
# project.yml by XcodeGen) and stages it at build/Typing.sucks.app, the path
# that make-dmg.sh and install.sh consume.

cd "$(dirname "$0")/.."

# Release channel (stable|beta|dev) → CH_APP_NAME, CH_BUNDLE_ID, CH_SU_FEED_URL.
source "$(dirname "$0")/channel.sh"

APP_NAME="$CH_APP_NAME"            # distribution .app filename (the channel's display name)
SCHEME="WhisperMaster"             # Xcode scheme / product name (no space)
CONFIG="${CONFIG:-Release}"        # Release | Debug
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application}" # keychain identity; pass "-" for ad-hoc
DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM:-7MFYAGK3VV}" # Developer ID team (manual signing requires it)

# Load local config (git-ignored). Supplies the analytics credentials baked into
# Info.plist below — POSTHOG_API_KEY plus the GA4 pair GA_MEASUREMENT_ID /
# GA_API_SECRET; CI passes the same vars from secrets instead. Any that are unset
# bake as empty, which leaves that sink dormant rather than half-configured.
if [[ -f .env ]]; then
    set -a; source .env; set +a
fi

if ! command -v xcodegen >/dev/null 2>&1; then
    echo "error: xcodegen not installed — run: brew install xcodegen" >&2
    exit 1
fi

echo ">> Generating Xcode project from project.yml"
xcodegen generate >/dev/null

# A real (non-ad-hoc) identity gets a secure timestamp, which Apple notarization
# requires; ad-hoc ("-") signing can't be timestamped, so skip the flag there.
SIGN_FLAGS=()
if [[ "$SIGN_IDENTITY" != "-" ]]; then
    SIGN_FLAGS+=(OTHER_CODE_SIGN_FLAGS="--timestamp" DEVELOPMENT_TEAM="$DEVELOPMENT_TEAM")
fi

# Opt-in local diagnostics build: DIAGNOSTICS=1 compiles the on-disk session
# tracer (Sources/WhisperMaster/Diagnostics). Stays a *Release* (optimized) build
# so latency/RTF numbers are real — only the compile flag flips. CI never sets it,
# so the shipped build can't compile the tracer and can't write anyone's audio.
BUILD_FLAGS=()
if [[ "${DIAGNOSTICS:-0}" == "1" ]]; then
    echo ">> DIAGNOSTICS=1 — compiling local session tracer into this build"
    BUILD_FLAGS+=(SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) DIAGNOSTICS')
fi

# Xcode 26 compilation caching: a content-addressed cache of compile outputs in
# DerivedData/CompilationCache.noindex. It survives `clean`, so the release stays a
# clean build and only reuses outputs whose inputs are byte-identical. CI sets it
# and caches DerivedData (release.yml).
if [[ "${COMPILATION_CACHE:-0}" == "1" ]]; then
    BUILD_FLAGS+=(COMPILATION_CACHE_ENABLE_CACHING=YES)
fi

DERIVED="build/DerivedData"
BUILD_LOG="build/xcodebuild-$CONFIG.log"
mkdir -p build
echo ">> Building $SCHEME ($CONFIG) with xcodebuild"
# Don't swallow xcodebuild's output: keep a full log and surface
# errors/warnings to the console (and CI logs) so a compile failure is
# actually diagnosable. `PIPESTATUS[0]` preserves xcodebuild's real exit code
# through the filter pipe.
#
# xcodebuild echoes its own invocation (build settings incl. POSTHOG_API_KEY /
# GA_API_SECRET) into the stream, so redact those two values with `sed` BEFORE
# they reach the on-disk log or the console — the analytics credentials must not
# land in build/xcodebuild-$CONFIG.log. `sed` sits after xcodebuild in the pipe,
# so PIPESTATUS[0] is still xcodebuild's real exit code.
#
# xcodebuild also prints the whole environment of a failed build command, and
# release.sh (CI) and .env (local) export the release secrets. On 2026-12-09 that
# put the R2 keys and the Sparkle private key in plain text in the runner's log.
# So xcodebuild runs without the secrets it does not use (`env -u`), and the sed
# masks any NAME=value whose name holds KEY, SECRET, TOKEN, ISSUER or PASSWORD.
set +e
env -u R2_ACCESS_KEY_ID -u R2_SECRET_ACCESS_KEY -u SPARKLE_ED_PRIVATE_KEY \
    -u NOTARY_KEY_ID -u NOTARY_ISSUER -u NOTARY_KEY_P8 \
    -u POSTHOG_CLI_API_KEY -u EVAL_INGEST_TOKEN \
# -skipPackagePluginValidation: mlx-swift 0.31+ (pulled in by mlx-swift-lm) ships a
# build-tool plugin, `CudaBuild`, and xcodebuild refuses to run any package plugin
# until someone clicks "Trust" in Xcode, which CI and this script cannot do. The
# plugin comes from a dependency pinned in Package.resolved, so skipping the
# interactive trust prompt does not widen what runs.
xcodebuild \
    -skipPackagePluginValidation \
    -project WhisperMaster.xcodeproj \
    -scheme "$SCHEME" \
    -configuration "$CONFIG" \
    -derivedDataPath "$DERIVED" \
    -destination 'platform=macOS,arch=arm64' \
    -showBuildTimingSummary \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="$SIGN_IDENTITY" \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    POSTHOG_API_KEY="${POSTHOG_API_KEY:-}" \
    GA_MEASUREMENT_ID="${GA_MEASUREMENT_ID:-}" \
    GA_API_SECRET="${GA_API_SECRET:-}" \
    ${SIGN_FLAGS[@]+"${SIGN_FLAGS[@]}"} \
    ${BUILD_FLAGS[@]+"${BUILD_FLAGS[@]}"} \
    clean build 2>&1 | sed -E "s/([A-Z0-9_]*(KEY|SECRET|TOKEN|ISSUER|PASSWORD)[A-Z0-9_]*)=[^ ']*/\1=***/g" | tee "$BUILD_LOG" | grep -E "error:|warning:|BUILD (SUCCEEDED|FAILED)|Build Timing Summary|\| [0-9.]+ seconds"
# PIPESTATUS[0] is xcodebuild's real exit code. (Do NOT append `|| true` to the
# pipeline — that runs a new command and resets PIPESTATUS, masking failures.)
xc_status=${PIPESTATUS[0]}
set -e
if [[ "$xc_status" -ne 0 ]]; then
    echo "error: xcodebuild failed (exit $xc_status). Full log: $BUILD_LOG" >&2
    exit 1
fi

PRODUCT="$DERIVED/Build/Products/$CONFIG/$SCHEME.app"
APP_DIR="build/${APP_NAME}.app"

if [[ ! -d "$PRODUCT" ]]; then
    echo "error: build product not found at $PRODUCT" >&2
    exit 1
fi

# Sanity-check the product is a complete app before we ever stage/ship it —
# the executable and the embedded Sparkle framework must be present. Guards
# against publishing a partial bundle if a build half-succeeds.
if [[ ! -x "$PRODUCT/Contents/MacOS/$SCHEME" || ! -d "$PRODUCT/Contents/Frameworks/Sparkle.framework" ]]; then
    echo "error: build product at $PRODUCT looks incomplete (missing executable or Sparkle.framework). Full log: $BUILD_LOG" >&2
    exit 1
fi

echo ">> Staging $APP_DIR"
rm -rf "$APP_DIR"
cp -R "$PRODUCT" "$APP_DIR"

# The `dev` channel ONLY: re-badge the staged bundle so it installs SIDE-BY-SIDE
# with the shipping app (distinct bundle id → its own TCC/Sparkle/settings) and
# polls the dev appcast. Done on the staged copy only — project.yml/Info.plist
# are untouched. The edited Info.plist invalidates the seal, so it is re-signed
# by the signing step below (DevID) or the ad-hoc fallback further down. The
# executable name is intentionally left as WhisperMaster: side-by-side works via
# the distinct bundle id + ".app" folder name; the process name doesn't matter
# for a distributed build. See channel.sh.
#
# ⚠️ `beta` is deliberately NOT re-badged. Beta and stable are one installed app
# so that a Clerk `betaAccess` flip can move a user between the tracks in place:
# Sparkle only accepts an archive holding a bundle whose file name or bundle id
# matches the host (SUInstaller.installSourcePathInUpdateFolder), so the moment
# beta carries its own id it can never update a stable install, nor be updated
# by one. Re-badging beta here is the bug, not the feature.
if [[ "$CHANNEL" == "dev" ]]; then
    INFO="$APP_DIR/Contents/Info.plist"
    PLB=/usr/libexec/PlistBuddy
    echo ">> Re-badging for $CHANNEL channel: id=$CH_BUNDLE_ID name=\"$CH_APP_NAME\""
    $PLB -c "Set :CFBundleIdentifier $CH_BUNDLE_ID" "$INFO"
    $PLB -c "Set :CFBundleName $CH_APP_NAME" "$INFO"
    $PLB -c "Set :CFBundleDisplayName $CH_APP_NAME" "$INFO"
    $PLB -c "Set :SUFeedURL $CH_SU_FEED_URL" "$INFO"
fi

# xcodebuild re-signs the outer Sparkle.framework but NOT the code nested inside
# it (Updater.app, Autoupdate, the XPC services), so they keep Sparkle's ad-hoc
# signature with no secure timestamp — which makes Apple notarization fail. When
# signing for real, re-sign those inside-out with our Developer ID + hardened
# runtime + timestamp, preserving the XPC services' own entitlements, then
# re-seal the framework and the whole app.
if [[ "$SIGN_IDENTITY" != "-" ]]; then
    FW="$APP_DIR/Contents/Frameworks/Sparkle.framework"
    if [[ -d "$FW" ]]; then
        echo ">> Re-signing nested Sparkle helpers with $SIGN_IDENTITY"
        V="$FW/Versions/B"
        for xpc in "$V/XPCServices/Downloader.xpc" "$V/XPCServices/Installer.xpc"; do
            [[ -e "$xpc" ]] && codesign -f -s "$SIGN_IDENTITY" -o runtime --timestamp \
                --preserve-metadata=entitlements "$xpc"
        done
        codesign -f -s "$SIGN_IDENTITY" -o runtime --timestamp "$V/Updater.app"
        codesign -f -s "$SIGN_IDENTITY" -o runtime --timestamp "$V/Autoupdate"
        codesign -f -s "$SIGN_IDENTITY" -o runtime --timestamp "$FW"
    fi
    echo ">> Re-sealing the app bundle"
    codesign -f -s "$SIGN_IDENTITY" -o runtime --timestamp \
        --entitlements Resources/WhisperMaster.entitlements "$APP_DIR"
    codesign --verify --deep --strict "$APP_DIR"
fi

# Ad-hoc + dev channel: the DevID block above was skipped, but the re-badge
# edited Info.plist and invalidated the ad-hoc seal — re-sign the top level so
# the staged bundle stays launchable (local `CHANNEL=dev SIGN_IDENTITY=-
# bundle.sh` smoke checks). Only `dev` needs this; `beta` no longer edits the
# plist at all. Real releases go through release.sh with a Developer ID.
if [[ "$SIGN_IDENTITY" == "-" && "$CHANNEL" == "dev" ]]; then
    echo ">> Re-signing $CHANNEL bundle ad-hoc (Info.plist was edited)"
    codesign -f -s - --entitlements Resources/WhisperMaster.entitlements "$APP_DIR"
fi

echo "Built $APP_DIR (signed: ${SIGN_IDENTITY})"
echo "Run with: open \"$APP_DIR\""
echo "Notarize with: bash Scripts/notarize.sh \"$APP_DIR\""
