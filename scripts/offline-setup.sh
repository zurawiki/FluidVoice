#!/bin/bash
# Offline fork: build, sign, install and configure FluidVoice from the command line.
#
# Usage:
#   scripts/offline-setup.sh                  # everything below
#   scripts/offline-setup.sh --skip-build     # reinstall prefs/model, keep the installed app
#   scripts/offline-setup.sh --skip-model     # don't pre-install the Cohere v2 model
#
# Steps:
#   1. Check Xcode and the Metal Toolchain.
#   2. Pick a signing identity: an "Apple Development" certificate if present, otherwise a
#      self-signed "FluidVoice Local Signing" certificate, created in the login keychain if needed.
#      A stable identity keeps Microphone/Accessibility grants across rebuilds.
#   3. Build the Release app with the pinned package versions, re-seal CTranscribe and re-sign.
#   4. Install to ~/Applications/FluidVoice.app (override with FLUIDVOICE_INSTALL_DIR).
#   5. Write preferences: analytics off, Local API off, debug logging off, Cohere v2 selected,
#      onboarding done. Unless already set: transcript history and FluidMeet/meeting detection off,
#      Cohere v2 fixed to the onboarding language. On first run, settings from the Debug build
#      (com.FluidApp.app.debug) are imported.
#   6. Pre-install the Cohere v2 Core ML model with the app's own checks (pinned host, exact size,
#      SHA-256, single top-level folder, revision marker), so the app never needs the network.
#
# macOS permission prompts (Microphone, Accessibility) and LuLu rules cannot be scripted.

set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED_DATA_PATH="${FLUIDVOICE_DERIVED_DATA_PATH:-${PROJECT_DIR}/DerivedData}"
INSTALL_DIR="${FLUIDVOICE_INSTALL_DIR:-${HOME}/Applications}"
BUNDLE_ID="com.FluidApp.app"
DEBUG_BUNDLE_ID="com.FluidApp.app.debug"
SELF_SIGNED_NAME="FluidVoice Local Signing"
BUILT_APP="${DERIVED_DATA_PATH}/Build/Products/Release/FluidVoice.app"
INSTALLED_APP="${INSTALL_DIR}/FluidVoice.app"
MODELS_DIR="${HOME}/Library/Application Support/FluidAudio/Models"
COHERE_CATALOG="${PROJECT_DIR}/Sources/Fluid/Services/CohereV2SpeechModelCatalog.swift"

skip_build=false
skip_model=false
for argument in "$@"; do
    case "${argument}" in
        --skip-build) skip_build=true ;;
        --skip-model) skip_model=true ;;
        -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
        *) echo "Unknown option: ${argument}" >&2; exit 2 ;;
    esac
done

