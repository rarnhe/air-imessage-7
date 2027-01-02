#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ge 1 && -n "${1:-}" ]]; then
    REPO_ROOT="$(cd "$1" && pwd)"
else
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
    REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
fi

source <(tr -d '\r' < "${REPO_ROOT}/src/manifest.mk")
CACHE_DIR="${REPO_ROOT}/.theos-cache"

if [[ -z "${THEOS:-}" ]]; then
    if [[ -d "${HOME}/theos" ]]; then
        export THEOS="${HOME}/theos"
    elif [[ -d "/opt/theos" ]]; then
        export THEOS="/opt/theos"
    else
        export THEOS="${HOME}/theos"
    fi
fi

mkdir -p "${HOME}/.local/bin" "${HOME}/.local/lib"

# In WSL2 NAT mode, inherited 127.0.0.1 / localhost proxy variables point to WSL itself rather than Windows
if grep -qiE "microsoft|wsl" /proc/sys/kernel/osrelease 2>/dev/null; then
    for pvar in http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY; do
        pval="${!pvar:-}"
        if [[ "${pval}" == *"127.0.0.1"* ]] || [[ "${pval}" == *"localhost"* ]]; then
            unset "${pvar}" || true
        fi
    done
fi

# Ubuntu 22.04 / 24.04 WSL2 compatibility shim: prebuilt libLLVM-10.so requires libtinfo.so.5 (NCURSES_TINFO_5.0.19991023)
if ! ldconfig -p 2>/dev/null | grep -q "libtinfo\.so\.5" && [[ ! -s "${HOME}/.local/lib/libtinfo.so.5" ]]; then
    tinfo_tmp="$(mktemp -d)"
    cat > "${tinfo_tmp}/tinfo5.c" << 'CEOF'
int setupterm(const char *term, int filedes, int *errret) { (void)term; (void)filedes; if (errret) *errret = 1; return 0; }
int tigetnum(const char *capname) { (void)capname; return 8; }
void *set_curterm(void *nterm) { return nterm; }
int del_curterm(void *oterm) { (void)oterm; return 0; }
CEOF
    cat > "${tinfo_tmp}/tinfo5.map" << 'MEOF'
NCURSES_TINFO_5.0.19991023 {
  global:
    setupterm;
    tigetnum;
    set_curterm;
    del_curterm;
  local:
    *;
};
MEOF
    sys_cc=""
    for cand in /usr/bin/gcc /usr/bin/cc /usr/bin/clang; do
        if [[ -x "${cand}" ]]; then
            sys_cc="${cand}"
            break
        fi
    done
    if [[ -n "${sys_cc}" ]]; then
        PATH="/usr/bin:/bin" "${sys_cc}" -B/usr/bin -shared -fPIC -O2 "${tinfo_tmp}/tinfo5.c" \
            -Wl,--version-script="${tinfo_tmp}/tinfo5.map" \
            -Wl,-soname,libtinfo.so.5 \
            -o "${HOME}/.local/lib/libtinfo.so.5"
    fi
    rm -rf "${tinfo_tmp}"
fi

export LD_LIBRARY_PATH="${HOME}/.local/lib:${LD_LIBRARY_PATH:-}"
export PATH="${HOME}/.local/bin:${THEOS}/toolchain/linux/iphone/bin:${PATH}"

extract_strip_top() {
    local archive="$1"
    local dest="$2"
    mkdir -p "${dest}"
    tar -xzf "${archive}" -C "${dest}" --strip-components=1
}

