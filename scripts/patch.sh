#!/usr/bin/env bash
set -euo pipefail

# F1TV UHD Patcher - Patches F1TV Android TV APKM bundle to enable UHD/4K
# Usage: ./patch.sh <input.apkm> <output-dir>
# Produces a patched .apkm bundle with all splits re-signed.

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

PACKAGE="com.formulaone.production"

info()  { echo -e "${CYAN}[*]${NC} $*"; }
ok()    { echo -e "${GREEN}[+]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
die()   { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }

cleanup() {
    if [[ -n "${WORKDIR:-}" && -d "${WORKDIR}" ]]; then
        info "Cleaning up ${WORKDIR}"
        rm -rf "${WORKDIR}"
    fi
}
trap cleanup EXIT

# ─── Prerequisites ────────────────────────────────────────────────────────────

check_prereqs() {
    local missing=()
    for cmd in apktool zipalign apksigner java python3 unzip zip; do
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd")
        fi
    done
    if (( ${#missing[@]} > 0 )); then
        die "Missing required tools: ${missing[*]}"
    fi
    ok "All prerequisites found"
}

# ─── Parse arguments ─────────────────────────────────────────────────────────

if [[ $# -lt 2 ]]; then
    echo "Usage: $0 <path-to.apkm> <output-dir>"
    exit 1
fi

APKM_PATH="$(realpath "$1")"
OUTPUT_DIR="$(realpath "$2")"

[[ -f "${APKM_PATH}" ]] || die "File not found: ${APKM_PATH}"
mkdir -p "${OUTPUT_DIR}"

check_prereqs

# ─── Create temp working directory ────────────────────────────────────────────

WORKDIR="$(mktemp -d /tmp/f1tv-patch-XXXX)"
info "Working directory: ${WORKDIR}"

# ─── Extract .apkm ───────────────────────────────────────────────────────────

info "Extracting APKM bundle..."
unzip -q "${APKM_PATH}" -d "${WORKDIR}/bundle"

# ─── Verify it's F1TV ─────────────────────────────────────────────────────────

INFO_JSON="${WORKDIR}/bundle/info.json"
if [[ -f "${INFO_JSON}" ]]; then
    PNAME="$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['pname'])" "${INFO_JSON}" 2>/dev/null || true)"
    [[ "${PNAME}" == "${PACKAGE}" ]] || die "Not an F1TV package. Found pname: ${PNAME:-unknown}"
    ok "Verified F1TV package (${PACKAGE})"
else
    warn "No info.json found, proceeding anyway..."
fi

# ─── Locate base APK ─────────────────────────────────────────────────────────

info "Bundle contents:"
ls -la "${WORKDIR}/bundle/"

BASE_APK="${WORKDIR}/bundle/base.apk"
if [[ ! -f "${BASE_APK}" ]]; then
    # XAPK bundles from APKPure name the main APK by package name
    ALT_APK="${WORKDIR}/bundle/${PACKAGE}.apk"
    if [[ -f "${ALT_APK}" ]]; then
        info "Found ${PACKAGE}.apk, using as base"
        BASE_APK="${ALT_APK}"
    else
        # Try finding any APK that isn't a split config
        FOUND_APK="$(find "${WORKDIR}/bundle" -maxdepth 1 -name '*.apk' ! -name 'split_*' ! -name 'config.*' -print -quit)"
        if [[ -n "${FOUND_APK}" ]]; then
            info "Using $(basename "${FOUND_APK}") as base"
            BASE_APK="${FOUND_APK}"
        else
            die "base.apk not found in bundle"
        fi
    fi
fi

DECOMPILED="${WORKDIR}/decompiled"
info "Decompiling base.apk with apktool..."
apktool d -f -o "${DECOMPILED}" "${BASE_APK}" >/dev/null 2>&1 || die "apktool decompile failed"
ok "Decompiled successfully"

# ─── Disable the PAIRIP Play licence check (always) ─────────────────────────
#
# From 3.0.51 Google Play wraps F1TV in PAIRIP: the manifest's application
# becomes com.pairip.application.Application, whose attachBaseContext() calls
# LicenseClient.checkLicense() before the real TvApplication starts. That asks
# the Play licensing service whether this Play account got the app from Play;
# when the answer is not "licensed" (sideloaded, no Play Store, Fire TV, an
# account that never installed F1TV) it opens LicenseActivity and sends the
# user to the Play Store, so the patched app never starts (upstream #25, #27).
# This build only carries the licence check (no PAIRIP VM/native core), so:
#   1. the manifest's application goes back to the real one (the wrapper's
#      superclass, com.avs.f1.TvApplication), and
#   2. checkLicense() returns at once, in case anything else still calls it.
PAIRIP_APP="$(find "${DECOMPILED}" -path '*/com/pairip/application/Application.smali' -print -quit)"
PAIRIP_LC="$(find "${DECOMPILED}" -path '*/com/pairip/licensecheck/LicenseClient.smali' -print -quit)"
if [[ -n "${PAIRIP_APP}${PAIRIP_LC}" ]]; then
    info "Disabling the PAIRIP Play licence check..."
    python3 - "${DECOMPILED}/AndroidManifest.xml" "${PAIRIP_APP}" "${PAIRIP_LC}" << 'PYEOF' || die "PAIRIP licence patch failed"
import re, sys
manifest_path, app_smali, lc_smali = sys.argv[1:4]

if app_smali:
    app = open(app_smali, encoding='utf-8').read()
    real = re.search(r'^\.super L([^;]+);', app, re.M).group(1).replace('/', '.')
    text = open(manifest_path, encoding='utf-8').read()
    text, n = re.subn(r'(<application\b[^>]*\bandroid:name=")com\.pairip\.application\.Application(")',
                      r'\g<1>' + real + r'\g<2>', text, count=1)
    if n:
        open(manifest_path, 'w', encoding='utf-8').write(text)
        print(f"Manifest application: com.pairip.application.Application -> {real}")
    else:
        print("Manifest application is not the PAIRIP wrapper, left as is")

if lc_smali:
    src = open(lc_smali, encoding='utf-8').read()
    src, n = re.subn(
        r'(\.method public static checkLicense\(Landroid/content/Context;\)V\n).*?(\.end method)',
        r'\g<1>    .locals 0\n\n    return-void\n\g<2>', src, count=1, flags=re.S)
    if not n:
        sys.exit("LicenseClient.checkLicense(Context) not found")
    open(lc_smali, 'w', encoding='utf-8').write(src)
    print("LicenseClient.checkLicense() -> return-void")
PYEOF
    ok "PAIRIP licence check disabled"
else
    info "No PAIRIP licence check in this build"
fi

# ─── UHD unlock switch ───────────────────────────────────────────────────────
#
# F1TV_UHD_PATCHES=0 skips every device/capability spoof and render-path change
# below (UHD whitelist bypass, model spoof, decoder-capability spoof, NVIDIA quirk,
# display-size spoof, HLG advertise, PQ reroute, display-HDR spoof), leaving F1TV's
# playback code exactly as shipped. Use it on devices the stock app already serves
# UHD to, e.g. to add only the custom radio.
UHD_PATCHES="${F1TV_UHD_PATCHES:-1}"
if [[ "${UHD_PATCHES}" == "0" ]]; then
    warn "F1TV_UHD_PATCHES=0 — skipping all UHD unlock / spoof patches (stock playback)"
fi

# ─── Patch smali ──────────────────────────────────────────────────────────────

if [[ "${UHD_PATCHES}" != "0" ]]; then

info "Searching for DeviceSupportImpl.smali..."
SMALI_FILE="$(find "${DECOMPILED}" -name 'DeviceSupportImpl.smali' -path '*/tiledmediaplayer/*' -print -quit)"
[[ -n "${SMALI_FILE}" ]] || die "DeviceSupportImpl.smali not found in decompiled output"
ok "Found: ${SMALI_FILE#${WORKDIR}/}"

info "Patching DeviceSupportImpl validators..."
python3 - "${SMALI_FILE}" << 'PYEOF'
import sys, re

smali_path = sys.argv[1]
with open(smali_path, 'r') as f:
    content = f.read()

# Both validators return Pair<Boolean, String> — patch to always return Pair(true, null).
# This is the same stub used by the APKPure modded APK.
TRUE_PAIR_STUB = """
    .locals 2
    .annotation system Ldalvik/annotation/Signature;
        value = {
            "(",
            "Lcom/avs/f1/ui/tiledmediaplayer/DeviceCapabilities;",
            ")",
            "Lkotlin/Pair<",
            "Ljava/lang/Boolean;",
            "Ljava/lang/String;",
            ">;"
        }
    .end annotation

    new-instance v0, Lkotlin/Pair;

    const/4 v1, 0x1

    invoke-static {v1}, Ljava/lang/Boolean;->valueOf(Z)Ljava/lang/Boolean;

    move-result-object v1

    const/4 p1, 0x0

    invoke-direct {v0, v1, p1}, Lkotlin/Pair;-><init>(Ljava/lang/Object;Ljava/lang/Object;)V

    return-object v0
.end method"""

patched = 0

# Patch all 4 validators to always return Pair(true, null):
#   1. validateTmSdkSupport — ClearVR SDK secure HEVC decoder capability check
#      (queries VideoCapabilities.areSizeAndRateSupported(3840, 2160, 50.0) on secure decoder)
#   2. validateLowRamDeviceSupport — ActivityManager.isLowRamDevice() check
#   3. validateApiLevelSupport — Android API level minimum check
#   4. validateIsUhdSupportedDevice — UHD device brand/product whitelist from configPROD.json
validators = [
    "validateTmSdkSupport",
    "validateLowRamDeviceSupport",
    "validateApiLevelSupport",
    "validateIsUhdSupportedDevice",
]

for name in validators:
    pattern = (
        r'\.method private final ' + name + r'\('
        r'Lcom/avs/f1/ui/tiledmediaplayer/DeviceCapabilities;\)Lkotlin/Pair;'
        r'.*?'
        r'\.end method'
    )
    replacement = (f".method private final {name}("
        "Lcom/avs/f1/ui/tiledmediaplayer/DeviceCapabilities;)Lkotlin/Pair;"
        + TRUE_PAIR_STUB)
    content, count = re.subn(pattern, replacement, content, flags=re.DOTALL)
    if count:
        print(f"  Patched {name} → always true")
        patched += count
    else:
        print(f"  WARNING: {name} not found")

if patched == 0:
    print("ERROR: No validators were patched!", file=sys.stderr)
    sys.exit(1)

with open(smali_path, 'w') as f:
    f.write(content)

print(f"Patched {patched} validator(s)")
PYEOF

[[ $? -eq 0 ]] || die "Smali patching failed"
ok "DeviceSupportImpl validators patched"
fi # UHD_PATCHES

# ─── Patch diagnostics preferences ──────────────────────────────────────────

info "Searching for DiagnosticsPreferenceManagerImpl.smali..."
DIAG_SMALI="$(find "${DECOMPILED}" -name 'DiagnosticsPreferenceManagerImpl.smali' -print -quit)"
if [[ -n "${DIAG_SMALI}" ]]; then
    ok "Found: ${DIAG_SMALI#${WORKDIR}/}"
    info "Enabling the in-app quality selector..."
    python3 - "${DIAG_SMALI}" << 'PYEOF'
import sys, re

smali_path = sys.argv[1]
with open(smali_path, 'r') as f:
    content = f.read()

# Only enable the quality selector. The stream-type / player-type / logs
# overlays draw debug text on screen and are intentionally left off for a
# clean release (set them back here if you need on-screen diagnostics).
methods_to_enable = [
    "isVideoQualityEnabled",
]

total = 0
for method in methods_to_enable:
    pattern = (
        rf'\.method public {re.escape(method)}\(\)Z'
        r'.*?'
        r'\.end method'
    )

    replacement = f""".method public {method}()Z
    .locals 1

    # Diagnostics patch: always return true
    const/4 v0, 0x1

    return v0
.end method"""

    content, count = re.subn(pattern, replacement, content, flags=re.DOTALL)
    if count > 0:
        print(f"  Patched {method}")
        total += count
    else:
        print(f"  WARNING: {method} not found, skipping")

if total == 0:
    print("ERROR: No diagnostics methods were patched!", file=sys.stderr)
    sys.exit(1)

with open(smali_path, 'w') as f:
    f.write(content)

print(f"Patched {total} diagnostics method(s)")
PYEOF

    [[ $? -eq 0 ]] || die "Diagnostics patch failed"
    ok "Diagnostics patch applied"
else
    warn "DiagnosticsPreferenceManagerImpl.smali not found, skipping diagnostics patch"
fi

if [[ "${UHD_PATCHES}" != "0" ]]; then

# NOTE: the old "spoof Build.MODEL as Chromecast" patch was removed. It replaced
# the FIRST Build.MODEL read in TvApplication.smali, which lives in
# getDeviceType() (the Amazon Fire-Stick vs Fire-TV check), not in
# getRequestHeader() — so the x-f1-device-info header always carried the real
# model and the only effect was mis-detecting Amazon devices. The UHD whitelist
# is bypassed client-side (validateIsUhdSupportedDevice) so no spoof is needed.

# ─── Patch ClearVR decoder capabilities (force 4K tiled streaming) ─────────

info "Searching for DecoderCapability.smali..."
DECODER_CAP_SMALI="$(find "${DECOMPILED}" -name 'DecoderCapability.smali' -path '*/tiledmedia/*' -print -quit)"
if [[ -n "${DECODER_CAP_SMALI}" ]]; then
    ok "Found: ${DECODER_CAP_SMALI#${WORKDIR}/}"
    info "Patching ClearVR decoder capability reporting..."
    python3 - "${DECODER_CAP_SMALI}" << 'PYEOF'
import sys

smali_path = sys.argv[1]
with open(smali_path, 'r') as f:
    content = f.read()

# In getAsCoreProtobuf(), override the values sent to the ClearVR backend.
# The SDK probes local hardware and reports capabilities via protobuf.
# Devices without a ClearVR quirk profile report 0 for tile slots/rows/cols,
# causing the backend to serve a lower resolution tier (2880x1620 instead of 3840x2160).

patches = [
    # Override secureDecoderMaximumTileSlotCount: 0 → 16 (matches Oculus Go/Quest profiles)
    (
        '    iget v2, p0, Lcom/tiledmedia/clearvrdecoder/util/DecoderCapability;->maxNumberOfSecureHEVCSamples:I',
        '    const/16 v2, 0x10',
        'secureDecoderMaximumTileSlotCount → 16'
    ),
    # Override maxTileRows: 0 → 5 (matches Chromecast/Google TV profile)
    (
        '    iget v2, p0, Lcom/tiledmedia/clearvrdecoder/util/DecoderCapability;->maxTileRows:I',
        '    const/4 v2, 0x5',
        'maxTileRows → 5'
    ),
    # Override maxTileColumns: 0 → 5 (matches Chromecast/Google TV profile)
    (
        '    iget v2, p0, Lcom/tiledmedia/clearvrdecoder/util/DecoderCapability;->maxTileColumns:I',
        '    const/4 v2, 0x5',
        'maxTileColumns → 5'
    ),
]

patched = 0
for old, new, desc in patches:
    if old in content:
        content = content.replace(old, new, 1)
        print(f"  Patched {desc}")
        patched += 1
    else:
        print(f"  WARNING: Could not find pattern for {desc}, skipping")

if patched == 0:
    print("ERROR: No ClearVR capability patches applied!", file=sys.stderr)
    sys.exit(1)

with open(smali_path, 'w') as f:
    f.write(content)

print(f"Patched {patched}/3 ClearVR decoder capabilities")
PYEOF

    [[ $? -eq 0 ]] || die "ClearVR capability patch failed"
    ok "ClearVR capability patch applied"
else
    warn "DecoderCapability.smali not found, skipping ClearVR patch"
fi

# ─── Disable NVIDIA post-process workaround in ClearVR ────────────────────

info "Searching for Quirks.smali..."
QUIRKS_SMALI="$(find "${DECOMPILED}" -name 'Quirks.smali' -path '*/tiledmedia/clearvrdecoder/*' -print -quit)"
if [[ -n "${QUIRKS_SMALI}" ]]; then
    ok "Found: ${QUIRKS_SMALI#${WORKDIR}/}"
    info "Disabling NVIDIA no-post-process workaround..."
    python3 - "${QUIRKS_SMALI}" << 'PYEOF'
import sys, re

smali_path = sys.argv[1]
with open(smali_path, 'r') as f:
    content = f.read()

# Patch deviceNeedsNoPostProcessWorkaround() to always return false.
# On NVIDIA devices this sets "no-post-process"=1 on the decoder MediaFormat,
# which may cause ClearVR to select a lower quality tile tier.
pattern = (
    r'\.method public static deviceNeedsNoPostProcessWorkaround\(\)Z'
    r'.*?'
    r'\.end method'
)

replacement = """.method public static deviceNeedsNoPostProcessWorkaround()Z
    .locals 1

    const/4 v0, 0x0

    return v0
.end method"""

content, count = re.subn(pattern, replacement, content, flags=re.DOTALL)

if count == 0:
    print("WARNING: deviceNeedsNoPostProcessWorkaround not found, skipping")
else:
    print(f"Patched deviceNeedsNoPostProcessWorkaround → always false")

with open(smali_path, 'w') as f:
    f.write(content)
PYEOF

    [[ $? -eq 0 ]] || die "NVIDIA workaround patch failed"
    ok "NVIDIA workaround patch applied"
else
    warn "Quirks.smali not found, skipping NVIDIA workaround patch"
fi

# NOTE: the old opt-in F1TV_DIRECT_TO_VIEW patch (RenderAPIConfig.getNRPTextureBlitMode)
# was removed. ClearVR SDK ≥ SP164 (F1TV 3.0.49.x) no longer has an app-level
# blit-mode switch: the core now picks DIRECT vs GL rendering per view from the
# surface capabilities the SDK reports. We feed it honest capabilities instead —
# see "Surface HDR capability" below.

# ─── Force 4K display detection (lifts the 1.5x resolution cap) ─────────────
#
# Tiledmedia caps streaming resolution at ~1.5x the display size it detects.
# On NVIDIA Shield (and similar) the SDK reads the 1080p UI surface, so it caps
# tiles at 2880x1620 instead of 3840x2160 — the "can only select up to
# 2880x1620" symptom (issue #9). Force getDefaultDisplaySize() to report a
# 3840x2160 panel so the cap allows full 2160p.

info "Searching for TrueTVDisplaySizeHelper.smali..."
TRUE_TV_HELPER="$(find "${DECOMPILED}" -name 'TrueTVDisplaySizeHelper.smali' -path '*/tiledmedia/*' -print -quit)"
if [[ -n "${TRUE_TV_HELPER}" ]]; then
    ok "Found: ${TRUE_TV_HELPER#${WORKDIR}/}"
    info "Forcing display size to 3840x2160..."
    python3 - "${TRUE_TV_HELPER}" << 'PYEOF'
import sys, re

path = sys.argv[1]
with open(path, 'r') as f:
    content = f.read()

# Replace getDefaultDisplaySize() body with a hardcoded 3840x2160 Point.
# Preserve its modifiers and support both Context- and Activity-based SDK versions.
# 0xf00 = 3840, 0x870 = 2160. Result is also cached in trueDisplaySize.
pattern = (
    r'(?P<declaration>\.method [^\n]*\bgetDefaultDisplaySize\(Landroid/(?:app/Activity|content/Context);\)Landroid/graphics/Point;)'
    r'.*?'
    r'\.end method'
)
replacement = r"""\g<declaration>
    .locals 3

    # UHD Patch: always report a 3840x2160 panel
    new-instance v0, Landroid/graphics/Point;

    const/16 v1, 0xf00

    const/16 v2, 0x870

    invoke-direct {v0, v1, v2}, Landroid/graphics/Point;-><init>(II)V

    sput-object v0, Lcom/tiledmedia/clearvrview/TrueTVDisplaySizeHelper;->trueDisplaySize:Landroid/graphics/Point;

    return-object v0
.end method"""

content, count = re.subn(pattern, replacement, content, flags=re.DOTALL)
if count == 0:
    print("ERROR: getDefaultDisplaySize not found", file=sys.stderr)
    sys.exit(1)

with open(path, 'w') as f:
    f.write(content)
print(f"Patched getDefaultDisplaySize -> 3840x2160")
PYEOF

    [[ $? -eq 0 ]] || die "4K display patch failed"
    ok "4K display detection patch applied"
else
    warn "TrueTVDisplaySizeHelper.smali not found, skipping 4K display patch"
fi

# ─── HDR advertise + real EGL probes (default ON — required for the 2160p tier) ─
#
# F1TV only serves the 2160p tier inside the HDR manifest; SDR is hard-capped at
# 1620p server-side. ClearVR reports which HDR transfer functions it can render
# to the F1TV backend via DeviceParameters -> addEglSupportedHDRTypes(PQ/HLG),
# and that call is gated SOLELY on EGLRenderTarget.getIsBt2020HlgExtensionSupported().
# Most Android TV GPUs (NVIDIA Shield included) do not expose the EGL BT2020 HLG
# colorspace extension, so unpatched the SDK reports "no EGL HDR" and the backend
# withholds EVERY 2160p tier. Forcing that method true makes the 2160p HDR tier
# be offered — this is REQUIRED for 4K.
#
# The forced answer must NOT leak into the render path though, so the original
# probe is preserved under new names and used by the patches below to pick the
# right path per device at runtime:
#   uhdRealHlgSupported()  — the stock HLG probe (EGL_EXT_gl_colorspace_bt2020_hlg)
#   uhdRealPqSupported()   — raw PQ probe (EGL_EXT_gl_colorspace_bt2020_pq), with
#                            no API-level gate (stock gates PQ on API 33+, which
#                            wrongly excludes the Shield on Android 11)
# Set F1TV_HLG_BYPASS=0 to skip (the 2160p tier will then NOT be offered).

if [[ "${F1TV_HLG_BYPASS:-1}" != "0" ]]; then
    info "Patching EGL HDR advertise + adding real HLG/PQ probes (required for the 2160p tier)..."
    EGL_RENDER="$(find "${DECOMPILED}" -name 'EGLRenderTarget.smali' -path '*/tiledmedia/*' -print -quit)"
    [[ -n "${EGL_RENDER}" ]] || die "EGLRenderTarget.smali not found — cannot unlock the 2160p tier"
    ok "Found: ${EGL_RENDER#${WORKDIR}/}"
    if ! python3 - "${EGL_RENDER}" << 'PYEOF'
import sys, re

path = sys.argv[1]
with open(path) as f:
    content = f.read()

C = 'Lcom/tiledmedia/clearvrview/EGLRenderTarget;'

# 1. Keep the stock HLG probe, renamed to uhdRealHlgSupported().
pattern = r'\.method public static getIsBt2020HlgExtensionSupported\(\)Z\n(?P<body>.*?)\.end method'
m = re.search(pattern, content, flags=re.DOTALL)
if not m:
    print("ERROR: getIsBt2020HlgExtensionSupported not found", file=sys.stderr)
    sys.exit(1)
body = m.group('body')
if 'EGL_EXT_gl_colorspace_bt2020_hlg' not in body or '_getIsExtensionSupported' not in body:
    print("ERROR: getIsBt2020HlgExtensionSupported body does not look like the stock EGL probe", file=sys.stderr)
    sys.exit(1)

real_hlg = ".method public static uhdRealHlgSupported()Z\n" + body + ".end method"

# 2. Forced advertise — what DeviceParameters reports to the backend.
forced = """.method public static getIsBt2020HlgExtensionSupported()Z
    .locals 1

    # UHD Patch: always advertise HLG so the 2160p (HDR) tier is offered
    const/4 v0, 0x1

    return v0
.end method"""

# 3. Raw PQ probe (cached), no API-level gate.
real_pq = f""".method public static uhdRealPqSupported()Z
    .locals 1

    sget-boolean v0, {C}->uhdPqDetected:Z

    if-nez v0, :cond_0

    const/4 v0, 0x1

    sput-boolean v0, {C}->uhdPqDetected:Z

    const-string v0, "EGL_EXT_gl_colorspace_bt2020_pq"

    invoke-static {{v0}}, {C}->_getIsExtensionSupported(Ljava/lang/String;)Z

    move-result v0

    sput-boolean v0, {C}->uhdPqSupported:Z

    :cond_0
    sget-boolean v0, {C}->uhdPqSupported:Z

    return v0
.end method"""

# 4. "Can this GL surface show HLG content correctly?" — natively, or via the
#    PQ reroute in RenderTargetConfig. Reported to the core as the surface's HLG
#    capability so devices with neither extension are routed off the GL HDR path.
hlg_renderable = f""".method public static uhdSurfaceHlgRenderable()Z
    .locals 1

    invoke-static {{}}, {C}->uhdRealHlgSupported()Z

    move-result v0

    if-eqz v0, :cond_0

    const/4 v0, 0x1

    return v0

    :cond_0
    invoke-static {{}}, {C}->uhdRealPqSupported()Z

    move-result v0

    return v0
.end method"""

content = content[:m.start()] + "\n\n".join([real_hlg, forced, real_pq, hlg_renderable]) + content[m.end():]

# Backing fields for the PQ cache.
anchor = '.field private static _isBt2020PqExtensionSupportedDetected:Z\n'
if anchor not in content:
    print("ERROR: field anchor _isBt2020PqExtensionSupportedDetected not found", file=sys.stderr)
    sys.exit(1)
content = content.replace(anchor, anchor + '\n.field private static uhdPqDetected:Z\n\n.field private static uhdPqSupported:Z\n', 1)

with open(path, 'w') as f:
    f.write(content)
print("getIsBt2020HlgExtensionSupported -> true; added uhdRealHlgSupported/uhdRealPqSupported/uhdSurfaceHlgRenderable")
PYEOF
    then
        die "HDR advertise patch failed"
    fi
    ok "HDR advertise patch applied"
else
    warn "F1TV_HLG_BYPASS=0 — skipping HDR advertise; the 2160p tier will NOT be offered (SDR caps at 1620p)"
fi

# ─── Runtime HLG→PQ reroute (only where the GPU lacks the HLG colorspace) ───
#
# F1TV's 2160p is HLG. On the GL render path ClearVR tags F1 content requireHLG
# and creates an HLG EGL surface. Devices like the NVIDIA Shield expose the EGL
# BT2020 *PQ* colorspace but not the *HLG* one, so that surface creation fails
# and playback drops to SDR 1620p. Rerouting HLG content through the PQ
# colorspace fixes the Shield — but doing it unconditionally (as releases up to
# 3.0.49.4 did) ALSO hits devices that DO support HLG (Homatics, Mi Box, HLG TVs):
# HLG-encoded pixels shown through a PQ-tagged surface come out dark with
# crushed blacks (issue #20).
#
# So decide at runtime, per device:
#   requireHLG()    = _requireHLG && uhdRealHlgSupported()      -> native HLG surface
#   require2020PQ() = _require2020PQ || (_requireHLG && !uhdRealHlgSupported())
#                                                                -> PQ reroute (Shield)
# SDR content (both flags false) is untouched.

if [[ "${F1TV_HLG_BYPASS:-1}" != "0" ]]; then
    info "Patching RenderTargetConfig for a per-device HLG/PQ render path..."
    RTC_SMALI="$(find "${DECOMPILED}" -name 'RenderTargetConfig.smali' -path '*/tiledmedia/*' -print -quit)"
    [[ -n "${RTC_SMALI}" ]] || die "RenderTargetConfig.smali not found"
    ok "Found: ${RTC_SMALI#${WORKDIR}/}"
    if ! python3 - "${RTC_SMALI}" << 'PYEOF'
import sys, re

path = sys.argv[1]
with open(path) as f:
    content = f.read()

C = 'Lcom/tiledmedia/clearvrview/RenderTargetConfig;'
E = 'Lcom/tiledmedia/clearvrview/EGLRenderTarget;'

hlg_new = f""".method public requireHLG()Z
    .locals 1

    # UHD Patch: only ask for an HLG EGL surface when the GPU really has it
    iget-boolean v0, p0, {C}->_requireHLG:Z

    if-nez v0, :cond_0

    const/4 v0, 0x0

    return v0

    :cond_0
    invoke-static {{}}, {E}->uhdRealHlgSupported()Z

    move-result v0

    return v0
.end method"""
content, n1 = re.subn(r'\.method public requireHLG\(\)Z.*?\.end method', hlg_new, content, flags=re.DOTALL)

pq_new = f""".method public require2020PQ()Z
    .locals 2

    # UHD Patch: route HLG content through PQ when the GPU lacks the HLG colorspace
    iget-boolean v0, p0, {C}->_require2020PQ:Z

    if-eqz v0, :cond_0

    const/4 v0, 0x1

    return v0

    :cond_0
    iget-boolean v0, p0, {C}->_requireHLG:Z

    if-nez v0, :cond_1

    const/4 v0, 0x0

    return v0

    :cond_1
    invoke-static {{}}, {E}->uhdRealHlgSupported()Z

    move-result v1

    if-eqz v1, :cond_2

    const/4 v0, 0x0

    :cond_2
    return v0
.end method"""
content, n2 = re.subn(r'\.method public require2020PQ\(\)Z.*?\.end method', pq_new, content, flags=re.DOTALL)

if n1 != 1 or n2 != 1:
    print(f"ERROR: RenderTargetConfig pattern miss (requireHLG={n1}, require2020PQ={n2})", file=sys.stderr)
    sys.exit(1)

with open(path, 'w') as f:
    f.write(content)
print("requireHLG -> HLG && realHlg; require2020PQ -> PQ || (HLG && !realHlg)")
PYEOF
    then
        die "Runtime HLG/PQ reroute patch failed"
    fi
    ok "Runtime HLG/PQ reroute patch applied"
fi

# ─── Surface HDR capability (SDK ≥ SP164): honest answer to the core ─────────
#
# Newer ClearVR SDKs (F1TV 3.0.49.x+) report, per view, whether the GL surface
# can show PQ / HLG (TMViewModel -> DisplayObjectMapping.SurfaceCapabilities) and
# the core picks the render path from that. With getIsBt2020HlgExtensionSupported()
# forced true, every device claimed an HLG-capable GL surface — including
# MediaTek / Amlogic TVs with neither EGL colorspace, which then fail or stutter
# on the GL HDR path (issues #5, #11, #17). Report what we can actually render:
#   HLG-capable surface = real HLG extension OR real PQ extension (via reroute).
# Devices with neither are routed by the core to its non-GL (direct) path, where
# the TV's own video pipeline handles HLG. Older SDKs have no such call: skipped.

TMVM_SMALI="$(find "${DECOMPILED}" -name 'TMViewModel.smali' -path '*/tiledmedia/*' -print -quit)"
if [[ "${F1TV_HLG_BYPASS:-1}" != "0" && -n "${TMVM_SMALI}" ]] \
   && grep -q 'EGLRenderTarget;->getIsBt2020HlgExtensionSupported()Z' "${TMVM_SMALI}"; then
    info "Patching TMViewModel surface HDR capability report..."
    if ! python3 - "${TMVM_SMALI}" << 'PYEOF'
import sys

path = sys.argv[1]
with open(path) as f:
    content = f.read()

old = 'invoke-static {}, Lcom/tiledmedia/clearvrview/EGLRenderTarget;->getIsBt2020HlgExtensionSupported()Z'
new = 'invoke-static {}, Lcom/tiledmedia/clearvrview/EGLRenderTarget;->uhdSurfaceHlgRenderable()Z'
n = content.count(old)
if n != 1:
    print(f"ERROR: expected exactly 1 HLG capability call in TMViewModel, found {n}", file=sys.stderr)
    sys.exit(1)
content = content.replace(old, new, 1)

with open(path, 'w') as f:
    f.write(content)
print("SurfaceCapabilities.supportsHDRHlg -> uhdSurfaceHlgRenderable()")
PYEOF
    then
        die "Surface HDR capability patch failed"
    fi
    ok "Surface HDR capability patch applied"
else
    info "TMViewModel has no surface HDR capability call (older SDK) — nothing to patch"
fi

# ─── Spoof display HDR capability (default ON — the 2160p unlock) ───────────
#
# This is what actually gets 2160p onto the NVIDIA Shield and other HDR10-only
# panels. ClearVR's DeviceParameters.doesDisplaySupport() reads
# Display.getHdrCapabilities().getSupportedHdrTypes() and reports it to the core.
# The core only serves an HDR tier whose type is in BOTH the EGL-supported AND
# the DISPLAY-supported sets. F1's 2160p is HLG (type 3); a panel that reports
# only HDR10 (type 2) makes the core reject HLG upstream and fall back to the SDR
# 1620p tile before any render target is created.
#
# Forcing doesDisplaySupport() -> true makes the core serve the 2160p (HLG) tiles.
# The device's video pipeline then converts HLG to whatever the panel accepts
# (HDR10, or a clean SDR downconvert), the same path YouTube HLG uses on an HDR10
# TV. On genuinely HDR-capable devices this is a no-op. Set F1TV_DISPLAY_HDR_SPOOF=0
# to disable and fall back to stock behaviour (SDR-capable devices cap at 1620p).
if [[ "${F1TV_DISPLAY_HDR_SPOOF:-1}" != "0" ]]; then
    info "Forcing display HDR-type support (unlocks the 2160p tier)..."
    DEVPARAMS="$(find "${DECOMPILED}" -name 'DeviceParameters.smali' -path '*/tiledmedia/*' -print -quit)"
    if [[ -n "${DEVPARAMS}" ]]; then
        ok "Found: ${DEVPARAMS#${WORKDIR}/}"
        python3 - "${DEVPARAMS}" << 'PYEOF'
import sys, re
path = sys.argv[1]
with open(path) as f:
    content = f.read()
new = """.method private static doesDisplaySupport(Landroid/content/Context;I)Z
    .locals 1

    const/4 v0, 0x1

    return v0
.end method"""
content, n = re.subn(r'\.method private static doesDisplaySupport\(Landroid/content/Context;I\)Z.*?\.end method', new, content, flags=re.DOTALL)
if n != 1:
    print(f"ERROR: doesDisplaySupport not found ({n})", file=sys.stderr); sys.exit(1)
with open(path, 'w') as f:
    f.write(content)
print("doesDisplaySupport -> always true (display reports all HDR types)")
PYEOF
        [[ $? -eq 0 ]] || die "Display HDR spoof patch failed"
        ok "Display HDR spoof patch applied"
    else
        warn "DeviceParameters.smali not found, skipping display HDR spoof"
    fi
fi
fi # UHD_PATCHES

# ─── Custom radio audio (opt-in: set F1TV_CUSTOM_AUDIO_URL) ─────────────────
#
# Plays an Icecast/SHOUTcast MP3/AAC radio stream instead of the F1 commentary on
# live sessions, auto-synced to the picture. The player code lives in extension/
# (compiled to an extra classesN.dex); here we only add two hooks:
#   TiledPlayer.<init>                     -> RadioPatch.onPlayerCreated(this, activity)
#   TiledPlayerActivityTv.dispatchKeyEvent -> RadioPatch.onKeyEvent(activity, event)
# Sync: radio delay = (now - wall clock of the frame on screen) + a user adjustment
# that is calibrated once with the remote (MENU/colour key or long-press OK).

RADIO_DEX=""
# The extension (auto-login, device id pin, updater, settings screen) is also built without a
# radio stream: F1TV_EXTENSION=1 with an empty F1TV_CUSTOM_AUDIO_URL gives the "no radio" variant.
EXTENSION_ENABLED=0
[[ -n "${F1TV_CUSTOM_AUDIO_URL:-}" || "${F1TV_EXTENSION:-0}" == "1" ]] && EXTENSION_ENABLED=1
if [[ "${EXTENSION_ENABLED}" == "1" ]]; then
    info "Adding custom radio audio..."
    PATCH_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    RADIO_DEX="${WORKDIR}/radio.dex"
    bash "${PATCH_SCRIPT_DIR}/../extension/build.sh" "${RADIO_DEX}" || die "Custom radio extension build failed"

    python3 - "${DECOMPILED}" << 'PYEOF'
import os, sys, re, pathlib

root = pathlib.Path(sys.argv[1])
IN_CI = bool(os.environ.get('GITHUB_ACTIONS'))

# Every hook target is looked up at its known 3.0.x path first and, if F1TV moved or renamed it,
# found again by what it does (structure, types it uses). Required hooks fail the build loudly;
# optional ones only warn (as a CI annotation), so the radio still ships.

def warn(msg):
    print(f"::warning::{msg}" if IN_CI else f"  WARNING: {msg}")

def die(msg):
    print(f"::error::{msg}" if IN_CI else f"ERROR: {msg}", file=sys.stderr); sys.exit(1)

def known(rel):
    hits = list(root.glob(f"smali*/{rel}"))
    return hits[0] if len(hits) == 1 else None

# Library code never holds F1TV's own screens; skipping it keeps the scans quick and unambiguous.
LIB_PREFIXES = ('android/', 'androidx/', 'kotlin/', 'kotlinx/', 'com/google/', 'com/tiledmedia/',
                'okhttp3/', 'okio/', 'retrofit2/', 'io/', 'org/', 'dagger/', 'javax/', 'com/squareup/',
                'com/bitmovin/', 'com/f1tvpatch/', 'com/newrelic/', 'com/facebook/', 'com/distil/',
                'com/appsflyer/', 'com/adobe/', 'com/amazon/', 'com/conviva/', 'com/datadog/',
                'com/braze/', 'com/onetrust/', 'com/airbnb/', 'com/bumptech/', 'timber/')
_app_smali = None
def app_smali():
    global _app_smali
    if _app_smali is None:
        _app_smali = []
        for d in sorted(root.glob('smali*')):
            for f in d.rglob('*.smali'):
                rel = f.relative_to(d).as_posix()
                if not rel.startswith(LIB_PREFIXES):
                    _app_smali.append(f)
    return _app_smali

def descriptor(text):
    m = re.search(r'^\.class\b[^\n]*?(L[^;\s]+;)', text, re.M)
    return m.group(1) if m else None

def super_of(text):
    m = re.search(r'^\.super (L[^;\s]+;)', text, re.M)
    return m.group(1) if m else None

def simple_name(desc):
    return desc.rstrip(';').rsplit('/', 1)[-1]

def ensure_locals(method, n):
    """Make sure a method has at least n locals (code uses pN names, so this is safe)."""
    m = re.search(r'\.locals (\d+)', method)
    if m and int(m.group(1)) < n:
        method = method.replace(m.group(0), f'.locals {n}', 1)
    return method

ACTIVITY_TYPES = ('Landroidx/appcompat/app/AppCompatActivity;', 'Landroidx/fragment/app/FragmentActivity;',
                  'Landroidx/activity/ComponentActivity;', 'Landroidx/core/app/ComponentActivity;',
                  'Landroid/app/Activity;')
CLEARVR_PLAYER = 'Lcom/tiledmedia/clearvrplayer/TiledmediaPlayer;'

# The ClearVR SDK is what the extension compiles against (third-party, stable names).
# If it changes, fail instead of shipping a build that throws NoSuchMethodError at runtime.
required = {
    'com/tiledmedia/clearvrview/TiledmediaView.smali': [
        '.method public getCurrentTimingReport(Lcom/tiledmedia/clearvrenums/TimingType;)Lcom/tiledmedia/clearvrparameters/TimingReport;',
    ],
    'com/tiledmedia/clearvrparameters/TimingReport.smali': [
        '.method public getIsSuccess()Z',
        '.method public getCurrentPositionInMilliseconds()J',
        '.method public getTimeShiftInMilliseconds()J',
        '.method public isWallclockTimeSourceBased()Z',
    ],
    'com/tiledmedia/clearvrplayer/TiledmediaPlayer.smali': [
        '.method public muteAudio(Z)Z',
        '.method public getIsAudioMuted()Z',
    ],
    'com/tiledmedia/clearvrenums/TimingType.smali': [
        'WALLCLOCK_TIME:Lcom/tiledmedia/clearvrenums/TimingType;',
        'TIMESHIFT:Lcom/tiledmedia/clearvrenums/TimingType;',
    ],
}
for rel, needles in required.items():
    path = known(rel)
    if path is None:
        die(f"ClearVR SDK class {rel} not found")
    text = path.read_text()
    for needle in needles:
        if needle not in text:
            die(f"{rel} lacks {needle}")

# ── Hook 1: end of F1TV's player constructor -> RadioPatch.onPlayerCreated(player, activity) ──
# 3.0.x: com/avs/f1/ui/tiledmediaplayer/TiledPlayer. Otherwise: the app class that takes an
# Activity in its constructor and drives a ClearVR TiledmediaPlayer.
CTOR_RE = re.compile(r'^\.method (?![^\n]*\bsynthetic\b)[^\n]*\bconstructor <init>\((L[^;]+;)[^)]*\)V\n.*?^\.end method', re.M | re.S)

def player_ctors(text):
    return [m for m in CTOR_RE.finditer(text) if m.group(1) in ACTIVITY_TYPES]

player_path = known('com/avs/f1/ui/tiledmediaplayer/TiledPlayer.smali')
if player_path is None or not player_ctors(player_path.read_text()):
    candidates = []
    for f in app_smali():
        text = f.read_text()
        if CLEARVR_PLAYER in text and player_ctors(text):
            candidates.append((f, text))
    if len(candidates) > 1:
        candidates = [c for c in candidates if 'player' in simple_name(descriptor(c[1]) or '').lower()] or candidates
    if len(candidates) != 1:
        die(f"F1TV player class not found (candidates: {[str(c[0].relative_to(root)) for c in candidates]})")
    player_path = candidates[0][0]
    print(f"  Player class found by structure: {player_path.relative_to(root)}")

content = player_path.read_text()
player_desc = descriptor(content)
# The activity: a field of an Activity type (safe at any point), else the first constructor argument
activity_field = None
for m in re.finditer(r'^\.field (?!.*\bstatic\b)[^\n]*? ([\w$]+):(L[^;]+;)', content, re.M):
    if m.group(2) in ACTIVITY_TYPES:
        activity_field = (m.group(1), m.group(2))
        break
hooked_ctors = 0
for m in player_ctors(content):
    ctor = m.group(0)
    # A constructor that delegates to another one of this class is covered by that one
    if re.search(r'invoke-direct(?:/range)? \{p0[^}]*\}, ' + re.escape(player_desc) + r'-><init>', ctor):
        continue
    if activity_field:
        load = f"    iget-object v0, p0, {player_desc}->{activity_field[0]}:{activity_field[1]}\n\n"
        reg = 'v0'
    else:
        load, reg = '', 'p1'
    hooked = ensure_locals(ctor, 1).replace('    return-void', f"""    # Custom radio patch
{load}    invoke-static {{p0, {reg}}}, Lcom/f1tvpatch/radio/RadioPatch;->onPlayerCreated(Ljava/lang/Object;Landroid/app/Activity;)V

    return-void""")
    content = content.replace(ctor, hooked)
    hooked_ctors += 1
if hooked_ctors == 0:
    die(f"no usable constructor in {player_path.relative_to(root)}")
player_path.write_text(content)
print(f"  Hooked {simple_name(player_desc)}.<init> ({hooked_ctors}x)")

# ── Hook 2: player activity's dispatchKeyEvent -> RadioPatch.onKeyEvent (bar/panel keys) ──
# 3.0.x: TiledPlayerActivityTv. Otherwise: every activity that uses the player class. Extra
# activities are harmless: onKeyEvent ignores any activity the radio is not attached to.
KEY_SIG = 'dispatchKeyEvent(Landroid/view/KeyEvent;)Z'
KEY_HOOK = """
    # Custom radio patch
    invoke-static {p0, p1}, Lcom/f1tvpatch/radio/RadioPatch;->onKeyEvent(Landroid/app/Activity;Landroid/view/KeyEvent;)Z

    move-result v0

    if-eqz v0, :f1radio_not_consumed

    const/4 v0, 0x1

    return v0

    :f1radio_not_consumed
"""

def hook_key_events(path):
    text = path.read_text()
    if 'RadioPatch;->onKeyEvent' in text:
        return True
    m = re.search(r'^\.method public (?:final )?' + re.escape(KEY_SIG) + r'\n.*?^\.end method', text, re.M | re.S)
    if m:
        method = ensure_locals(m.group(0), 1)
        method, n = re.subn(r'(\.locals \d+\n)', lambda mm: mm.group(1) + KEY_HOOK, method, count=1)
        if n != 1:
            return False
        text = text.replace(m.group(0), method)
    else:
        sup = super_of(text)
        if not sup:
            return False
        text += f"""
.method public {KEY_SIG}
    .locals 1
{KEY_HOOK}
    invoke-super {{p0, p1}}, {sup}->{KEY_SIG}

    move-result v0

    return v0
.end method
"""
    path.write_text(text)
    return True

key_targets = []
known_activity = known('com/avs/f1/ui/tiledmediaplayer/TiledPlayerActivityTv.smali')
if known_activity is not None:
    key_targets.append(known_activity)
else:
    for f in app_smali():
        if f == player_path:
            continue
        text = f.read_text()
        sup = super_of(text) or ''
        if player_desc in text and (sup in ACTIVITY_TYPES or sup.endswith('Activity;')) and '.class public' in text \
                and ' abstract ' not in text.split('\n', 1)[0]:
            key_targets.append(f)
    print(f"  Player activities found by structure: {[str(f.relative_to(root)) for f in key_targets]}")
hooked_keys = [f for f in key_targets if hook_key_events(f)]
if not hooked_keys:
    die("no player activity to hook dispatchKeyEvent in")
for f in hooked_keys:
    print(f"  Hooked {f.stem}.dispatchKeyEvent")

# ── Hook 3: ClearVR's audio output, so the F1 audio can be matched against the radio's circuit ──
# sound (acoustic sync). Optional: without it the radio still syncs on the video clock.
# Found by signature across all of ClearVR (com/tiledmedia), so it survives class renames
# between F1TV versions. Each AudioTrack.write overload maps to the AudioTap method with the
# same parameters plus the track first.
WRITE_OVERLOADS = {
    'Ljava/nio/ByteBuffer;II': 4,
    '[BII': 4,
    '[SII': 4,
    '[FIII': 5,
}
hooked_writes = 0
for smali in root.glob('smali*/com/tiledmedia/**/*.smali'):
    text = smali.read_text()
    if 'Landroid/media/AudioTrack;->write(' not in text:
        continue
    new_text = text
    for params, count in WRITE_OVERLOADS.items():
        regs = ', '.join([r'([vp]\d+)'] * count)
        pattern = r'invoke-virtual \{' + regs + r'\}, Landroid/media/AudioTrack;->write\(' + re.escape(params) + r'\)I'
        replacement = ('invoke-static {' + ', '.join(f'\\{i + 1}' for i in range(count)) + '}, '
                       'Lcom/f1tvpatch/radio/AudioTap;->write(Landroid/media/AudioTrack;' + params + ')I')
        new_text, n = re.subn(pattern, replacement, new_text)
        hooked_writes += n
    if new_text != text:
        smali.write_text(new_text)
        print(f"  Hooked AudioTrack.write in {smali.relative_to(root)} (acoustic sync)")
if hooked_writes == 0:
    warn("no ClearVR AudioTrack.write call found; acoustic sync unavailable")

# ── Hook 3b (diagnostic builds, F1TV_CRYPTO_PROBE=1): log how ClearVR hands protected samples to the
# decoder (sample layout, IV, pattern, flags), to compare with another player on the same TV.
# The call itself is passed on unchanged.
if os.environ.get('F1TV_CRYPTO_PROBE', '0') == '1':
    probed = 0
    QUEUE_RE = re.compile(r'invoke-virtual(/range)? (\{[^}]+\}), Landroid/media/MediaCodec;->queueSecureInputBuffer'
                          r'\(IILandroid/media/MediaCodec\$CryptoInfo;JI\)V')
    for smali in root.glob('smali*/com/tiledmedia/**/*.smali'):
        text = smali.read_text()
        if 'queueSecureInputBuffer' not in text:
            continue
        new_text, n = QUEUE_RE.subn(
            lambda m: 'invoke-static' + (m.group(1) or '') + ' ' + m.group(2) + ', Lcom/f1tvpatch/radio/CryptoProbe;->'
                      'queueSecureInputBuffer(Landroid/media/MediaCodec;IILandroid/media/MediaCodec$CryptoInfo;JI)V',
            text)
        if n:
            smali.write_text(new_text)
            probed += n
            print(f"  Probing queueSecureInputBuffer in {smali.relative_to(root)} ({n})")
    if probed == 0:
        warn("F1TV_CRYPTO_PROBE=1 but no queueSecureInputBuffer call found")

# (Settings: no hook. The extension adds a "Grand Prix Radio" button to F1TV's settings page by
#  watching the layout for its button ids at runtime; see TvSettingsEntry.java.)

# ── Hook 5: app launch -> Launch.onLaunch (diagnostic logs, in-app updater). Optional. ──
# 3.0.x: SplashActivity. Otherwise: the launcher activity named in the manifest.
ONCREATE_SUPER_RE = re.compile(r'invoke-super \{p0, ([pv]\d+)\}, (L[^;]+;)->onCreate\(Landroid/os/Bundle;\)V')

def launcher_activity_path():
    manifest = (root / 'AndroidManifest.xml').read_text()
    package = re.search(r'<manifest[^>]*\bpackage="([^"]+)"', manifest).group(1)
    blocks = re.findall(r'<activity(?:-alias)?\b[^>]*>.*?</activity(?:-alias)?>', manifest, re.S)
    for category in ('android.intent.category.LEANBACK_LAUNCHER', 'android.intent.category.LAUNCHER'):
        for block in blocks:
            if category not in block:
                continue
            target = re.search(r'android:targetActivity="([^"]+)"', block) or re.search(r'android:name="([^"]+)"', block)
            name = target.group(1)
            if name.startswith('.'):
                name = package + name
            path = known(name.replace('.', '/') + '.smali')
            if path is not None:
                return path
    return None

if True:  # always: the launch hook also carries diagnostic logs and auto-login
    candidates = [p for p in (known('com/avs/f1/ui/splash/SplashActivity.smali'), launcher_activity_path()) if p is not None]
    hooked_updater = False
    for path in candidates:
        content = path.read_text()
        m = re.search(r'^\.method (?:public|protected) (?:final )?onCreate\(Landroid/os/Bundle;\)V\n.*?^\.end method', content, re.M | re.S)
        calls = ONCREATE_SUPER_RE.findall(m.group(0)) if m else []
        if len(calls) != 1:
            continue
        method = ONCREATE_SUPER_RE.sub(lambda mm: mm.group(0) + '''

    invoke-static {p0}, Lcom/f1tvpatch/radio/Launch;->onLaunch(Landroid/app/Activity;)V''', m.group(0), count=1)
        path.write_text(content.replace(m.group(0), method))
        if os.environ.get('F1TV_UPDATE_REPO'):
            manifest_path = root / 'AndroidManifest.xml'
            text = manifest_path.read_text()
            permission = '<uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES"/>'
            if permission not in text:
                text = text.replace('<uses-permission ', permission + '\n    <uses-permission ', 1)
                manifest_path.write_text(text)
        print(f"  Hooked {path.stem}.onCreate (launch: diagnostic logs, auto-login, updater)")
        hooked_updater = True
        break
    if not hooked_updater:
        warn("no launch activity onCreate to hook; no in-app updater / diagnostic logs in this build")

# ── Hook 6: F1TV's authentication states -> AutoLogin (log back in when the session is dropped) ──
# 3.0.x: AuthenticationUseCaseImpl.onNextState(event). Otherwise: the app class that implements
# performLogin(String, String) + performSilentLogin(), and its private one-argument method that
# publishes the state event (calls a processor's onNext). Optional.
AUTH_KNOWN = 'com/avs/f1/interactors/authentication/AuthenticationUseCaseImpl.smali'
STATE_METHOD_RE = re.compile(r'^\.method private (?:final )?(\w+)\((L[^;]+;)\)V\n.*?^\.end method', re.M | re.S)

def auth_state_method(text):
    named = [m for m in STATE_METHOD_RE.finditer(text) if m.group(1) == 'onNextState']
    if named:
        return named[0]
    publishers = [m for m in STATE_METHOD_RE.finditer(text) if '->onNext(Ljava/lang/Object;)V' in m.group(0)]
    return publishers[0] if len(publishers) == 1 else None

auth_path = known(AUTH_KNOWN)
if auth_path is None or auth_state_method(auth_path.read_text()) is None:
    found = []
    for f in app_smali():
        text = f.read_text()
        if ('.method public performLogin(Ljava/lang/String;Ljava/lang/String;)V' in text
                and '.method public performSilentLogin()V' in text and auth_state_method(text)):
            found.append(f)
    auth_path = found[0] if len(found) == 1 else None
    if auth_path is not None:
        print(f"  Authentication class found by structure: {auth_path.relative_to(root)}")
if auth_path is not None:
    content = auth_path.read_text()
    m = auth_state_method(content)
    method = m.group(0)
    hooked, n = re.subn(r'(\.locals \d+\n)', lambda mm: mm.group(1) + '''
    invoke-static {p0, p1}, Lcom/f1tvpatch/radio/AutoLogin;->onAuthState(Ljava/lang/Object;Ljava/lang/Object;)V
''', method, count=1)
    if n == 1:
        auth_path.write_text(content.replace(method, hooked))
        print(f"  Hooked {auth_path.stem}.{m.group(1)} (auto-login)")
    else:
        warn("authentication state method has no .locals; no auto-login")
else:
    warn("F1TV authentication class not found; no auto-login")

# ── Hook 7: F1TV's device id (ANDROID_ID) -> DeviceId (pinned, so the account never sees a "new" ──
# device after a key change or reinstall). Found wherever F1TV's own code reads Settings.Secure
# "android_id"; in the Application class the pin is stored, elsewhere the pinned value is reused.
ANDROID_ID_RE = re.compile(
    r'(const-string(?:/jumbo)? (?P<key>[vp]\d+), "android_id"\n(?:(?!\.end method).)*?'
    r'invoke-static \{[vp]\d+, (?P=key)\}, Landroid/provider/Settings\$Secure;->getString\(Landroid/content/ContentResolver;Ljava/lang/String;\)Ljava/lang/String;\n\s*'
    r'move-result-object (?P<out>[vp]\d+)\n)', re.S)
METHOD_RE = re.compile(r'^\.method [^\n]*\n.*?^\.end method', re.M | re.S)
pinned_sites = 0
for f in app_smali():
    text = f.read_text()
    if '"android_id"' not in text:
        continue
    is_app = 'Application;' in (super_of(text) or '')
    new_text = text
    for method in METHOD_RE.findall(text):
        if '"android_id"' not in method:
            continue
        instance = ' static ' not in method.split('\n', 1)[0] + ' '
        def repl(mm):
            out = mm.group('out')
            if is_app and instance:
                call = f"invoke-static {{p0, {out}}}, Lcom/f1tvpatch/radio/DeviceId;->pin(Landroid/content/Context;Ljava/lang/String;)Ljava/lang/String;"
            else:
                call = f"invoke-static {{{out}}}, Lcom/f1tvpatch/radio/DeviceId;->pinned(Ljava/lang/String;)Ljava/lang/String;"
            return mm.group(1) + f"\n    {call}\n\n    move-result-object {out}\n"
        hooked, n = ANDROID_ID_RE.subn(repl, method)
        if n:
            new_text = new_text.replace(method, hooked)
            pinned_sites += n
    if new_text != text:
        f.write_text(new_text)
        print(f"  Hooked ANDROID_ID read in {f.stem} (device id pin)")
if pinned_sites == 0:
    warn("F1TV's ANDROID_ID read not found; device id not pinned")

# The adb entry point for the auto-login account (scripts/set_login.sh). Only the adb shell and the
# system hold android.permission.DUMP, so no other app can send it.
manifest_path = root / 'AndroidManifest.xml'
text = manifest_path.read_text()
if 'com.f1tvpatch.radio.LoginReceiver' not in text and '</application>' in text:
    receiver = ('<receiver android:name="com.f1tvpatch.radio.LoginReceiver" android:exported="true" '
                'android:permission="android.permission.DUMP">'
                '<intent-filter><action android:name="com.f1tvpatch.SET_LOGIN"/></intent-filter></receiver>')
    manifest_path.write_text(text.replace('</application>', receiver + '</application>', 1))
    print("  Added LoginReceiver (adb: scripts/set_login.sh)")
text = manifest_path.read_text()
if 'com.f1tvpatch.radio.PatchSettingsActivity' not in text and '</application>' in text:
    activity = ('<activity android:name="com.f1tvpatch.radio.PatchSettingsActivity" android:exported="false" '
                'android:theme="@android:style/Theme.Material.NoActionBar.Fullscreen" '
                'android:configChanges="keyboard|keyboardHidden|navigation|orientation|screenSize"/>')
    manifest_path.write_text(text.replace('</application>', activity + '</application>', 1))
    print("  Added PatchSettingsActivity (Grand Prix Radio settings screen)")
PYEOF
    ok "Custom radio hooks applied (dex is injected after rebuild)"
else
    info "F1TV_CUSTOM_AUDIO_URL not set (and F1TV_EXTENSION!=1), skipping the patch extension"
fi

# ─── Decoder max-resolution hint (default ON) ────────────────────────────────
#
# ClearVR configures the video decoder at the FIRST tile size it receives
# (e.g. 960x544) with no max size, and relies on the decoder reallocating when
# the stream ramps to 3840x2176 (seen on the Shield: "Over-riding the width:
# 960 with max-width: 1920", then an OMX port reconfigure to 3840x2176).
# Tegra copes. MediaTek decoders must re-acquire a 4K secure decoder instance
# mid-stream and fail: "acquireVdecResource: resource: [3840, 2176, ...] not
# enough, recliam and waitresource" -> TM4014 / flicker (issues #5, #11, #17).
# The standard adaptive-playback fix is to tell MediaCodec up front how large
# the stream can get (KEY_MAX_WIDTH / KEY_MAX_HEIGHT, what ExoPlayer does), so
# the decoder reserves resources for its largest supported resolution once.
# Set F1TV_DECODER_MAX_RES=0 to disable.

if [[ "${F1TV_DECODER_MAX_RES:-1}" != "0" ]]; then
    info "Adding decoder max-width/max-height hint (adaptive playback)..."
    VDB_SMALI="$(find "${DECOMPILED}" -name 'VideoDecoderBridgeShared.smali' -path '*/tiledmedia/clearvrdecoder/*' -print -quit)"
    [[ -n "${VDB_SMALI}" ]] || die "VideoDecoderBridgeShared.smali not found"
    if ! python3 - "${VDB_SMALI}" << 'PYEOF'
import sys, re

path = sys.argv[1]
with open(path) as f:
    content = f.read()

# Inside getMediaFormat(Configuration, Resolution, int): right after
#     const-string v1, "height"
#     invoke-virtual {v0, v1, p1}, MediaFormat.setInteger
# v1/v2 are scratch locals and p1 is dead (reassigned on the next line).
pat = re.compile(
    r'(\.method private static getMediaFormat\(Lcom/tiledmedia/clearvrdecoder/video/VideoDecoderBridgeShared\$Configuration;Lcom/tiledmedia/clearvrdecoder/util/Resolution;I\)Landroid/media/MediaFormat;'
    r'.*?const-string v1, "height"\n\n'
    r'    invoke-virtual \{v0, v1, p1\}, Landroid/media/MediaFormat;->setInteger\(Ljava/lang/String;I\)V\n)',
    re.DOTALL)
m = pat.search(content)
if not m:
    print("ERROR: getMediaFormat height anchor not found", file=sys.stderr); sys.exit(1)

hint = """
    # UHD Patch: adaptive-playback hint -- reserve decoder resources for the
    # largest resolution this decoder supports, so the ramp to 2160p needs no
    # mid-stream reallocation (MediaTek: acquireVdecResource not enough).
    iget-object v1, p0, Lcom/tiledmedia/clearvrdecoder/video/VideoDecoderBridgeShared$Configuration;->decoderCapabilities:Lcom/tiledmedia/clearvrdecoder/util/DecoderCapability;

    if-eqz v1, :uhd_maxres_skip

    invoke-virtual {v1}, Lcom/tiledmedia/clearvrdecoder/util/DecoderCapability;->getMaxSupportedAndValidResolution()Lcom/tiledmedia/clearvrdecoder/util/Resolution;

    move-result-object v1

    if-eqz v1, :uhd_maxres_skip

    invoke-virtual {v1}, Lcom/tiledmedia/clearvrdecoder/util/Resolution;->getWidth()I

    move-result v2

    if-lez v2, :uhd_maxres_skip

    const-string p1, "max-width"

    invoke-virtual {v0, p1, v2}, Landroid/media/MediaFormat;->setInteger(Ljava/lang/String;I)V

    invoke-virtual {v1}, Lcom/tiledmedia/clearvrdecoder/util/Resolution;->getHeight()I

    move-result v2

    const-string p1, "max-height"

    invoke-virtual {v0, p1, v2}, Landroid/media/MediaFormat;->setInteger(Ljava/lang/String;I)V

    :uhd_maxres_skip
"""
content = content[:m.end()] + hint + content[m.end():]
with open(path, 'w') as f:
    f.write(content)
print("getMediaFormat -> max-width/max-height = decoder's largest supported resolution")
PYEOF
    then
        die "Decoder max-resolution hint patch failed"
    fi
    ok "Decoder max-resolution hint applied"
fi

# ─── Opt-in: ClearVR player logs to logcat (F1TV_DEBUG_LOGS=1, dev builds) ──
#
# The F1TV app calls TiledmediaPlayer.setLogConfig(LogConfig.getDisabledConfig()),
# which sets every ClearVR log level to ERROR and routes nothing to the console,
# so logcat never shows what the player/core decided (audio tracks skipped,
# render path chosen, decoder reconfigures, TM40xx causes). For test builds,
# rewrite getDisabledConfig() into an INFO-level console config so
# scripts/capture_logs.sh actually captures the player. Off by default.

if [[ "${F1TV_DEBUG_LOGS:-0}" == "1" ]]; then
    info "Enabling ClearVR player logs (F1TV_DEBUG_LOGS=1)..."
    LOGCFG_SMALI="$(find "${DECOMPILED}" -name 'LogConfig.smali' -path '*/tiledmedia/clearvrplayer/*' -print -quit)"
    [[ -n "${LOGCFG_SMALI}" ]] || die "LogConfig.smali not found"
    if ! python3 - "${LOGCFG_SMALI}" << 'PYEOF'
import sys, re

path = sys.argv[1]
with open(path) as f:
    content = f.read()

pat = r'(\.method public static getDisabledConfig\(\)Lcom/tiledmedia/clearvrplayer/LogConfig;)(.*?)(\.end method)'
m = re.search(pat, content, flags=re.DOTALL)
if not m:
    print("ERROR: getDisabledConfig not found", file=sys.stderr); sys.exit(1)
body = m.group(2)
n_lvl = body.count('Lcom/tiledmedia/clearvrenums/LogLevel;->ERROR:')
n_bool = body.count('Ljava/lang/Boolean;->FALSE:')
if n_lvl != 1 or n_bool != 1 or 'return-object v0' not in body:
    print(f"ERROR: getDisabledConfig shape unexpected (ERROR={n_lvl}, FALSE={n_bool})", file=sys.stderr); sys.exit(1)
body = body.replace('Lcom/tiledmedia/clearvrenums/LogLevel;->ERROR:', 'Lcom/tiledmedia/clearvrenums/LogLevel;->INFO:', 1)
body = body.replace('Ljava/lang/Boolean;->FALSE:', 'Ljava/lang/Boolean;->TRUE:', 1)
body = body.replace('    return-object v0', """    # UHD Patch (debug logs): INFO level, log to console/logcat
    const/4 v1, 0x1

    invoke-virtual {v0, v1}, Lcom/tiledmedia/clearvrplayer/LogConfig;->setLogToConsole(Z)V

    return-object v0""", 1)
content = content[:m.start(2)] + body + content[m.end(2):]

# getWarningConfig() is the SDK default (ClearVRCoreWrapper.<clinit>) and is what
# actually applies: the app only calls enableLogs()/getDisabledConfig() when the
# hidden "tiled player log upload" diagnostic is on. WARN -> INFO.
pat2 = r'(\.method public static getWarningConfig\(\)Lcom/tiledmedia/clearvrplayer/LogConfig;)(.*?)(\.end method)'
m2 = re.search(pat2, content, flags=re.DOTALL)
if not m2 or m2.group(2).count('Lcom/tiledmedia/clearvrenums/LogLevel;->WARN:') != 1:
    print("ERROR: getWarningConfig shape unexpected", file=sys.stderr); sys.exit(1)
body2 = m2.group(2).replace('Lcom/tiledmedia/clearvrenums/LogLevel;->WARN:', 'Lcom/tiledmedia/clearvrenums/LogLevel;->INFO:', 1)
# The native core writes its log to a file, not to logcat. Point it at the
# app's external files dir (readable with `adb pull`, no root needed) so
# capture_logs.sh can collect it.
new_file = """    # UHD Patch (debug logs): core log file in the app's external files dir
    const-string v1, "/sdcard/Android/data/com.formulaone.production/files"

    new-instance v2, Ljava/io/File;

    invoke-direct {v2, v1}, Ljava/io/File;-><init>(Ljava/lang/String;)V

    invoke-virtual {v2}, Ljava/io/File;->mkdirs()Z

    invoke-virtual {v0, v1}, Lcom/tiledmedia/clearvrplayer/LogConfig;->setFolder(Ljava/lang/String;)V

    const-string v1, "clearvr.tmlog"

    invoke-virtual {v0, v1}, Lcom/tiledmedia/clearvrplayer/LogConfig;->setFileName(Ljava/lang/String;)V

    const-string v1, ""
"""
# apktool emits ".line N" markers between these statements; tolerate them.
pat_file = re.compile(
    r'    const-string v1, ""\n\n'
    r'(?:    \.line \d+\n)?    invoke-virtual \{v0, v1\}, Lcom/tiledmedia/clearvrplayer/LogConfig;->setFileName\(Ljava/lang/String;\)V\n\n'
    r'(?:    \.line \d+\n)?    invoke-virtual \{v0, v1\}, Lcom/tiledmedia/clearvrplayer/LogConfig;->setFolder\(Ljava/lang/String;\)V\n')
body2, k = pat_file.subn(lambda _m: new_file, body2, count=1)
if k != 1:
    print("ERROR: getWarningConfig file/folder lines not found", file=sys.stderr); sys.exit(1)
content = content[:m2.start(2)] + body2 + content[m2.end(2):]

with open(path, 'w') as f:
    f.write(content)
print("getDisabledConfig -> INFO + console; getWarningConfig (default) -> INFO + core log file")
PYEOF
    then
        die "Debug logs patch failed"
    fi

    # The Java SDK (TMLogger) never writes to logcat itself: every message goes
    # into the native core via clearVRCoreLog(). Mirror it to logcat (tag
    # "ClearVR") so decoder configuration, EGL render targets, audio probes and
    # reconfigure decisions show up in `adb logcat` / capture_logs.sh.
    TMLOGGER_SMALI="$(find "${DECOMPILED}" -name 'TMLogger.smali' -path '*/tiledmedia/clearvrhelpers/*' -print -quit)"
    [[ -n "${TMLOGGER_SMALI}" ]] || die "TMLogger.smali not found"
    if ! python3 - "${TMLOGGER_SMALI}" << 'PYEOF'
import sys

path = sys.argv[1]
with open(path) as f:
    content = f.read()

old = '    invoke-static {p1, p0, p2}, Lcom/tiledmedia/clearvrcorewrapper/ClearVRCoreWrapper;->clearVRCoreLog(Ljava/lang/String;Lcom/tiledmedia/clearvrenums/LogComponent;I)V'
n = content.count(old)
if n != 1:
    print(f"ERROR: expected 1 clearVRCoreLog sink call in TMLogger.writeToLog, found {n}", file=sys.stderr); sys.exit(1)
new = """    # UHD Patch (debug logs): mirror the SDK log to logcat
    const-string v0, "ClearVR"

    invoke-static {v0, p1}, Landroid/util/Log;->i(Ljava/lang/String;Ljava/lang/String;)I

""" + old
content = content.replace(old, new, 1)
with open(path, 'w') as f:
    f.write(content)
print("TMLogger.writeToLog -> also Log.i(\"ClearVR\", msg)")
PYEOF
    then
        die "TMLogger logcat mirror patch failed"
    fi
    ok "ClearVR player logs enabled (INFO -> logcat, tag ClearVR / GoLog)"
fi

# ─── Patch version name ─────────────────────────────────────────────────────

info "Patching version name..."

# "-UHD" (UHD patches), "-RADIO" (stock playback + custom radio) or "-PATCHED",
# plus "-dbg" for F1TV_DEBUG_LOGS builds (visible in the app's side menu next to
# the version, so a tester can tell which bundle is installed).
if [[ "${UHD_PATCHES}" != "0" ]]; then
    VER_SUFFIX="-UHD"
elif [[ -n "${F1TV_CUSTOM_AUDIO_URL:-}" ]]; then
    VER_SUFFIX="-RADIO"
elif [[ "${EXTENSION_ENABLED}" == "1" ]]; then
    VER_SUFFIX="-PATCH"
else
    VER_SUFFIX="-PATCHED"
fi
[[ "${F1TV_DEBUG_LOGS:-0}" == "1" ]] && VER_SUFFIX="${VER_SUFFIX}-dbg"

# Patch apktool.yml (manifest versionName)
APKTOOL_YML="${DECOMPILED}/apktool.yml"
if [[ -f "${APKTOOL_YML}" ]]; then
    sed -i "s/\(versionName: .*\)/\1${VER_SUFFIX}/" "${APKTOOL_YML}"
    ok "Manifest versionName updated"
fi

# Patch the in-app version string. R8 inlines BuildConfig.VERSION_NAME, so the
# string shown in the side menu is the const-string in
# TvApplication.getBuildVersionName() (the old BuildConfig sed never matched).
TVAPP_SMALI="$(find "${DECOMPILED}" -name 'TvApplication.smali' -path '*/avs/f1/*' -print -quit)"
if [[ -n "${TVAPP_SMALI}" ]]; then
    if python3 - "${TVAPP_SMALI}" "${VER_SUFFIX}" << 'PYEOF'
import sys, re
path, suffix = sys.argv[1], sys.argv[2]
with open(path) as f:
    content = f.read()
pat = r'(\.method public getBuildVersionName\(\)Ljava/lang/String;.*?const-string(?:/jumbo)? v0, ")([^"]*)(")'
content, n = re.subn(pat, lambda m: m.group(1) + m.group(2) + suffix + m.group(3), content, count=1, flags=re.DOTALL)
if n != 1:
    print("getBuildVersionName const-string not found", file=sys.stderr); sys.exit(1)
with open(path, 'w') as f:
    f.write(content)
PYEOF
    then
        ok "In-app version string updated (${VER_SUFFIX})"
    else
        warn "Could not patch TvApplication.getBuildVersionName — in-app version stays stock"
    fi
else
    warn "TvApplication.smali not found, skipping in-app version patch"
fi

# ─── Self-check: every patch left its marker in the smali ───────────────────
#
# Catches silent pattern misses when F1TV ships a new ClearVR SDK (a miss here
# must fail the build rather than publish a half-patched bundle).
# (No `grep -q` at the end of pipes here: with pipefail, an early exit can kill
# awk with SIGPIPE and turn a hit into a failure.)

info "Verifying patched smali..."
VERIFY_FAILED=0
verify_marker() {   # <file-glob-name> <path-filter> <grep -E pattern> <description>
    local f
    f="$(find "${DECOMPILED}" -name "$1" -path "$2" -print -quit)"
    if [[ -z "${f}" ]]; then
        warn "  MISSING FILE: $1 ($4)"; VERIFY_FAILED=1; return
    fi
    if grep -qE -- "$3" "${f}"; then
        ok "  $4"
    else
        warn "  NOT APPLIED: $4"; VERIFY_FAILED=1
    fi
}
verify_marker 'DiagnosticsPreferenceManagerImpl.smali' '*' 'Diagnostics patch: always return true' 'quality selector enabled'
# F1TV_UHD_PATCHES=0 builds skip the UHD unlock patches on purpose; only check them when applied.
if [[ "${UHD_PATCHES}" != "0" ]]; then
if f="$(find "${DECOMPILED}" -name 'DeviceSupportImpl.smali' -path '*/tiledmediaplayer/*' -print -quit)"; then
    n="$(awk '/\.method private final validate(TmSdkSupport|LowRamDeviceSupport|ApiLevelSupport|IsUhdSupportedDevice)\(/,/\.end method/' "${f}" | grep -c 'const/4 p1, 0x0' || true)"
    if [[ "${n}" == "4" ]]; then ok "  UHD validators stubbed (4/4)"; else warn "  NOT APPLIED: UHD validators ($n/4)"; VERIFY_FAILED=1; fi
fi
verify_marker 'DecoderCapability.smali'   '*/tiledmedia/*' 'const/16 v2, 0x10'                         'decoder tile capability spoof'
verify_marker 'TrueTVDisplaySizeHelper.smali' '*/tiledmedia/*' 'UHD Patch: always report a 3840x2160' '4K display size'
if [[ "${F1TV_HLG_BYPASS:-1}" != "0" ]]; then
    verify_marker 'EGLRenderTarget.smali'    '*/tiledmedia/*' 'UHD Patch: always advertise HLG'          'HDR advertise'
    verify_marker 'EGLRenderTarget.smali'    '*/tiledmedia/*' '^\.method public static uhdRealHlgSupported\(\)Z' 'real HLG probe'
    verify_marker 'EGLRenderTarget.smali'    '*/tiledmedia/*' '^\.method public static uhdRealPqSupported\(\)Z'  'real PQ probe'
    verify_marker 'RenderTargetConfig.smali' '*/tiledmedia/*' 'uhdRealHlgSupported'                      'runtime HLG/PQ reroute'
    if [[ -n "${TMVM_SMALI:-}" ]] && grep -qE 'uhdSurfaceHlgRenderable|getIsBt2020HlgExtensionSupported' "${TMVM_SMALI}"; then
        verify_marker 'TMViewModel.smali'    '*/tiledmedia/*' 'uhdSurfaceHlgRenderable'                  'surface HDR capability report'
    fi
fi
if [[ "${F1TV_DISPLAY_HDR_SPOOF:-1}" != "0" ]]; then
    if f="$(find "${DECOMPILED}" -name 'DeviceParameters.smali' -path '*/tiledmedia/*' -print -quit)"; then
        if awk '/doesDisplaySupport\(Landroid\/content\/Context;I\)Z/,/\.end method/' "${f}" | grep 'const/4 v0, 0x1' >/dev/null; then ok "  display HDR spoof"; else warn "  NOT APPLIED: display HDR spoof"; VERIFY_FAILED=1; fi
    fi
fi
fi # UHD_PATCHES
if [[ "${EXTENSION_ENABLED}" == "1" ]]; then
    # Required radio hooks; the acoustic-sync tap and the settings/updater hooks are optional extras
    # Hook targets may be found by structure in a renamed F1TV, so look for the markers anywhere
    for hook in 'onPlayerCreated:player hook' 'onKeyEvent:key hook'; do
        if grep -rqF -- "RadioPatch;->${hook%%:*}" "${DECOMPILED}"/smali*; then
            ok "  custom radio: ${hook#*:}"
        else
            warn "  NOT APPLIED: custom radio: ${hook#*:}"; VERIFY_FAILED=1
        fi
    done
    if grep -rqE 'AudioTap;->write' "${DECOMPILED}"/smali*/com/tiledmedia 2>/dev/null; then
        ok "  custom radio: acoustic sync audio tap"
    else
        warn "  custom radio: acoustic sync audio tap not applied (radio still syncs on the video clock)"
    fi
    # Optional hooks: a miss only costs that feature
    optional_marker() {   # <marker> <description>
        if grep -rqF -- "$1" "${DECOMPILED}"/smali*; then ok "  $2"; else warn "  $2: not applied (optional)"; fi
    }
    optional_marker 'Launch;->onLaunch' 'launch hook (diagnostic logs, in-app updater)'
    optional_marker 'AutoLogin;->onAuthState' 'auto-login'
    optional_marker 'DeviceId;->pin' 'device id pin'
    if [[ -n "${F1TV_UPDATE_REPO:-}" ]]; then ok "  in-app updater follows ${F1TV_UPDATE_REPO}"; fi
fi
if [[ "${F1TV_DECODER_MAX_RES:-1}" != "0" ]]; then
    verify_marker 'VideoDecoderBridgeShared.smali' '*/tiledmedia/clearvrdecoder/*' 'const-string p1, "max-width"' 'decoder max-resolution hint'
fi
if [[ "${F1TV_DEBUG_LOGS:-0}" == "1" ]]; then
    verify_marker 'LogConfig.smali' '*/tiledmedia/clearvrplayer/*' 'UHD Patch \(debug logs\)' 'ClearVR player logs enabled'
    verify_marker 'TMLogger.smali'  '*/tiledmedia/clearvrhelpers/*' 'const-string v0, "ClearVR"'   'ClearVR log mirrored to logcat'
fi
# The removed model spoof must stay removed: Build.MODEL must still be read in getRequestHeader.
if f="$(find "${DECOMPILED}" -name 'TvApplication.smali' -path '*/avs/f1/*' -print -quit)"; then
    if awk '/\.method public getRequestHeader/,/\.end method/' "${f}" | grep 'Landroid/os/Build;->MODEL' >/dev/null; then ok "  request header untouched (real model)"; else warn "  UNEXPECTED: getRequestHeader no longer reads Build.MODEL"; VERIFY_FAILED=1; fi
fi
[[ "${VERIFY_FAILED}" == "0" ]] || die "Patch verification failed — refusing to build a half-patched bundle"
ok "All patches verified"

# ─── Rebuild with apktool ────────────────────────────────────────────────────

REBUILT="${WORKDIR}/rebuilt"
info "Rebuilding with apktool..."
apktool b -f -o "${REBUILT}/base-rebuilt.apk" "${DECOMPILED}" >/dev/null 2>&1 || die "apktool build failed"
ok "Rebuild complete"

# ─── Inject patched dex into original base.apk ───────────────────────────────

info "Injecting patched dex files into original base.apk..."
PATCHED_BASE="${WORKDIR}/base-patched.apk"
cp "${BASE_APK}" "${PATCHED_BASE}"

mkdir -p "${WORKDIR}/inject_tmp"
(cd "${WORKDIR}/inject_tmp" && unzip -q "${WORKDIR}/rebuilt/base-rebuilt.apk" 'classes*.dex' 'AndroidManifest.xml')

if [[ -n "${RADIO_DEX}" ]]; then
    # Append the custom radio extension as the next classesN.dex (classes.dex counts as 1).
    LAST_DEX="$(cd "${WORKDIR}/inject_tmp" && ls classes*.dex | sed -E 's/classes([0-9]*)\.dex/\1/; s/^$/1/' | sort -n | tail -1)"
    cp "${RADIO_DEX}" "${WORKDIR}/inject_tmp/classes$((LAST_DEX + 1)).dex"
    ok "Custom radio extension added as classes$((LAST_DEX + 1)).dex"
fi

zip -qd "${PATCHED_BASE}" 'META-INF/*' 2>/dev/null || true
zip -qd "${PATCHED_BASE}" 'classes*.dex' 2>/dev/null || true
zip -qd "${PATCHED_BASE}" 'AndroidManifest.xml' 2>/dev/null || true
(cd "${WORKDIR}/inject_tmp" && zip -q -0 "${PATCHED_BASE}" classes*.dex AndroidManifest.xml)

ok "Dex injection complete"

# ─── Collect all APKs ────────────────────────────────────────────────────────

BUNDLE_DIR="${WORKDIR}/bundle"
ALL_APKS=("${PATCHED_BASE}")
while IFS= read -r -d '' split; do
    # Skip the original base APK (already replaced by patched version)
    [[ "$(realpath "${split}")" == "$(realpath "${BASE_APK}")" ]] && continue
    ALL_APKS+=("${split}")
done < <(find "${BUNDLE_DIR}" -maxdepth 1 -name '*.apk' -print0)

info "Found ${#ALL_APKS[@]} APK(s) to process (base + ${#ALL_APKS[@]}-1 splits)"

# ─── ABI sanity check (arm64 needed for reliable 4K on modern TVs) ──────────
# The ClearVR native decoder/renderer ships per-ABI. On an arm64 device the app
# runs whichever native split is installed; a bundle with only armeabi-v7a forces
# ClearVR to run 32-bit, which commonly can't sustain 4K secure HEVC (TM4014 /
# "acquireVdecResource not enough" errors). Warn loudly so v7a-only builds don't
# masquerade as full 4K bundles.
if ! printf '%s\n' "${ALL_APKS[@]}" | grep -q 'arm64_v8a'; then
    warn "No arm64-v8a split in this bundle — ClearVR will run 32-bit on arm64 devices (NVIDIA Shield, etc.)."
    warn "32-bit often can't sustain 4K secure HEVC. For full 4K, build from the Google Play (arm64) source."
else
    ok "arm64-v8a split present (native 64-bit ClearVR — required for reliable 4K)"
fi

# ─── Remove signatures from all splits ───────────────────────────────────────

info "Removing existing signatures..."
for apk in "${ALL_APKS[@]}"; do
    zip -qd "${apk}" 'META-INF/*' 2>/dev/null || true
done
ok "Signatures removed"

# ─── Keystore ─────────────────────────────────────────────────────────────────

KEYSTORE="${KEYSTORE_PATH:-${WORKDIR}/patch.keystore}"
KS_PASS="${KEYSTORE_PASS:-android}"
KEY_ALIAS="${KEYSTORE_ALIAS:-f1tvpatch}"

if [[ ! -f "${KEYSTORE}" ]]; then
    info "Generating signing keystore..."
    keytool -genkeypair \
        -keystore "${KEYSTORE}" \
        -storepass "${KS_PASS}" \
        -keypass "${KS_PASS}" \
        -alias "${KEY_ALIAS}" \
        -keyalg RSA \
        -keysize 2048 \
        -validity 10000 \
        -dname "CN=F1TV UHD Patch,O=f1pipeline,C=US" 2>/dev/null
    ok "Keystore created"
else
    ok "Using provided keystore"
fi

# ─── Zipalign all APKs ───────────────────────────────────────────────────────

ALIGNED_DIR="${WORKDIR}/aligned"
mkdir -p "${ALIGNED_DIR}"

info "Zipaligning APKs..."
zipalign -f 4 "${PATCHED_BASE}" "${ALIGNED_DIR}/base.apk"
ok "Aligned: base.apk"

for apk in "${ALL_APKS[@]}"; do
    name="$(basename "${apk}")"
    [[ "${apk}" == "${PATCHED_BASE}" ]] && continue
    zipalign -f 4 "${apk}" "${ALIGNED_DIR}/${name}"
    ok "Aligned: ${name}"
done

# ─── Sign all APKs ───────────────────────────────────────────────────────────

info "Signing APKs..."

SIGN_ARGS=(
    --ks "${KEYSTORE}"
    --ks-pass "pass:${KS_PASS}"
    --ks-key-alias "${KEY_ALIAS}"
    --key-pass "pass:${KS_PASS}"
)

for apk in "${ALIGNED_DIR}"/*.apk; do
    apksigner sign "${SIGN_ARGS[@]}" "${apk}"
    ok "Signed: $(basename "${apk}")"
done

# ─── Package output ──────────────────────────────────────────────────────────

# Copy aligned/signed APKs to output
info "Copying patched APKs to output..."
cp "${ALIGNED_DIR}"/*.apk "${OUTPUT_DIR}/"

# Also copy info.json if it exists (useful for metadata)
[[ -f "${INFO_JSON}" ]] && cp "${INFO_JSON}" "${OUTPUT_DIR}/"

# Create a .apkm bundle (zip of all APKs + info.json)
APKM_OUTPUT="${OUTPUT_DIR}/f1tv-uhd-patched.apkm"
(cd "${OUTPUT_DIR}" && zip -q "${APKM_OUTPUT}" *.apk info.json 2>/dev/null || zip -q "${APKM_OUTPUT}" *.apk)
ok "Created patched bundle: ${APKM_OUTPUT}"

# ─── Universal APK (all splits merged into one installable .apk) ────────────
#
# One .apk with every ABI/language/density split in the bundle merged in, so it
# installs with a plain `adb install`, a file manager or an updater app such as
# Obtainium — no split-APK installer needed. Android picks the right native libs at
# install time. Needs an APKEditor jar (APKEDITOR_JAR); set F1TV_UNIVERSAL_APK=0 to skip.
UNIVERSAL_OUTPUT=""
if [[ "${F1TV_UNIVERSAL_APK:-1}" != "0" ]]; then
    if [[ -n "${APKEDITOR_JAR:-}" && -f "${APKEDITOR_JAR}" ]]; then
        info "Merging all splits into a universal APK..."
        MERGE_IN="${WORKDIR}/merge_in"
        mkdir -p "${MERGE_IN}"
        cp "${ALIGNED_DIR}"/*.apk "${MERGE_IN}/"
        java -jar "${APKEDITOR_JAR}" m -i "${MERGE_IN}" -o "${WORKDIR}/universal-merged.apk" >/dev/null \
            || die "APKEditor merge failed"
        # Drop the signature carried over from base.apk (keep META-INF/services etc.).
        zip -qd "${WORKDIR}/universal-merged.apk" 'META-INF/*.RSA' 'META-INF/*.DSA' 'META-INF/*.EC' \
            'META-INF/*.SF' 'META-INF/MANIFEST.MF' 2>/dev/null || true
        UNIVERSAL_OUTPUT="${OUTPUT_DIR}/f1tv-patched-universal.apk"
        zipalign -f 4 "${WORKDIR}/universal-merged.apk" "${UNIVERSAL_OUTPUT}"
        apksigner sign "${SIGN_ARGS[@]}" "${UNIVERSAL_OUTPUT}"
        ok "Created universal APK: ${UNIVERSAL_OUTPUT}"
        if ! printf '%s\n' "${ALL_APKS[@]}" | grep -q 'arm64_v8a'; then
            warn "Universal APK has no arm64-v8a libs (source bundle lacked them); arm64 devices run it 32-bit."
        fi
    else
        warn "APKEDITOR_JAR not set — skipping universal APK (bundle output only)"
    fi
fi

# ─── Done ─────────────────────────────────────────────────────────────────────

echo ""
ok "======================================"
ok "  F1TV UHD patch complete!"
ok "======================================"
echo ""
info "Output directory: ${OUTPUT_DIR}"
info "Patched bundle:   ${APKM_OUTPUT}"
if [[ -n "${UNIVERSAL_OUTPUT}" ]]; then
    info "Universal APK:    ${UNIVERSAL_OUTPUT}  (adb install -r <file>)"
fi
echo ""
info "To install on your device:"
info "  ./scripts/install.sh ${APKM_OUTPUT} [device-ip:5555]"
