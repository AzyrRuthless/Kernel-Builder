#!/bin/bash
set -euo pipefail

readonly WORKSPACE="$(pwd)"
readonly KERNEL_DIR="$WORKSPACE/Kinesis_Kernel"
readonly TOOLS_DIR="$WORKSPACE/$CLANG_PATH"
CLANG_VERSION=$(echo "${CLANG_VERSION:-r639965}" | tr -d '[:space:]')
CLANG_VERSION="${CLANG_VERSION:-r639965}"
readonly CLANG_DIR="$TOOLS_DIR/clang-$CLANG_VERSION"
readonly NEUTRON_DIR="$TOOLS_DIR/neutron-clang"
readonly DEFCONFIG="vendor/xiaomi/miatoll_defconfig"
readonly ANYKERNEL_BRANCH="Ivory"
readonly ARTIFACTS_DIR="/tmp/artifacts"
readonly AOSP_COOKIE_VAL="${AOSP_COOKIE:-${AOSP_COOKIES:-}}"

if [[ "$TOOLCHAIN" == "neutron-clang" ]]; then
    TOOLCHAIN_LABEL="Neutron Clang"
else
    TOOLCHAIN_LABEL="AOSP Clang"
fi

mkdir -p "$ARTIFACTS_DIR"

stop_monitor() {
    if [[ -n "${MONITOR_PID:-}" ]]; then
        kill "$MONITOR_PID" 2>/dev/null || true
        wait "$MONITOR_PID" 2>/dev/null || true
        MONITOR_PID=""
    fi
}

cleanup() {
    rm -f ~/.netrc ~/.gitcookies
    stop_monitor
}
trap cleanup EXIT

tg_send() {
    curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
        -d chat_id="$TELEGRAM_CHAT_ID" \
        -d text="$1" \
        -d parse_mode="HTML" || true
}

tg_edit() {
    curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/editMessageText" \
        -d chat_id="$TELEGRAM_CHAT_ID" \
        -d message_id="$1" \
        -d text="$2" \
        -d parse_mode="HTML" >/dev/null || true
}

tg_doc() {
    local file="$1" caption="$2"
    [[ -f "$file" ]] || {
        echo "File not found: $file"
        return 1
    }
    curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendDocument" \
        -F chat_id="$TELEGRAM_CHAT_ID" \
        -F document="@$file" \
        -F caption="$caption" \
        -F parse_mode="HTML" >/dev/null || true
}

start_monitor() {
    local msg_id="$1"
    local start_time="$2"

    while true; do
        sleep 30
        local current_time
        current_time=$(date +%s)
        local diff=$((current_time - start_time))
        local min=$((diff / 60))
        local sec=$((diff % 60))
        local obj_count
        obj_count=$(find out/ -name "*.o" 2>/dev/null | wc -l)

        local status_txt="<b>🚀 CLMP Build Progress</b>%0A%0A"
        status_txt+="<b>• Compiler:</b> ${CLANG_DISPLAY}%0A"
        status_txt+="<b>• Objects Built:</b> ${obj_count}%0A"
        status_txt+="<b>• Duration:</b> ${min}m ${sec}s%0A"
        status_txt+="<b>• Status:</b> Compiling..."

        tg_edit "$msg_id" "$status_txt"
    done
}

echo "🚀 Setup Environment..."

if [[ "$TOOLCHAIN" != "neutron-clang" && -n "$AOSP_COOKIE_VAL" ]]; then
    echo "🔑 Setting up AOSP Git credentials..."
    touch ~/.gitcookies
    chmod 600 ~/.gitcookies
    git config --global http.cookiefile ~/.gitcookies
    if [[ "$AOSP_COOKIE_VAL" == *"gitcookies"* ]] || [[ "$AOSP_COOKIE_VAL" == *"git config"* ]]; then
        bash -c "$AOSP_COOKIE_VAL" || true
    else
        echo "$AOSP_COOKIE_VAL" | tr ',' '\t' >> ~/.gitcookies
    fi
fi

if [[ -d "$KERNEL_DIR" ]]; then
    rm -rf "$KERNEL_DIR"
fi

REPO_HOST=$(echo "$KERNEL_REPO_URL" | awk -F/ '{print $3}')
printf 'machine %s login %s password %s\n' \
    "$REPO_HOST" "$GL_DEPLOY_USER" "$GL_DEPLOY_TOKEN" > ~/.netrc