# 1. Auto-bootstrap Theos core & vendor submodules from host cache if missing
if [[ ! -f "${THEOS}/makefiles/common.mk" ]] || [[ -z "$(ls -A "${THEOS}/vendor/include" 2>/dev/null || true)" ]] || [[ -z "$(ls -A "${THEOS}/vendor/lib" 2>/dev/null || true)" ]]; then
    if [[ -f "${CACHE_DIR}/theos-master.tar.gz" ]]; then
        echo "[theos] Installing Theos into ${THEOS} from .theos-cache/..."
        mkdir -p "${THEOS}"
        extract_strip_top "${CACHE_DIR}/theos-master.tar.gz" "${THEOS}"
        extract_strip_top "${CACHE_DIR}/theos-headers.tar.gz" "${THEOS}/vendor/include"
        extract_strip_top "${CACHE_DIR}/theos-lib.tar.gz" "${THEOS}/vendor/lib"
        extract_strip_top "${CACHE_DIR}/theos-logos.tar.gz" "${THEOS}/vendor/logos"
        extract_strip_top "${CACHE_DIR}/theos-nic.tar.gz" "${THEOS}/vendor/nic"
        extract_strip_top "${CACHE_DIR}/theos-dm.pl.tar.gz" "${THEOS}/vendor/dm.pl"
    fi
fi

if [[ ! -f "${THEOS}/makefiles/common.mk" ]]; then
    echo "ERROR: Invalid THEOS installation at ${THEOS}. Run 'node scripts/build-ios7.ts' to bootstrap." >&2
    exit 1
fi
if [[ ! -e "${THEOS}/vendor/include/.git" ]]; then
    mkdir -p "${THEOS}/vendor/include/.git"
fi
if [[ ! -e "${THEOS}/vendor/lib/.git" ]]; then
    mkdir -p "${THEOS}/vendor/lib/.git"
fi

# 2. Auto-bootstrap iPhoneOS${SDK_VERSION}.sdk
if [[ ! -d "${THEOS}/sdks/iPhoneOS${SDK_VERSION}.sdk/System/Library/Frameworks/Foundation.framework" ]]; then
    if [[ -f "${CACHE_DIR}/iPhoneOS${SDK_VERSION}.sdk.tar.xz" ]]; then
        echo "[theos] Installing iPhoneOS${SDK_VERSION}.sdk into ${THEOS}/sdks/..."
        mkdir -p "${THEOS}/sdks"
        tar -xJf "${CACHE_DIR}/iPhoneOS${SDK_VERSION}.sdk.tar.xz" -C "${THEOS}/sdks"
    else
        echo "ERROR: iPhoneOS${SDK_VERSION}.sdk missing under ${THEOS}/sdks. Run 'node scripts/build-ios7.ts' to bootstrap." >&2
        exit 1
    fi
fi

# 3. Auto-bootstrap Linux iOS arm64 Clang/ld64 toolchain
if [[ "$(uname -s)" == "Linux" ]]; then
    if [[ ! -x "${THEOS}/toolchain/linux/iphone/bin/arm64-apple-darwin14-ld" ]] && [[ ! -x "${THEOS}/toolchain/linux/iphone/bin/ld" ]]; then
        if [[ -f "${CACHE_DIR}/linux-ios-arm64e-clang-toolchain.tar.lzma" ]]; then
            echo "[theos] Installing Linux iOS arm64 Clang toolchain into ${THEOS}/toolchain/..."
            mkdir -p "${THEOS}/toolchain"
            tar --lzma -xf "${CACHE_DIR}/linux-ios-arm64e-clang-toolchain.tar.lzma" -C "${THEOS}/toolchain"
            if [[ -d "${THEOS}/toolchain/ios-arm64e-clang-toolchain" ]] && [[ ! -d "${THEOS}/toolchain/linux/iphone" ]]; then
                mkdir -p "${THEOS}/toolchain/linux"
                mv "${THEOS}/toolchain/ios-arm64e-clang-toolchain" "${THEOS}/toolchain/linux/iphone"
            fi
        else
            echo "ERROR: Linux iOS Clang toolchain missing under ${THEOS}/toolchain. Run 'node scripts/build-ios7.ts' to bootstrap." >&2
            exit 1
        fi
    fi
fi

