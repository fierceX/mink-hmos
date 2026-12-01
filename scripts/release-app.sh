#!/usr/bin/env bash
# 构建 App Pack（.app）并用正式证书签名。商店上传需要 .app，.hap 仅用于装机调试。
set -euo pipefail

SIGN_DIR="${SIGN_DIR:-$HOME/.ohos/mink-release}"
ALIAS="${ALIAS:-mink-release}"
JAR="${SIGN_JAR:-$HOME/Downloads/command-line-tools/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar}"
PROFILE="${PROFILE:-$SIGN_DIR/minkRelease.p7b}"
HVIGORW="${HVIGORW:-$HOME/Downloads/command-line-tools/hvigor/bin/hvigorw}"
export DEVECO_SDK_HOME="${DEVECO_SDK_HOME:-$HOME/Downloads/command-line-tools/sdk}"
OUT_DIR="app/build/outputs/default"

for f in "$SIGN_DIR/$ALIAS.p12" "$SIGN_DIR/$ALIAS.cer" "$PROFILE" "$SIGN_DIR/password.txt"; do
  [ -f "$f" ] || { echo "missing: $f" >&2; exit 1; }
done
if [ -f app/entry/src/main/resources/rawfile/minkrc ]; then
  echo "refusing: rawfile/minkrc contains a real api_key; move it away before release" >&2
  exit 1
fi

backup="$(mktemp)"
cp app/build-profile.json5 "$backup"
restore() { mv "$backup" app/build-profile.json5; }
trap restore EXIT

python3 - <<'PY'
import pathlib, re
p = pathlib.Path('app/build-profile.json5')
s = p.read_text()
s2 = re.sub(r"\n\s*signingConfig: 'default',", "", s, count=1)
if s2 == s:
    raise SystemExit("signingConfig not found")
p.write_text(s2)
PY

(cd app && "$HVIGORW" assembleApp --mode project -p product=default -p buildMode=release --no-daemon)

pw="$(cat "$SIGN_DIR/password.txt")"
java -jar "$JAR" sign-app \
  -mode localSign -keyAlias "$ALIAS" -keyPwd "$pw" -keystorePwd "$pw" \
  -keystoreFile "$SIGN_DIR/$ALIAS.p12" \
  -appCertFile "$SIGN_DIR/$ALIAS.cer" \
  -profileFile "$PROFILE" \
  -inFile "$OUT_DIR/app-default-unsigned.app" \
  -outFile "$OUT_DIR/app-default-signed.app" \
  -signAlg SHA256withECDSA

java -jar "$JAR" verify-app \
  -inFile "$OUT_DIR/app-default-signed.app" \
  -outCertChain "$OUT_DIR/app-default-cert.cer" \
  -outProfile "$OUT_DIR/app-default-profile.p7b"

mkdir -p dist
VERSION=$(sed -n 's/.*"versionName": *"\([^"]*\)".*/\1/p' app/AppScope/app.json5 | head -1)
DEST="dist/mink-hmos-${VERSION}-signed.app"
cp "$OUT_DIR/app-default-signed.app" "$DEST"
ls -lh "$DEST"
