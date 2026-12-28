#!/usr/bin/env bash
# 构建 App Pack（.app）并用正式证书双层签名：内层 HAP 先签名并验签，外层 .app 再签名并验签。
# 商店上传需要 .app，.hap 仅用于装机调试。
set -euo pipefail

SIGN_DIR="${SIGN_DIR:-$HOME/.ohos/mink-release}"
ALIAS="${ALIAS:-mink-release}"
JAR="${SIGN_JAR:-$HOME/Downloads/command-line-tools/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar}"
PROFILE="${PROFILE:-$SIGN_DIR/minkRelease.p7b}"
HVIGORW="${HVIGORW:-$HOME/Downloads/command-line-tools/hvigor/bin/hvigorw}"
export DEVECO_SDK_HOME="${DEVECO_SDK_HOME:-$HOME/Downloads/command-line-tools/sdk}"
OUT_DIR="app/build/outputs/default"
COMPAT_VERSION="${COMPAT_VERSION:-$(sed -n "s/.*compatibleSdkVersion: *'\([0-9][0-9]*\)\..*/\1/p" app/build-profile.json5 | head -1)}"
COMPAT_VERSION="${COMPAT_VERSION:-26}"

for f in "$SIGN_DIR/$ALIAS.p12" "$SIGN_DIR/$ALIAS.cer" "$PROFILE" "$SIGN_DIR/password.txt"; do
  [ -f "$f" ] || { echo "missing: $f" >&2; exit 1; }
done
if [ -f app/entry/src/main/resources/rawfile/minkrc ]; then
  echo "refusing: rawfile/minkrc contains a real api_key; move it away before release" >&2
  exit 1
fi

backup="$(mktemp)"
stage="$(mktemp -d)"
cleanup() {
  rm -rf "$stage"
  if [ -f "$backup" ]; then mv "$backup" app/build-profile.json5; fi
}
trap cleanup EXIT
cp app/build-profile.json5 "$backup"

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

# 1. 解包 unsigned App Pack，逐一对内层 HAP 做正式签名并验签。
mkdir -p "$stage/unpacked"
python3 - "$OUT_DIR/app-default-unsigned.app" "$stage/unpacked" <<'PY'
import pathlib, sys, zipfile
app, dest = sys.argv[1], pathlib.Path(sys.argv[2])
with zipfile.ZipFile(app) as z:
    z.extractall(dest)
PY

hap_count=0
while IFS= read -r -d '' hap; do
  hap_count=$((hap_count + 1))
  rel="${hap#"$stage/unpacked/"}"
  name="$(basename "$rel" .hap)"
  signed="${hap}.signed"
  java -jar "$JAR" sign-app \
    -mode localSign -keyAlias "$ALIAS" -keyPwd "$pw" -keystorePwd "$pw" \
    -keystoreFile "$SIGN_DIR/$ALIAS.p12" \
    -appCertFile "$SIGN_DIR/$ALIAS.cer" \
    -profileFile "$PROFILE" \
    -inFile "$hap" \
    -outFile "$signed" \
    -signAlg SHA256withECDSA \
    -compatibleVersion "$COMPAT_VERSION"
  mv "$signed" "$hap"
  java -jar "$JAR" verify-app \
    -inFile "$hap" \
    -outCertChain "$OUT_DIR/${name}-cert.cer" \
    -outProfile "$OUT_DIR/${name}-profile.p7b"
done < <(find "$stage/unpacked" -type f -name '*.hap' -print0)
if [ "$hap_count" -eq 0 ]; then
  echo "no HAP found inside $OUT_DIR/app-default-unsigned.app" >&2
  exit 1
fi

# 2. 用已签名的 HAP 重新组装 App Pack（保留原条目顺序与压缩属性）。
python3 - "$OUT_DIR/app-default-unsigned.app" "$stage/unpacked" "$stage/app-default-repacked.app" <<'PY'
import pathlib, sys, zipfile
orig, unpacked, out = sys.argv[1], pathlib.Path(sys.argv[2]), sys.argv[3]
with zipfile.ZipFile(orig) as src, zipfile.ZipFile(out, "w") as dst:
    for info in src.infolist():
        data = (unpacked / info.filename).read_bytes()
        new_info = zipfile.ZipInfo(info.filename, date_time=info.date_time)
        new_info.compress_type = info.compress_type
        new_info.external_attr = info.external_attr
        new_info.create_system = info.create_system
        new_info.comment = info.comment
        dst.writestr(new_info, data)
PY

# 3. 签外层 App Pack，并验证外层与包内 HAP 均可通过正式证书验签。
java -jar "$JAR" sign-app \
  -mode localSign -keyAlias "$ALIAS" -keyPwd "$pw" -keystorePwd "$pw" \
  -keystoreFile "$SIGN_DIR/$ALIAS.p12" \
  -appCertFile "$SIGN_DIR/$ALIAS.cer" \
  -profileFile "$PROFILE" \
  -inFile "$stage/app-default-repacked.app" \
  -outFile "$OUT_DIR/app-default-signed.app" \
  -signAlg SHA256withECDSA

java -jar "$JAR" verify-app \
  -inFile "$OUT_DIR/app-default-signed.app" \
  -outCertChain "$OUT_DIR/app-default-cert.cer" \
  -outProfile "$OUT_DIR/app-default-profile.p7b"

mkdir -p "$stage/final"
python3 - "$OUT_DIR/app-default-signed.app" "$stage/final" <<'PY'
import pathlib, sys, zipfile
app, dest = sys.argv[1], pathlib.Path(sys.argv[2])
with zipfile.ZipFile(app) as z:
    z.extractall(dest)
PY
while IFS= read -r -d '' hap; do
  name="$(basename "$hap" .hap)"
  java -jar "$JAR" verify-app \
    -inFile "$hap" \
    -outCertChain "$stage/${name}-final-cert.cer" \
    -outProfile "$stage/${name}-final-profile.p7b"
done < <(find "$stage/final" -type f -name '*.hap' -print0)

mkdir -p dist
VERSION=$(sed -n 's/.*"versionName": *"\([^"]*\)".*/\1/p' app/AppScope/app.json5 | head -1)
DEST="dist/mink-hmos-${VERSION}-signed.app"
cp "$OUT_DIR/app-default-signed.app" "$DEST"
ls -lh "$DEST"