# 4. Auto-bootstrap ldid ad-hoc Mach-O code signer
if ! command -v ldid >/dev/null 2>&1; then
    arch="$(uname -m)"
    ldid_src="${CACHE_DIR}/ldid_linux_x86_64"
    if [[ "${arch}" == "aarch64" ]] || [[ "${arch}" == "arm64" ]]; then
        ldid_src="${CACHE_DIR}/ldid_linux_aarch64"
    fi
    if [[ -f "${ldid_src}" ]]; then
        echo "[theos] Installing ldid into ${HOME}/.local/bin/ldid..."
        cp "${ldid_src}" "${HOME}/.local/bin/ldid"
        chmod 0755 "${HOME}/.local/bin/ldid"
    else
        echo "ERROR: ldid not found on PATH or in ${CACHE_DIR}." >&2
        exit 1
    fi
fi

for req_cmd in make zip dpkg-deb od awk; do
    if ! command -v "${req_cmd}" >/dev/null 2>&1; then
        echo "ERROR: Required build tool '${req_cmd}' not found. On Ubuntu/WSL2 run: sudo apt-get update && sudo apt-get install -y make zip unzip dpkg xz-utils" >&2
        exit 1
    fi
done

OUT_DIR="${OUT_DIR:-${REPO_ROOT}/dist}"
BUILD_ROOT="$(mktemp -d /tmp/airimessage7-build.XXXXXX)"
trap 'rm -rf "${BUILD_ROOT}"' EXIT

STAGE_SRC="${BUILD_ROOT}/src"
STAGE_VENDOR="${BUILD_ROOT}/vendor"
mkdir -p "${STAGE_SRC}" "${OUT_DIR}" \
    "${STAGE_VENDOR}/md4c" \
    "${STAGE_VENDOR}/iosMath/lib" \
    "${STAGE_VENDOR}/iosMath/render/internal"

# Copy src/ to out-of-tree build directory so workspace src/ never gets nested .theos/ or obj/ dirs
cp -a "${REPO_ROOT}/src/." "${STAGE_SRC}/"
cp -a "${REPO_ROOT}/Resources" "${STAGE_SRC}/Resources"

# Copy only required md4c and iosMath core files to sandbox vendor/ (never bundle vendor/ wholesale into packages)
cp -f \
    "${REPO_ROOT}/vendor/md4c/md4c.c" \
    "${REPO_ROOT}/vendor/md4c/md4c.h" \
    "${REPO_ROOT}/vendor/md4c/entity.c" \
    "${REPO_ROOT}/vendor/md4c/entity.h" \
    "${STAGE_VENDOR}/md4c/"
cp -f \
    "${REPO_ROOT}/vendor/iosMath/lib/MTMathAtomFactory.h" \
    "${REPO_ROOT}/vendor/iosMath/lib/MTMathAtomFactory.m" \
    "${REPO_ROOT}/vendor/iosMath/lib/MTMathList.h" \
    "${REPO_ROOT}/vendor/iosMath/lib/MTMathList.m" \
    "${REPO_ROOT}/vendor/iosMath/lib/MTMathListBuilder.h" \
    "${REPO_ROOT}/vendor/iosMath/lib/MTMathListBuilder.m" \
    "${REPO_ROOT}/vendor/iosMath/lib/MTUnicode.h" \
    "${REPO_ROOT}/vendor/iosMath/lib/MTUnicode.m" \
    "${STAGE_VENDOR}/iosMath/lib/"
cp -f \
    "${REPO_ROOT}/vendor/iosMath/render/MTConfig.h" \
    "${REPO_ROOT}/vendor/iosMath/render/MTFont.h" \
    "${REPO_ROOT}/vendor/iosMath/render/MTFont.m" \
    "${REPO_ROOT}/vendor/iosMath/render/MTFontManager.h" \
    "${REPO_ROOT}/vendor/iosMath/render/MTFontManager.m" \
    "${REPO_ROOT}/vendor/iosMath/render/MTMathListDisplay.h" \
    "${REPO_ROOT}/vendor/iosMath/render/MTMathListDisplay.m" \
    "${REPO_ROOT}/vendor/iosMath/render/UIColor+HexString.h" \
    "${REPO_ROOT}/vendor/iosMath/render/UIColor+HexString.m" \
    "${STAGE_VENDOR}/iosMath/render/"
