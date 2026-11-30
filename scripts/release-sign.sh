#!/usr/bin/env bash
# 构建 release HAP 并用正式证书签名。
#
# hvigor 不认 build-profile.json5 里的明文口令，所以这里先临时去掉 signingConfig
# 产出 unsigned HAP，再用 hap-sign-tool 本地签名。
set -euo pipefail

SIGN_DIR="${SIGN_DIR:-$HOME/.ohos/mink-release}"
ALIAS="${ALIAS:-mink-release}"
JAR="${SIGN_JAR:-$HOME/Downloads/command-line-tools/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar}"
PROFILE="${PROFILE:-$SIGN_DIR/minkRelease.p7b}"
HAP_DIR="app/entry/build/default/outputs/default"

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

(cd app && devecocli build --build-mode release)

pw="$(cat "$SIGN_DIR/password.txt")"
java -jar "$JAR" sign-app \
  -mode localSign \
  -keyAlias "$ALIAS" \
  -keyPwd "$pw" \
  -keystorePwd "$pw" \
  -keystoreFile "$SIGN_DIR/$ALIAS.p12" \
  -appCertFile "$SIGN_DIR/$ALIAS.cer" \
  -profileFile "$PROFILE" \
  -inFile "$HAP_DIR/entry-default-unsigned.hap" \
  -outFile "$HAP_DIR/entry-default-signed.hap" \
  -signAlg SHA256withECDSA

java -jar "$JAR" verify-app \
  -inFile "$HAP_DIR/entry-default-signed.hap" \
  -outCertChain "$HAP_DIR/entry-default-cert.cer" \
  -outProfile "$HAP_DIR/entry-default-profile.p7b"
ls -lh "$HAP_DIR/entry-default-signed.hap"