chmod 600 ~/.netrc

git clone --quiet --depth=1 -b "$KERNEL_BRANCH" \
    "$KERNEL_REPO_URL" "$KERNEL_DIR"

cd "$KERNEL_DIR"

echo "🔧 Setting up KernelSU..."
echo "📌 Fetching KernelSU Branch: main"
curl -fsSL "https://raw.githubusercontent.com/AzyrRuthless/KernelSU/refs/heads/main/kernel/setup.sh" | bash -s -- main

echo "🔧 Setting up NoMount..."
curl -fsSL "https://raw.githubusercontent.com/maxsteeel/nomount/refs/heads/dev/kernel/setup.sh" | bash -

echo "🔍 Validating NoMount integration..."

if [[ ! -d "fs/nomount" ]]; then
    echo "❌ NoMount source directory was not created."
    exit 1
fi

if [[ ! -f "fs/nomount/Kconfig" ]]; then
    echo "❌ NoMount Kconfig not found."
    exit 1
fi

if [[ ! -f "fs/nomount/Makefile" ]]; then
    echo "❌ NoMount Makefile not found."
    exit 1
fi

if ! grep -Fq 'source "fs/nomount/Kconfig"' fs/Kconfig; then
    echo "❌ fs/Kconfig is missing NoMount Kconfig integration."
    exit 1
fi

if ! grep -Fq 'obj-$(CONFIG_NOMOUNT)' fs/Makefile; then
    echo "❌ fs/Makefile is missing NoMount integration."
    exit 1
fi

echo "✅ NoMount source and kernel integration detected."

mkdir -p "$TOOLS_DIR"

export CCACHE_DIR="/tmp/ccache"
export USE_CCACHE=1

if [[ "${CLEAN_BUILD:-false}" == "true" ]]; then
    echo "🧹 Clean Build requested: Clearing Ccache..."
    ccache -C
    ccache -z
else
    echo "♻️  Using existing Ccache..."
fi

ccache -M 10G -o compression=true

echo "🔧 Setting up Toolchain: ${TOOLCHAIN_LABEL}..."

if [[ "$TOOLCHAIN" == "neutron-clang" ]]; then
    mkdir -p "$NEUTRON_DIR"

    wget -qO "$NEUTRON_DIR/antman" \
        "https://raw.githubusercontent.com/Neutron-Toolchains/antman/main/antman"

    chmod +x "$NEUTRON_DIR/antman"

    cd "$NEUTRON_DIR"

    if [[ ! -f "build.info" ]]; then
        ./antman -S --noprogress
        ./antman --patch=glibc --noprogress
        touch .glibc_patched
    else
        ./antman -U --noconfirm --noprogress || true

        if [[ ! -f ".glibc_patched" ]]; then
            ./antman --patch=glibc --noprogress
            touch .glibc_patched
        fi
    fi

    cd "$KERNEL_DIR"
    export PATH="$NEUTRON_DIR/bin:$PATH"
else
    download_clang() {
        local url="$1"
        shift
        rm -f /tmp/clang.tar.gz
        curl -f -s -L "$@" "$url" -o /tmp/clang.tar.gz && gzip -t /tmp/clang.tar.gz 2>/dev/null
    }

    if [[ ! -x "$CLANG_DIR/bin/clang" ]]; then
        mkdir -p "$CLANG_DIR"
        CLANG_URL_AUTH="https://android.googlesource.com/a/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/mirror-goog-main-llvm-toolchain-source/clang-$CLANG_VERSION.tar.gz"
        CLANG_URL_PUBLIC="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/heads/mirror-goog-main-llvm-toolchain-source/clang-$CLANG_VERSION.tar.gz"

        if [[ -f ~/.gitcookies && -s ~/.gitcookies ]]; then
            echo "⬇️ Downloading Clang $CLANG_VERSION (authenticated)..."
            if ! download_clang "$CLANG_URL_AUTH" --cookie ~/.gitcookies; then
                echo "⚠️ Authenticated URL with /a/ failed, trying public URL with cookie..."
                if ! download_clang "$CLANG_URL_PUBLIC" --cookie ~/.gitcookies; then
                    echo "⚠️ Cookie download failed, falling back to public download..."
                    download_clang "$CLANG_URL_PUBLIC"
                fi
            fi
        else
            echo "⬇️ Downloading Clang $CLANG_VERSION (public)..."
            download_clang "$CLANG_URL_PUBLIC"
        fi

        tar -xf /tmp/clang.tar.gz -C "$CLANG_DIR"
        rm -f /tmp/clang.tar.gz
    fi

    export PATH="$CLANG_DIR/bin:$PATH"