say() { printf '\n==> %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

check_prerequisites() {
    say "Checking Xcode"
    xcodebuild -version >/dev/null 2>&1 \
        || fail "xcodebuild does not run. Install Xcode, then accept its license (open Xcode once, or: sudo xcodebuild -license accept)."
    if ! xcrun --find metal >/dev/null 2>&1; then
        say "Downloading the Metal Toolchain (needed for the app's .metal shaders)"
        xcodebuild -downloadComponent MetalToolchain
    fi
}

# Sets IDENTITY_HASH and IDENTITY_TEAM (empty for the self-signed certificate).
IDENTITY_HASH=""
IDENTITY_TEAM=""
resolve_identity() {
    local identity hash
    identity="$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.* \([[:xdigit:]]\{40\}\) "\(Apple Development:[^"]*\)".*/\1 \2/p' | head -1)"
    if [ -n "${identity}" ]; then
        hash="${identity%% *}"
        IDENTITY_TEAM="$(security find-certificate -c "${identity#* }" -p 2>/dev/null \
            | openssl x509 -noout -subject -nameopt RFC2253 2>/dev/null \
            | sed -n 's/.*OU=\([^,]*\).*/\1/p')"
        IDENTITY_HASH="${hash}"
        return
    fi

    hash="$(security find-identity -p codesigning 2>/dev/null \
        | sed -n "s/.* \([[:xdigit:]]\{40\}\) \"${SELF_SIGNED_NAME}\".*/\1/p" | head -1)"
    if [ -z "${hash}" ]; then
        create_self_signed_identity
        hash="$(security find-identity -p codesigning 2>/dev/null \
            | sed -n "s/.* \([[:xdigit:]]\{40\}\) \"${SELF_SIGNED_NAME}\".*/\1/p" | head -1)"
    fi
    [ -n "${hash}" ] || fail "No signing identity could be found or created."
    IDENTITY_HASH="${hash}"
}

# Runs in a subshell so its EXIT trap always removes the private key files, even on failure.
create_self_signed_identity() (
    say "Creating the self-signed code signing certificate \"${SELF_SIGNED_NAME}\" in the login keychain"
    work="$(mktemp -d)"
    chmod 700 "${work}"
    trap 'rm -rf "${work}"' EXIT
    cat > "${work}/cert.cnf" <<EOF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=${SELF_SIGNED_NAME}
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "${work}/cert.cnf" \
        -keyout "${work}/key.pem" -out "${work}/cert.pem" 2>/dev/null
    password="$(openssl rand -hex 16)"
    openssl pkcs12 -export -legacy -inkey "${work}/key.pem" -in "${work}/cert.pem" \
        -out "${work}/identity.p12" -passout "pass:${password}" 2>/dev/null \
        || openssl pkcs12 -export -inkey "${work}/key.pem" -in "${work}/cert.pem" \
            -out "${work}/identity.p12" -passout "pass:${password}"
    security import "${work}/identity.p12" -k "${HOME}/Library/Keychains/login.keychain-db" \
        -P "${password}" -T /usr/bin/codesign >/dev/null
)

build_and_sign() {
    local hash="$1" team="$2"
    local -a signing
    if [ -n "${team}" ]; then
        signing=(DEVELOPMENT_TEAM="${team}")
        say "Building Release, signed with your Apple Development certificate"
    else
        signing=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="${SELF_SIGNED_NAME}" DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER=)
        say "Building Release, signed with \"${SELF_SIGNED_NAME}\""
    fi

    cd "${PROJECT_DIR}"
    local log="${DERIVED_DATA_PATH}/offline-setup-build.log"
    mkdir -p "${DERIVED_DATA_PATH}"
    if ! xcodebuild -project Fluid.xcodeproj -scheme Fluid -configuration Release -destination 'platform=macOS' \
        -derivedDataPath "${DERIVED_DATA_PATH}" -onlyUsePackageVersionsFromResolvedFile \
        build "${signing[@]}" > "${log}" 2>&1
    then
        grep -E "error:" "${log}" | head -20 >&2
        fail "xcodebuild failed. Full log: ${log}"
    fi
    echo "Build succeeded. Log: ${log}"
    [ -d "${BUILT_APP}" ] || fail "Build product is missing: ${BUILT_APP}"

    # Same post-build steps as build.sh: give CTranscribe a regular framework layout, then re-seal.
    local framework="${BUILT_APP}/Contents/Frameworks/CTranscribe.framework" path target
    [ -f "${framework}/Versions/A/CTranscribe" ] || fail "CTranscribe.framework is missing from the build."
    for path in "Versions/Current:A" "CTranscribe:Versions/Current/CTranscribe" "Resources:Versions/Current/Resources"; do
        target="${path#*:}"
        path="${framework}/${path%%:*}"
        rm -rf "${path}"
        ln -s "${target}" "${path}"
    done
    codesign --force --sign "${hash}" --options runtime --timestamp=none \
        --preserve-metadata=identifier,requirements,flags "${framework}"

    local entitlements
    entitlements="$(mktemp -t fluidvoice-entitlements)"
    codesign --display --entitlements :- "${BUILT_APP}" > "${entitlements}" 2>/dev/null \
        || fail "Unable to read the app's entitlements."
    codesign --force --sign "${hash}" --options runtime --timestamp=none \
        --preserve-metadata=identifier,requirements,flags --entitlements "${entitlements}" "${BUILT_APP}"
    rm -f "${entitlements}"

    [ -x "${BUILT_APP}/Contents/Helpers/fluidvoice" ] || fail "The fluidvoice helper is missing from the app."
    codesign --verify --deep --strict "${BUILT_APP}"
}