cp -f \
    "${REPO_ROOT}/vendor/iosMath/render/internal/MTFont+Internal.h" \
    "${REPO_ROOT}/vendor/iosMath/render/internal/MTFontMathTable.h" \
    "${REPO_ROOT}/vendor/iosMath/render/internal/MTFontMathTable.m" \
    "${REPO_ROOT}/vendor/iosMath/render/internal/MTMathListDisplayInternal.h" \
    "${REPO_ROOT}/vendor/iosMath/render/internal/MTTypesetter.h" \
    "${REPO_ROOT}/vendor/iosMath/render/internal/MTTypesetter.m" \
    "${STAGE_VENDOR}/iosMath/render/internal/"

# Embed exact UTF-8 bytes without requiring Node inside WSL.
bash -s -- "${STAGE_SRC}/daemon/config.js" < <(tr -d '\r' < "${REPO_ROOT}/scripts/embed-config.sh") > "${STAGE_SRC}/daemon/config.inc"

# Strip any CRLF line endings from Windows checkouts inside the sandbox only
find "${STAGE_SRC}" "${STAGE_VENDOR}" -type f \( -name "Makefile" -o -name "*.mk" -o -name "*.m" -o -name "*.h" -o -name "*.c" -o -name "*.plist" -o -name "control" -o -name "*.sh" \) -exec sed -i 's/\r$//' {} +

echo "==> Building iOS ${MIN_IOS} ${APP_ARCHS} targets via Theos (THEOS=${THEOS})..."
make -C "${STAGE_SRC}" stage \
    AIRIMESSAGE7_IN_SANDBOX=1 \
    THEOS="${THEOS}" \
    MESSAGES=yes

THEOS_STAGE="${STAGE_SRC}/.theos/_"
if [[ ! -d "${THEOS_STAGE}" ]]; then
    echo "ERROR: Theos staging directory not generated at ${THEOS_STAGE}" >&2
    exit 1
fi

# 1. Package headless .ipa (Payload/${APP_NAME}.app/)
IPA_WORK="${BUILD_ROOT}/ipa_work"
mkdir -p "${IPA_WORK}/Payload"
if [[ ! -d "${THEOS_STAGE}/Applications/${APP_NAME}.app" ]]; then
    echo "ERROR: ${APP_NAME}.app missing from staging directory" >&2
    exit 1
fi

cp -a "${THEOS_STAGE}/Applications/${APP_NAME}.app" "${IPA_WORK}/Payload/${APP_NAME}.app"
# Ensure all Resources (Info.plist, Icon-*.png, Icon-On-*.png) are present in the app bundle
cp -a "${STAGE_SRC}/Resources/." "${IPA_WORK}/Payload/${APP_NAME}.app/"
chmod 0755 "${IPA_WORK}/Payload/${APP_NAME}.app/${APP_NAME}"

IPA_PATH="${OUT_DIR}/${APP_NAME}.ipa"
rm -f "${IPA_PATH}"
(
    cd "${IPA_WORK}"
    zip -qry "${IPA_PATH}" Payload
)
echo "==> Built IPA: ${IPA_PATH}"

# 2. Package jailbreak .deb (MobileSubstrate tweak + daemon + LaunchDaemon plist + math fonts)
DEB_WORK="${BUILD_ROOT}/deb_work"
mkdir -p "${DEB_WORK}/DEBIAN" "${DEB_WORK}${RUNTIME_DIR}/fonts"

cp -a "${THEOS_STAGE}/." "${DEB_WORK}/"
rm -rf "${DEB_WORK}/Applications"

# Install isolated math font and metrics table into manifest-derived RUNTIME_DIR/fonts/ (never inside IPA mainBundle)
cp -f "${REPO_ROOT}/vendor/iosMath/fonts/latinmodern-math.otf" "${DEB_WORK}${RUNTIME_DIR}/fonts/latinmodern-math.otf"
cp -f "${REPO_ROOT}/vendor/iosMath/fonts/latinmodern-math.plist" "${DEB_WORK}${RUNTIME_DIR}/fonts/latinmodern-math.plist"