fi

export ARCH=arm64
export KBUILD_BUILD_USER="Audemars"
export KBUILD_BUILD_HOST="ROG-G834JYR"

CLANG_DISPLAY=$(clang --version | head -n1)

echo "🔧 Configuring..."

# Symlink output directory to a short absolute path to prevent
# ARG_MAX overflow during the linking phase of large out-of-tree
# drivers.
mkdir -p /tmp/out
ln -sfn /tmp/out out

MAKE_ARGS=(
    O=out
    CC="ccache clang"
    HOSTCC=clang
    HOSTLD=ld.lld
    LD=ld.lld
    AR=llvm-ar
    NM=llvm-nm
    STRIP=llvm-strip
    OBJCOPY=llvm-objcopy
    OBJDUMP=llvm-objdump
    READELF=llvm-readelf
    LLVM=1
    LLVM_IAS=1
    CROSS_COMPILE=aarch64-linux-gnu-
    CROSS_COMPILE_ARM32=arm-linux-gnueabi-
)

make "${MAKE_ARGS[@]}" "$DEFCONFIG"

if ! grep -Fq 'CONFIG_NOMOUNT=y' out/.config; then
    echo "❌ CONFIG_NOMOUNT=y is not enabled."
    exit 1
fi

echo "✅ CONFIG_NOMOUNT=y"

for sym in CONFIG_CC_IS_CLANG=y CONFIG_LD_IS_LLD=y CONFIG_AS_IS_LLVM=y; do
    if ! grep -Fq "$sym" out/.config; then
        echo "❌ $sym is not enabled in out/.config."
        exit 1
    fi
    echo "✅ $sym"
done

grep -E '^CONFIG_(CLANG_VERSION|AS_VERSION|INIT_STACK_)' out/.config || true

if [[ -f out/.config ]]; then
    RAW_VERSION=$(grep "CONFIG_LOCALVERSION=" out/.config | cut -d'"' -f2 || echo "Kinesis")
    RAW_VERSION="${RAW_VERSION#-}"
    IFS=- read -r KERNEL_VARIANT KERNEL_CODENAME RELEASE_VERSION <<< "$RAW_VERSION"
fi

KERNEL_VARIANT=${KERNEL_VARIANT:-"Kinesis"}
KERNEL_CODENAME=${KERNEL_CODENAME:-"miatoll"}
RELEASE_VERSION=${RELEASE_VERSION:-"Test"}

echo "🔥 Starting Compilation..."
START_TIME=$(date +%s)

case "${ANALYSIS_TARGET}" in
    power)
        BUILD_TARGET="W=1 drivers/power/supply/"
        TG_RESPONSE=$(tg_send "🚀 <b>W=1 Build Started</b>%0ATarget: Power Supply")
        ;;
    display)
        BUILD_TARGET="W=1 drivers/gpu/drm/msm/"
        TG_RESPONSE=$(tg_send "🚀 <b>W=1 Build Started</b>%0ATarget: Display/DRM")
        ;;
    camera)
        BUILD_TARGET="W=1 drivers/media/platform/msm/camera_v2/"
        TG_RESPONSE=$(tg_send "🚀 <b>W=1 Build Started</b>%0ATarget: Camera")
        ;;
    input)
        BUILD_TARGET="W=1 drivers/input/"
        TG_RESPONSE=$(tg_send "🚀 <b>W=1 Build Started</b>%0ATarget: Input (Touch/FP)")
        ;;
    audio)
        BUILD_TARGET="W=1 techpack/audio/"
        TG_RESPONSE=$(tg_send "🚀 <b>W=1 Build Started</b>%0ATarget: Audio")
        ;;
    sched)
        BUILD_TARGET="W=1 kernel/sched/ drivers/cpufreq/"
        TG_RESPONSE=$(tg_send "🚀 <b>W=1 Build Started</b>%0ATarget: Sched & CPUFreq")
        ;;
    full)
        BUILD_TARGET="W=1"
        TG_RESPONSE=$(tg_send "🚀 <b>Full W=1 Build Started</b>%0ACompiler: <b>${TOOLCHAIN_LABEL}</b>%0A<code>${CLANG_DISPLAY}</code>%0AClean Build: <b>${CLEAN_BUILD:-false}</b>")
        ;;
    *)
        BUILD_TARGET=""
        TG_RESPONSE=$(tg_send "🚀 <b>Build Started</b>%0ACompiler: <b>${TOOLCHAIN_LABEL}</b>%0A<code>${CLANG_DISPLAY}</code>%0AClean Build: <b>${CLEAN_BUILD:-false}</b>")
        ;;
