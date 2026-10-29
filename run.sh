#!/bin/zsh

set -e
set -o pipefail

cd "${0:A:h}"

JUST_BUILD=false
CONFIGURATION=Debug
for argument in "$@"; do
    case "$argument" in
        build) JUST_BUILD=true ;;
        release) CONFIGURATION=Release ;;
        *)
            echo "Usage: $0 [release] [build]" >&2
            exit 2
            ;;
    esac
done

while pgrep -x xcodebuild >/dev/null; do
    echo "Waiting for the running Xcode build..."
    sleep 5
done

# Configure libwhisper
echo "Configuring libwhisper..."
cmake -G Xcode -B libwhisper/build -S libwhisper
if [[ $? -ne 0 ]]; then
    echo "CMake configuration failed!"
    exit 1
fi

echo "Building autocorrect-swift..."
mkdir -p build
CARGO_PROFILE_RELEASE_LTO=true \
CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 \
CARGO_PROFILE_RELEASE_STRIP=symbols \
CARGO_PROFILE_RELEASE_PANIC=abort \
cargo build -p autocorrect-swift --release --target aarch64-apple-darwin --manifest-path=libautocorrect/Cargo.toml
cp ./libautocorrect/target/aarch64-apple-darwin/release/libautocorrect_swift.dylib ./build/libautocorrect_swift.dylib
install_name_tool -id "@rpath/libautocorrect_swift.dylib" ./build/libautocorrect_swift.dylib
codesign --force --sign - ./build/libautocorrect_swift.dylib
if [[ $? -ne 0 ]]; then
    echo "Cargo build failed!"
    exit 1
fi

echo "Copying libomp.dylib..."
install -m 755 /opt/homebrew/opt/libomp/lib/libomp.dylib ./build/libomp.dylib
install_name_tool -id "@rpath/libomp.dylib" ./build/libomp.dylib
codesign --force --sign - ./build/libomp.dylib

APP_DIRECTORY="$PWD/build/$CONFIGURATION"
BUILD_LOG=$(mktemp "${TMPDIR:-/tmp}/opensuperwhisper-build.XXXXXX")
echo "Building OpenSuperWhisper ($CONFIGURATION)..."
echo "Build log: $BUILD_LOG"
if ! xcodebuild -project OpenSuperWhisper.xcodeproj -scheme OpenSuperWhisper \
    -configuration "$CONFIGURATION" -jobs 8 -quiet \
    -destination 'platform=macOS,arch=arm64' \
    -skipPackagePluginValidation -skipMacroValidation \
    CONFIGURATION_BUILD_DIR="$APP_DIRECTORY" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO \
    build 2>&1 | tee "$BUILD_LOG"; then
    echo "Build failed! Full log: $BUILD_LOG" >&2
    exit 1
fi

APP_PATH="$APP_DIRECTORY/OpenSuperWhisper.app"
echo "Built: $APP_PATH"
if $JUST_BUILD; then
    exit 0
fi

echo "Starting the app..."
open -n "$APP_PATH"
