#!/bin/bash
# 이 Mac에서만 쓰는 자체 서명 인증서("Allspot Local Signing")를 로그인 키체인에 만든다.
#
# 왜 필요한가: 인증서 없이 빌드하면 임시(ad-hoc) 서명이 되어 빌드할 때마다 앱의 신원이 바뀐다.
# 그러면 macOS가 "전체 디스크 접근" 같은 권한을 새로 설치할 때마다 다시 묻고,
# 시스템 설정에서 권한을 켜는 순간 앱을 끝냈다가 다시 연다.
# 같은 인증서로 서명하면 신원이 그대로라 권한이 유지된다.
#
# 한 번만 실행하면 된다. 그 뒤 scripts/build-app.sh가 이 인증서를 알아서 쓴다.
# 처음 서명할 때 키체인이 codesign의 키 사용을 물으면 "항상 허용"을 고른다.
# 지우려면: 키체인 접근 앱에서 "Allspot Local Signing" 인증서와 키를 삭제한다.
set -euo pipefail

NAME="Allspot Local Signing"
if security find-certificate -c "$NAME" >/dev/null 2>&1; then
  echo "이미 있음: $NAME"
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF

PASS="$(uuidgen)"
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -config "$TMP/cert.cnf" -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -name "$NAME" -out "$TMP/identity.p12" -passout "pass:$PASS"
security import "$TMP/identity.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
  -P "$PASS" -T /usr/bin/codesign >/dev/null

echo "만듦: $NAME (로그인 키체인)"
echo "이제 scripts/install.sh를 다시 실행하면 이 인증서로 서명한다."