esac

MSG_ID=$(echo "$TG_RESPONSE" \
    | jq -r '.result.message_id // empty' 2>/dev/null || echo "")

if [[ -n "$MSG_ID" ]]; then
    echo "📡 Live monitoring started (Message ID: $MSG_ID)"
    start_monitor "$MSG_ID" "$START_TIME" &
    MONITOR_PID=$!
else
    echo "⚠️ Failed to get Message ID. Live updates disabled."
fi

if ! make -j"$(nproc)" "${MAKE_ARGS[@]}" $BUILD_TARGET \
    2>&1 | tee build.log; then

    stop_monitor
    [[ -n "$MSG_ID" ]] && tg_edit "$MSG_ID" \
        "❌ <b>Build Failed</b>%0ACheck attached log."

    tg_doc "$KERNEL_DIR/build.log" \
        "❌ Build log — $(date '+%d/%m/%Y %H:%M')"

    exit 1
fi

stop_monitor

if [[ "${ANALYSIS_TARGET}" != "none" \
      && "${ANALYSIS_TARGET}" != "full" \
      && -n "${ANALYSIS_TARGET}" ]]; then

    [[ -n "$MSG_ID" ]] && tg_edit "$MSG_ID" \
        "✅ <b>Analysis Compile Success</b>%0ACheck CircleCI log for warnings."

    tg_doc "$KERNEL_DIR/build.log" \
        "✅ Analysis Build Log — $(date '+%d/%m/%Y %H:%M')"

    exit 0
fi

[[ -n "$MSG_ID" ]] && tg_edit "$MSG_ID" \
    "✅ <b>Compilation Done</b>%0APackaging Kernel..."

echo "📦 Packaging..."

git clone --quiet --depth=1 -b "$ANYKERNEL_BRANCH" \
    "https://github.com/AzyrRuthless/AnyKernel3" anykernel

if [[ -f out/arch/arm64/boot/Image.gz-dtb ]]; then
    cp out/arch/arm64/boot/Image.gz-dtb anykernel/Image.gz-dtb
elif [[ -f out/arch/arm64/boot/Image.gz ]]; then
    cp out/arch/arm64/boot/Image.gz anykernel/
fi

[[ -f out/arch/arm64/boot/dtbo.img ]] && \
    cp out/arch/arm64/boot/dtbo.img anykernel/

find out/arch/arm64/boot/dts/qcom \
    -name "cust-atoll-ab.dtb" \
    -exec cp {} anykernel/dtb \; -quit

TIME_TAG=$(date '+%d%m%Y')

if [[ -n "$RELEASE_VERSION" && "$RELEASE_VERSION" != "Test" ]]; then
    ZIP_NAME="${PROJECT_NAME}-${KERNEL_VARIANT}-${KERNEL_CODENAME}-${RELEASE_VERSION}-${TIME_TAG}.zip"
else
    ZIP_NAME="${PROJECT_NAME}-${KERNEL_VARIANT}-${KERNEL_CODENAME}-${TIME_TAG}.zip"
fi

ZIP_PATH="$KERNEL_DIR/$ZIP_NAME"

cd anykernel

zip -r9 "$ZIP_PATH" . \
    -x "*.git*" "README.md" ".*" >/dev/null

cd ..

if [[ "${UPLOAD_ARTIFACT:-false}" == "true" ]]; then
    cp "$ZIP_PATH" "$ARTIFACTS_DIR/$ZIP_NAME"
fi

FINAL_DURATION=$(( ($(date +%s) - START_TIME) / 60 ))m

[[ -n "$MSG_ID" ]] && tg_edit "$MSG_ID" \
    "✅ <b>Build Success</b>%0A%0A📦 File: <code>$ZIP_NAME</code>%0A⏱ Duration: $FINAL_DURATION"

tg_doc "$ZIP_PATH" "✅ Build by CircleCI"