# Normalize permissions inside deb staging root
find "${DEB_WORK}" -type d -exec chmod 0755 {} +
chmod 0755 "${DEB_WORK}/usr/local/bin/${DAEMON_NAME}"
chmod 0755 "${DEB_WORK}/Library/MobileSubstrate/DynamicLibraries/${TWEAK_ID}.dylib"
chmod 0644 "${DEB_WORK}/Library/MobileSubstrate/DynamicLibraries/${TWEAK_ID}.plist"
chmod 0644 "${DEB_WORK}/Library/LaunchDaemons/${DAEMON_LABEL}.plist"
chmod 0644 "${DEB_WORK}${RUNTIME_DIR}/fonts/latinmodern-math.otf"
chmod 0644 "${DEB_WORK}${RUNTIME_DIR}/fonts/latinmodern-math.plist"

INSTALLED_SIZE="$(du --exclude=DEBIAN -ks "${DEB_WORK}" | cut -f1)"
cp -f "${STAGE_SRC}/control" "${DEB_WORK}/DEBIAN/control"
echo "Installed-Size: ${INSTALLED_SIZE}" >> "${DEB_WORK}/DEBIAN/control"
chmod 0644 "${DEB_WORK}/DEBIAN/control"

cat > "${DEB_WORK}/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
export PATH="/usr/sbin:/usr/bin:/sbin:/bin:\$PATH"

# Clean up legacy com.local.imagentbridge daemon, dylibs, and bundle before loading new components
launchctl unload /Library/LaunchDaemons/com.local.messagebulletindaemon.plist 2>/dev/null || true
killall -9 message_bulletin_daemon 2>/dev/null || true
rm -f \
    /Library/LaunchDaemons/com.local.messagebulletindaemon.plist \
    /usr/local/bin/message_bulletin_daemon \
    /Library/MobileSubstrate/DynamicLibraries/ImagentTweak.dylib \
    /Library/MobileSubstrate/DynamicLibraries/ImagentTweak.plist \
    /Library/MobileSubstrate/DynamicLibraries/ImagentMessage.dylib \
    /Library/MobileSubstrate/DynamicLibraries/ImagentMessage.plist
rm -rf /System/Library/BulletinBoardPlugins/MessageBulletin.bundle

mkdir -p ${RUNTIME_DIR}/fonts
if [ ! -f ${RUNTIME_DIR}/state ] && [ -f /var/mobile/MessageBridge/.state ]; then
    cp -f /var/mobile/MessageBridge/.state ${RUNTIME_DIR}/state 2>/dev/null || true
fi
if [ ! -f ${RUNTIME_DIR}/state ]; then
    printf "0" > ${RUNTIME_DIR}/state
fi
AIR_RT_DIR="${RUNTIME_DIR}"
EOF
cat >> "${DEB_WORK}/DEBIAN/postinst" <<'POSTINST_FILES_EOF'
if [ ! -f "${AIR_RT_DIR}/deepseek.json" ]; then
    cat > "${AIR_RT_DIR}/deepseek.json" <<'DEEPSEEK_EOF'
{
  "llmUrl": "https://api.deepseek.com",
  "llmApiKey": "",
  "llmModel": "deepseek-flash"
}
DEEPSEEK_EOF
fi
if [ ! -f "${AIR_RT_DIR}/test.md" ]; then
    cat > "${AIR_RT_DIR}/test.md" <<'TESTMD_EOF'
# 一元二次方程与混合测试

根据**勾股定理**，有 $a^2+b^2=c^2$。当 $x=2$ 时，$y=x^2=4$。😊

对于 $ax^2+bx+c=0$，其求根公式为：

$$
x=\frac{-b\pm\sqrt{b^2-4ac}}{2a}
$$

求和与积分：$\sum_{i=1}^{n}i=\frac{n(n+1)}{2}$，$\int_0^\infty e^{-x}\,dx=1$，$\lim_{x\to0}\frac{\sin x}{x}=1$。

$$
\begin{pmatrix}
a & b \\
c & d
\end{pmatrix}
$$

> 价格防误判：今天花了 $5，明天预计花 $10，总价为 $100。
> 代码防误判：行内 `$x^2$` 保持原文。

