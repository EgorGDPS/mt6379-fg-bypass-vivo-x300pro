#!/bin/sh
set -eu
DIR="$(cd "$(dirname "$0")" && pwd)"
SDK="$HOME/.cache/android-mini-sdk/root/usr/lib/android-sdk"
ANDROID_JAR="$SDK/platforms/android-23/android.jar"
DX_JAR="$HOME/.cache/android-mini-sdk/dx-java8.jar"
APKSIGNER_JAR="$HOME/.cache/android-mini-sdk/root/usr/share/java/apksigner.jar"
APKSIG_JAR="$HOME/.cache/android-mini-sdk/root/usr/share/java/apksig.jar"

BUILD="$DIR/build"
rm -rf "$BUILD"
mkdir -p "$BUILD/obj"

# Generate signing key once
KS="$DIR/mt6379diag.keystore"
if [ ! -f "$KS" ]; then
    keytool -genkeypair -v -keystore "$KS" -storepass android -keypass android \
        -alias mt6379diag -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=MT6379Diag,O=egorf,C=US"
fi

# 1. Compile Java -> bytecode
javac -source 8 -target 8 -bootclasspath "$ANDROID_JAR" \
    -d "$BUILD/obj" "$DIR/src/com/egorf/mt6379diag/MainActivity.java"

# 2. Bytecode -> classes.dex
java -cp "$DX_JAR" com.android.dx.command.Main --dex \
    --output="$BUILD/classes.dex" "$BUILD/obj"

# 3. Package manifest + dex
aapt package -f -M "$DIR/AndroidManifest.xml" -I "$ANDROID_JAR" \
    -F "$BUILD/unaligned.apk"
(cd "$BUILD" && aapt add -f unaligned.apk classes.dex)

# 4. Zipalign
zipalign -f 4 "$BUILD/unaligned.apk" "$BUILD/aligned.apk"

# 5. Sign (v1+v2+v3)
java -cp "$APKSIGNER_JAR:$APKSIG_JAR" com.android.apksigner.ApkSignerTool sign \
    --ks "$KS" --ks-pass pass:android --key-pass pass:android --ks-key-alias mt6379diag \
    --out "$DIR/MT6379Diag.apk" "$BUILD/aligned.apk"

java -cp "$APKSIGNER_JAR:$APKSIG_JAR" com.android.apksigner.ApkSignerTool verify \
    --print-certs "$DIR/MT6379Diag.apk"
ls -lh "$DIR/MT6379Diag.apk"