install_app() {
    say "Installing ${INSTALLED_APP}"
    if pgrep -f "${INSTALLED_APP}/Contents/MacOS/" >/dev/null; then
        osascript -e "tell application id \"${BUNDLE_ID}\" to quit" >/dev/null 2>&1 || true
        sleep 2
        pgrep -f "${INSTALLED_APP}/Contents/MacOS/" >/dev/null && fail "Quit FluidVoice, then run this again."
    fi
    mkdir -p "${INSTALL_DIR}"
    rm -rf "${INSTALLED_APP}"
    ditto "${BUILT_APP}" "${INSTALLED_APP}"
    codesign --verify --deep --strict "${INSTALLED_APP}"
    # Otherwise Launch Services may start the build copy for this bundle ID, outside any LuLu rule for the installed path.
    "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister" \
        -u "${BUILT_APP}" >/dev/null 2>&1 || true
}

write_preferences() {
    say "Writing preferences for ${BUNDLE_ID}"
    if ! defaults read "${BUNDLE_ID}" OnboardingCompleted >/dev/null 2>&1 \
        && defaults read "${DEBUG_BUNDLE_ID}" >/dev/null 2>&1
    then
        echo "Importing settings from the Debug build (${DEBUG_BUNDLE_ID})."
        defaults export "${DEBUG_BUNDLE_ID}" - | defaults import "${BUNDLE_ID}" -
    fi
    defaults write "${BUNDLE_ID}" ShareDailyUsage -bool false
    defaults write "${BUNDLE_ID}" ShareAnonymousAnalytics -bool false
    defaults write "${BUNDLE_ID}" LocalAPIEnabled -bool false
    defaults write "${BUNDLE_ID}" SelectedSpeechModel -string cohere-v2
    defaults write "${BUNDLE_ID}" OnboardingCompleted -bool true
    defaults read "${BUNDLE_ID}" OnboardingSelectedLanguageID >/dev/null 2>&1 \
        || defaults write "${BUNDLE_ID}" OnboardingSelectedLanguageID -string en
    # Debug logging only adds prompt traces, but nothing here needs them.
    defaults write "${BUNDLE_ID}" EnableDebugLogs -bool false
    # Privacy defaults; written only when unset so choices made in Settings survive reruns.
    # History keeps transcripts in a plain SQLite file; meeting auto-detect reads browser URLs.
    local key language
    for key in SaveTranscriptionHistory FluidMeetEnabled MeetingAutoDetectEnabled MeetingAutoDetectBrowserEnabled; do
        defaults read "${BUNDLE_ID}" "${key}" >/dev/null 2>&1 || defaults write "${BUNDLE_ID}" "${key}" -bool false
    done
    # Pause whatever is playing (e.g. a YouTube video) while you dictate, so it can't leak into the text.
    defaults read "${BUNDLE_ID}" PauseMediaDuringTranscription >/dev/null 2>&1 \
        || defaults write "${BUNDLE_ID}" PauseMediaDuringTranscription -bool true
    # A fixed language skips Cohere v2's language detection, which can misfire on short or jargon-heavy clips.
    language="$(defaults read "${BUNDLE_ID}" OnboardingSelectedLanguageID)"
    case "${language}" in
        ar|de|el|en|es|fr|it|ja|ko|nl|pl|pt|vi|zh)
            defaults read "${BUNDLE_ID}" SelectedCohereV2Language >/dev/null 2>&1 \
                || defaults write "${BUNDLE_ID}" SelectedCohereV2Language -string "${language}"
            ;;
    esac
}

