#!/usr/bin/env bash
# 构建 App Pack（.app）并用正式证书双层签名：内层 HAP 先签名并验签，外层 .app 再签名并验签。
# 商店上传需要 .app，.hap 仅用于装机调试。
#
# 默认构建 `store` product（带华为帐号认证登录）；开源/侧载的 `default`
# product 不经过本脚本。若应用 Client ID 与 APP ID 不同，需要 Account Kit
# 的 client_id：优先读环境变量 HUAWEI_CLIENT_ID，其次读 $SIGN_DIR/client_id；
# 两者相同则无需提供，脚本自动跳过 module.json5 的 metadata 注入。
set -euo pipefail

SIGN_DIR="${SIGN_DIR:-$HOME/.ohos/mink-release}"
ALIAS="${ALIAS:-mink-release}"
JAR="${SIGN_JAR:-$HOME/Downloads/command-line-tools/sdk/default/openharmony/toolchains/lib/hap-sign-tool.jar}"
PROFILE="${PROFILE:-$SIGN_DIR/minkRelease.p7b}"
HVIGORW="${HVIGORW:-$HOME/Downloads/command-line-tools/hvigor/bin/hvigorw}"
export DEVECO_SDK_HOME="${DEVECO_SDK_HOME:-$HOME/Downloads/command-line-tools/sdk}"
PRODUCT="${PRODUCT:-store}"
OUT_DIR="app/build/outputs/${PRODUCT}"
UNSIGNED_APP="$OUT_DIR/app-${PRODUCT}-unsigned.app"
SIGNED_APP="$OUT_DIR/app-${PRODUCT}-signed.app"
COMPAT_VERSION="${COMPAT_VERSION:-$(sed -n "s/.*compatibleSdkVersion: *'\([0-9][0-9]*\)\..*/\1/p" app/build-profile.json5 | head -1)}"
COMPAT_VERSION="${COMPAT_VERSION:-26}"

for f in "$SIGN_DIR/$ALIAS.p12" "$SIGN_DIR/$ALIAS.cer" "$PROFILE" "$SIGN_DIR/password.txt"; do
  [ -f "$f" ] || { echo "missing: $f" >&2; exit 1; }
done
if [ "$PRODUCT" = "store" ]; then
  if [ -z "${HUAWEI_CLIENT_ID:-}" ] && [ -f "$SIGN_DIR/client_id" ]; then
    HUAWEI_CLIENT_ID="$(tr -d '[:space:]' < "$SIGN_DIR/client_id")"
  fi
  if [ -n "${HUAWEI_CLIENT_ID:-}" ]; then
    export HUAWEI_CLIENT_ID
  else
    echo "note: no client_id provided; store build skips client_id metadata (valid when app Client ID == APP ID)" >&2
  fi
fi
if [ -f app/entry/src/main/resources/rawfile/minkrc ]; then
  echo "refusing: rawfile/minkrc contains a real api_key; move it away before release" >&2
  exit 1
fi

backup="$(mktemp)"
module_backup="$(mktemp)"
stage="$(mktemp -d)"
cleanup() {
  rm -rf "$stage"
  if [ -f "$backup" ]; then mv "$backup" app/build-profile.json5; fi
  if [ -f "$module_backup" ]; then mv "$module_backup" app/entry/src/main/module.json5; fi
}
trap cleanup EXIT
cp app/build-profile.json5 "$backup"
cp app/entry/src/main/module.json5 "$module_backup"

# 构建 unsigned App Pack：移除所有 product 的 signingConfig（签名由本脚本用正式
# 证书完成）；store product 再把 client_id 临时注入 module.json5，结束后恢复。
python3 - "$PRODUCT" <<'PY'
import os, pathlib, re, sys
product = sys.argv[1]
p = pathlib.Path('app/build-profile.json5')
s = p.read_text()
s2 = re.sub(r"\n\s*signingConfig: '[^']*',", "", s)
if s2 == s:
    raise SystemExit("signingConfig not found")
if f"name: '{product}'" not in s2:
    raise SystemExit(f"product not found in build-profile.json5: {product}")
p.write_text(s2)

if product == 'store':
    cid = os.environ.get('HUAWEI_CLIENT_ID', '').strip()
    if cid:
        if not re.fullmatch(r'[A-Za-z0-9._-]+', cid):
            raise SystemExit('invalid HUAWEI_CLIENT_ID')
        mp = pathlib.Path('app/entry/src/main/module.json5')
        ms = mp.read_text()
        if 'client_id' in ms:
            raise SystemExit('module.json5 already contains client_id; remove it before release')
        m = re.search(r'"module"\s*:\s*\{', ms)
        if not m:
            raise SystemExit('module block not found in module.json5')
        inject = (
            '\n    "metadata": [\n'
            '      {\n'
            '        "name": "client_id",\n'
            f'        "value": "{cid}"\n'
            '      }\n'
            '    ],',
        )
        mp.write_text(ms[:m.end()] + inject + ms[m.end():])
PY

(cd app && "$HVIGORW" assembleApp --mode project -p "product=$PRODUCT" -p buildMode=release --no-daemon)

pw="$(cat "$SIGN_DIR/password.txt")"

# 1. 解包 unsigned App Pack，逐一对内层 HAP 做正式签名并验签。
mkdir -p "$stage/unpacked"
python3 - "$UNSIGNED_APP" "$stage/unpacked" <<'PY'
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
  echo "no HAP found inside $UNSIGNED_APP" >&2
  exit 1
fi

# 2. 用已签名的 HAP 重新组装 App Pack（保留原条目顺序与压缩属性）。
python3 - "$UNSIGNED_APP" "$stage/unpacked" "$stage/app-repacked.app" <<'PY'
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
  -inFile "$stage/app-repacked.app" \
  -outFile "$SIGNED_APP" \
  -signAlg SHA256withECDSA

java -jar "$JAR" verify-app \
  -inFile "$SIGNED_APP" \
  -outCertChain "$OUT_DIR/app-${PRODUCT}-cert.cer" \
  -outProfile "$OUT_DIR/app-${PRODUCT}-profile.p7b"

mkdir -p "$stage/final"
python3 - "$SIGNED_APP" "$stage/final" <<'PY'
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
cp "$SIGNED_APP" "$DEST"
ls -lh "$DEST"
