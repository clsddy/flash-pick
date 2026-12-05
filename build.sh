#!/bin/bash
set -e
# 管道中任一环节失败都算失败；下面的 dexdump/verify/随机密码已相应改成不提前退出管道的方式
set -o pipefail
# 本地优先用 ~/jdk17、~/android-sdk；CI 没有这两个目录时用 setup-java / setup-android 注入的环境
[ -d "$HOME/jdk17" ] && export JAVA_HOME=$HOME/jdk17
export JAVA_HOME=${JAVA_HOME:-$HOME/jdk17}
export PATH=$JAVA_HOME/bin:$PATH
if [ -d "$HOME/android-sdk" ]; then
  SDK=$HOME/android-sdk
else
  SDK=${ANDROID_HOME:-$HOME/android-sdk}
fi
BT=$SDK/build-tools/34.0.0
AJ=$SDK/platforms/android-34/android.jar
ROOT=$(cd "$(dirname "$0")" && pwd)
APP=$ROOT/app
B=$APP/build
VERSION=$(grep -o 'versionName="[^"]*"' $APP/AndroidManifest.xml | cut -d'"' -f2)
OUT=$ROOT/flashpick-v$VERSION.apk
rm -rf $B && mkdir -p $B/compiled $B/gen $B/classes $B/dex

echo "[1/6] aapt2 compile"
$BT/aapt2 compile --dir $APP/res -o $B/compiled/res.zip

echo "[2/6] aapt2 link"
$BT/aapt2 link -o $B/app-unsigned.apk -I $AJ --manifest $APP/AndroidManifest.xml --custom-package com.lomoho.quickpick --java $B/gen $B/compiled/res.zip

echo "[3/6] javac"
find $APP/src $B/gen -name '*.java' > $B/sources.txt
# 注意：javac 失败必须让整个构建失败（set -e），不要用管道 + || true 吞掉编译错误，
# 否则会产出缺类的残包。
javac -source 8 -target 8 -encoding UTF-8 -cp $AJ -d $B/classes @$B/sources.txt

echo "[4/6] r8"
(cd $B/classes && jar cf $B/classes.jar .)
# R8 压缩+混淆（规则见 app/r8-rules.txt：清单组件保名，内部类任压）
cat $APP/r8-rules.txt > $B/r8-rules-full.txt
echo "-printmapping $B/mapping.txt" >> $B/r8-rules-full.txt
java -cp $BT/lib/d8.jar com.android.tools.r8.R8 --release --min-api 26 --lib $AJ --pg-conf $B/r8-rules-full.txt --output $B/dex $B/classes.jar
# 出厂自检：dex 必须含入口 Activity，缺了直接判构建失败，不许出包。
# 先把 dexdump 落盘再逐类 grep，避免 grep -q 提前退出管道触发 SIGPIPE（pipefail 下会误判失败）
$BT/dexdump $B/dex/classes.dex > $B/dexdump.txt 2>/dev/null
for C in MainActivity SettingsActivity AboutActivity JumpActivity WidgetDuo WidgetPddPick WidgetPddCode WidgetCnPick WidgetCnCode PinCallbackReceiver; do
  grep -q "Lcom/lomoho/quickpick/$C;" $B/dexdump.txt || { echo "FATAL: dex missing $C"; exit 1; }
done

echo "[5/6] pack + zipalign"
cp $B/app-unsigned.apk $B/app-with-dex.apk
(cd $B/dex && zip -9 -q $B/app-with-dex.apk classes.dex)
$BT/zipalign -f -p 4 $B/app-with-dex.apk $B/app-aligned.apk

echo "[6/6] sign"
KS=$ROOT/release.keystore
if [ ! -f $KS ]; then
  # 用 cut 收尾而不是 head -c，避免下游提前退出导致上游 SIGPIPE（pipefail 下会中断构建）
  PASS=$(head -c 18 /dev/urandom | base64 | tr -d '/+=' | cut -c1-20)
  echo "$PASS" > $ROOT/keystore-password.txt
  keytool -genkeypair -keystore $KS -alias flashpick -keyalg RSA -keysize 2048 -validity 10000 -storepass "$PASS" -keypass "$PASS" -dname "CN=lomoho, O=personal, C=CN" 2>/dev/null
fi
PASS=$(cat $ROOT/keystore-password.txt)
$BT/apksigner sign --v1-signing-enabled false --ks $KS --ks-pass pass:"$PASS" --key-pass pass:"$PASS" --out $OUT $B/app-aligned.apk
# 先验证并落盘，失败时 set -e 直接中断，不会因为管道末尾 head 的 0 退出码被当成成功
$BT/apksigner verify --print-certs $OUT > $B/verify.txt
head -4 $B/verify.txt
mkdir -p $ROOT/mappings
cp $B/mapping.txt $ROOT/mappings/mapping-v$VERSION.txt
ls -la $OUT
echo BUILD_OK