```tex
$E=mc^2$
```
TESTMD_EOF
fi
POSTINST_FILES_EOF
cat >> "${DEB_WORK}/DEBIAN/postinst" <<EOF
chown -R mobile:mobile ${RUNTIME_DIR} 2>/dev/null || true
chmod 0755 ${RUNTIME_DIR} ${RUNTIME_DIR}/fonts 2>/dev/null || true
chmod 0644 ${RUNTIME_DIR}/state ${RUNTIME_DIR}/test.md ${RUNTIME_DIR}/fonts/latinmodern-math.otf ${RUNTIME_DIR}/fonts/latinmodern-math.plist 2>/dev/null || true
chmod 0600 ${RUNTIME_DIR}/deepseek.json 2>/dev/null || true
chown root:wheel \
    /Library/LaunchDaemons/${DAEMON_LABEL}.plist \
    /usr/local/bin/${DAEMON_NAME} \
    /Library/MobileSubstrate/DynamicLibraries/${TWEAK_ID}.dylib \
    /Library/MobileSubstrate/DynamicLibraries/${TWEAK_ID}.plist 2>/dev/null || true
chmod 0644 \
    /Library/LaunchDaemons/${DAEMON_LABEL}.plist \
    /Library/MobileSubstrate/DynamicLibraries/${TWEAK_ID}.plist 2>/dev/null || true
chmod 0755 \
    /usr/local/bin/${DAEMON_NAME} \
    /Library/MobileSubstrate/DynamicLibraries/${TWEAK_ID}.dylib 2>/dev/null || true
launchctl unload /Library/LaunchDaemons/${DAEMON_LABEL}.plist 2>/dev/null || true
launchctl load -w /Library/LaunchDaemons/${DAEMON_LABEL}.plist 2>/dev/null || true
killall -9 imagent 2>/dev/null || true
killall -9 MobileSMS 2>/dev/null || true
if [ -z "\${CYDIA:-}" ]; then
    killall -9 SpringBoard 2>/dev/null || true
fi
exit 0
EOF
chmod 0755 "${DEB_WORK}/DEBIAN/postinst"

cat > "${DEB_WORK}/DEBIAN/prerm" <<EOF
#!/bin/sh
set -e
export PATH="/usr/sbin:/usr/bin:/sbin:/bin:\$PATH"
launchctl unload /Library/LaunchDaemons/${DAEMON_LABEL}.plist 2>/dev/null || true
exit 0
EOF
chmod 0755 "${DEB_WORK}/DEBIAN/prerm"

PKG_NAME="$(awk -F': *' '/^Package:/ {print $2}' "${STAGE_SRC}/control")"
PKG_VER="$(awk -F': *' '/^Version:/ {print $2}' "${STAGE_SRC}/control")"
PKG_ARCH="$(awk -F': *' '/^Architecture:/ {print $2}' "${STAGE_SRC}/control")"
DEB_PATH="${OUT_DIR}/${PKG_NAME}_${PKG_VER}_${PKG_ARCH}.deb"

rm -f "${DEB_PATH}"
if dpkg-deb --help 2>&1 | grep -q -- "--root-owner-group"; then
    dpkg-deb --root-owner-group -Zgzip -b "${DEB_WORK}" "${DEB_PATH}" >/dev/null
elif command -v fakeroot >/dev/null 2>&1; then
    fakeroot dpkg-deb -Zgzip -b "${DEB_WORK}" "${DEB_PATH}" >/dev/null
else
    dpkg-deb -Zgzip -b "${DEB_WORK}" "${DEB_PATH}" >/dev/null
fi
echo "==> Built DEB: ${DEB_PATH}"

cp -f "${REPO_ROOT}/scripts/install-ipa-deb.ts" "${OUT_DIR}/install-ipa-deb.ts"
cp -f "${REPO_ROOT}/scripts/uninstall-ipa-deb.ts" "${OUT_DIR}/uninstall-ipa-deb.ts"
echo "==> Copied USB installer: ${OUT_DIR}/install-ipa-deb.ts"