# Reads one field of the Cohere v2 Core ML descriptor ("static let standard") from the catalog source.
cohere_field() {
    awk -v key="$1" '
        /static let standard = Descriptor\(/ { inside = 1 }
        inside && /metalArchive:/ { exit }
        inside && $1 == key ":" { sub(/^[^:]*: */, ""); sub(/,$/, ""); print; exit }
    ' "${COHERE_CATALOG}"
}

install_cohere_model() {
    # stage is global so the EXIT trap can still see it after this function returns.
    local folder bytes url sha target archive actual_size actual_sha listing verbose_listing
    folder="$(cohere_field folderName | tr -d '"')"
    bytes="$(cohere_field expectedDownloadBytes | tr -d '_')"
    url="$(cohere_field archiveURL | sed -n 's/^URL(string: "\(.*\)")$/\1/p')"
    sha="$(cohere_field archiveSHA256 | tr -d '"')"
    [[ "${folder}" =~ ^[A-Za-z0-9._-]+$ && "${bytes}" =~ ^[0-9]+$ && "${sha}" =~ ^[0-9a-f]{64}$ ]] \
        || fail "Could not read the Cohere v2 descriptor from ${COHERE_CATALOG}."
    [[ "${url}" == https://models.fluidvoice.com/* ]] || fail "Unexpected Cohere v2 archive URL: ${url}"

    target="${MODELS_DIR}/${folder}"
    if [ -f "${target}/.fluidvoice-archive-sha256" ] && [ "$(cat "${target}/.fluidvoice-archive-sha256")" = "${sha}" ] \
        && [ -f "${target}/cohere_v2.json" ]
    then
        say "Cohere v2 is already installed at ${target}"
        return
    fi
    [ ! -e "${target}" ] || fail "${target} exists but is not this pinned version. Move it away, then rerun."

    say "Downloading Cohere v2 ($(( bytes / 1000000 )) MB) from ${url}"
    mkdir -p "${MODELS_DIR}"
    stage="$(mktemp -d "${MODELS_DIR}/.${folder}.staging-XXXXXX")"
    # Leaves no partial download behind, whether this succeeds or fails.
    trap 'rm -rf "${stage}"' EXIT
    archive="${stage}/archive.tar"
    curl --fail --location --proto '=https' --proto-redir '=https' --tlsv1.2 --progress-bar \
        -o "${archive}" "${url}"

    actual_size="$(stat -f %z "${archive}")"
    [ "${actual_size}" = "${bytes}" ] || fail "Archive is ${actual_size} bytes, expected ${bytes}."
    actual_sha="$(shasum -a 256 "${archive}" | cut -d' ' -f1)"
    [ "${actual_sha}" = "${sha}" ] || fail "Archive SHA-256 is ${actual_sha}, expected ${sha}."
    echo "Size and SHA-256 match the pinned values."

    # Refuse links, absolute paths, '..' and anything outside the single expected folder.
    # Listings are captured first: with pipefail, "tar | grep -q" can report no match when grep exits early.
    listing="$(tar -tf "${archive}")"
    verbose_listing="$(tar -tvf "${archive}")"
    if grep -q -E '^[lh]' <<<"${verbose_listing}"; then fail "Archive contains links."; fi
    if [ -n "$(grep -v -E "^(\./)?${folder//./\\.}(/|$)" <<<"${listing}" || true)" ]; then fail "Archive has unexpected entries."; fi
    if grep -q -E '(^/|(^|/)\.\.(/|$))' <<<"${listing}"; then fail "Archive has unsafe paths."; fi

    mkdir -m 700 "${stage}/extracted"
    tar -xf "${archive}" -C "${stage}/extracted"
    [ "$(ls -A "${stage}/extracted")" = "${folder}" ] || fail "Archive did not unpack to ${folder}."
    [ -f "${stage}/extracted/${folder}/cohere_v2.json" ] || fail "Archive has no cohere_v2.json manifest."
    printf '%s' "${sha}" > "${stage}/extracted/${folder}/.fluidvoice-archive-sha256"
    mv -n "${stage}/extracted/${folder}" "${target}"
    [ -d "${target}" ] || fail "Could not move the model into ${target}."
    say "Installed Cohere v2 at ${target}"
}

check_prerequisites
if [ "${skip_build}" = false ]; then
    resolve_identity
    build_and_sign "${IDENTITY_HASH}" "${IDENTITY_TEAM}"
    install_app
fi
write_preferences
[ "${skip_model}" = true ] || install_cohere_model

cat <<EOF

Done. App: ${INSTALLED_APP}
Bundle ID: ${BUNDLE_ID}   Speech model: Cohere v2 (Core ML)

Still manual (macOS does not allow scripting these):
  1. open "${INSTALLED_APP}"
  2. Grant Microphone when asked, and turn on FluidVoice in
     System Settings > Privacy & Security > Accessibility.
  3. In LuLu, add a rule that blocks all connections from FluidVoice.
EOF
