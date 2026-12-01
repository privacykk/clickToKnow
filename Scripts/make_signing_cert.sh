#!/bin/bash
# 生成本机专用的自签名代码签名证书（一次性），让 .app 的辅助功能（TCC）授权在覆盖安装后保持有效。
#
# 为什么需要：系统把辅助功能授权按「代码签名要求（csreq）」记录。
#   - ad-hoc 签名的要求就是二进制 cdhash → 每次重新打包 cdhash 都变，系统设置里的旧条目
#     随即失效，表现就是「列表里还有 ClickToKnow，却显示未授权」；
#   - 用固定证书签名后，要求变成「bundle id + 证书叶子哈希」→ 跨版本稳定，覆盖安装无需重授权。
#
# 用法：
#   ./Scripts/make_signing_cert.sh                 # 创建（已存在则直接跳过，可反复执行）
#   CERT_NAME="XXX" ./Scripts/make_signing_cert.sh # 自定义证书名
set -euo pipefail

CERT_NAME="${CERT_NAME:-ClickToKnow Local Signing}"
KEYCHAIN="${KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
DAYS="${DAYS:-3650}"

# 取「可签名的有效身份」里本证书的 SHA-1（空 = 当前不能用于签名）
valid_identity_hash() {
    security find-identity -v -p codesigning 2>/dev/null \
        | awk -v want="\"$CERT_NAME\"" 'index($0, want) { print $2; exit }'
}

# 取钥匙串里所有同名证书的 SHA-1（含已导入但未受信任的）。
# 幂等判断必须按这个口径：只查「有效身份」会把「导入了但信任没加上」误判成「没有证书」，
# 于是又生成一张同名证书，之后 codesign 按名字签名直接报 ambiguous（打包中断、不出 dmg）。
cert_hashes() {
    security find-certificate -a -c "$CERT_NAME" -Z 2>/dev/null \
        | awk -F': ' '/^SHA-1 hash:/ { print $2 }'
}

# 按 SHA-1 导出单张证书的 PEM；-Z 输出的哈希行不能混进 PEM，否则解析失败
cert_pem_by_hash() {
    security find-certificate -a -c "$CERT_NAME" -Z -p 2>/dev/null | awk -v want="$1" '
        /^SHA-1 hash:/ { cur = $3; next }
        cur == want { print }'
}

print_manual_trust_steps() {
    cat >&2 <<EOF

手动补信任（只需做一次）：
  1. 打开「钥匙串访问」→ 左侧「登录」→「证书」分类，找到「${CERT_NAME}」
  2. 双击打开 → 展开「信任」→「代码签名」选择「始终信任」→ 关闭窗口并输入登录密码
  3. 重新运行本脚本验证：./Scripts/make_signing_cert.sh
EOF
}

# 已有可用签名身份 → 无操作
VALID_HASH="$(valid_identity_hash)"
if [ -n "$VALID_HASH" ]; then
    echo "签名身份已存在：${CERT_NAME}（${VALID_HASH}，无需重复创建）"
    exit 0
fi

[ -f "$KEYCHAIN" ] || { echo "找不到登录钥匙串：$KEYCHAIN" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

EXISTING_HASHES="$(cert_hashes)"
EXISTING_COUNT="$(printf '%s\n' "$EXISTING_HASHES" | grep -c . || true)"

# 证书已在钥匙串里只是没受信任：补信任即可，绝不重复生成
if [ "$EXISTING_COUNT" = "1" ]; then
    echo "==> 钥匙串里已有同名证书（${EXISTING_HASHES}）但未受信任，补信任后不再新建"
    cert_pem_by_hash "$EXISTING_HASHES" > "$WORK/existing.pem"
    echo "    可能弹出授权框，输入登录密码并允许"
    if security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" \
            "$WORK/existing.pem" >/dev/null 2>&1; then
        TRUSTED_HASH="$(valid_identity_hash)"
        if [ -n "$TRUSTED_HASH" ]; then
            echo "==> 完成：${CERT_NAME}（${TRUSTED_HASH}）已是有效的代码签名身份"
            echo "    之后 ./Scripts/package.sh 会自动用它签名，覆盖安装不再丢辅助功能授权"
            exit 0
        fi
    fi
    echo "证书已导入但自动补信任失败" >&2
    print_manual_trust_steps
    exit 1
fi

# 同名证书多张：不能自动补信任（补完两张都有效，codesign 依旧 ambiguous），交给人来收敛
if [ "$EXISTING_COUNT" -gt 1 ] 2>/dev/null; then
    echo "==> 钥匙串里有 ${EXISTING_COUNT} 张同名证书，且都不是有效签名身份：" >&2
    printf '%s\n' "$EXISTING_HASHES" | sed 's/^/      /' >&2
    cat >&2 <<EOF

同名证书多于一张时，codesign 按名字签名会报 ambiguous，打包会中断在签名步骤。
请只保留一张（一般保留最新那张），删除其余：
    security delete-certificate -Z <要删除的哈希> "${KEYCHAIN}"
删完在「钥匙串访问 → 登录 → 证书」里确认只剩一张，再重新运行本脚本补信任。
EOF
    exit 1
fi

command -v openssl >/dev/null || { echo "缺少 openssl，无法生成证书" >&2; exit 1; }

# 私钥导出密码只用一次，落在临时目录，脚本结束即删
PASS="$(openssl rand -hex 16)"

echo "==> 生成自签名证书：${CERT_NAME}（有效期 ${DAYS} 天）"
openssl req -x509 -newkey rsa:2048 -nodes -days "$DAYS" \
    -keyout "$WORK/key.pem" -out "$WORK/cert.pem" \
    -subj "/CN=$CERT_NAME" \
    -addext "basicConstraints=critical,CA:true" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=critical,codeSigning" >/dev/null 2>&1
openssl pkcs12 -export -out "$WORK/cert.p12" \
    -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -passout "pass:$PASS" >/dev/null 2>&1

echo "==> 导入登录钥匙串（-A 允许 codesign 直接取用，避免每次签名弹密码框）"
security import "$WORK/cert.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign -A >/dev/null

echo "==> 添加代码签名信任（可能弹出授权框，输入登录密码并允许）"
if ! security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$WORK/cert.pem"; then
    echo "自动添加信任失败；证书已留在钥匙串，重跑本脚本会走「补信任」分支" >&2
    print_manual_trust_steps
    exit 1
fi

if [ -n "$(valid_identity_hash)" ]; then
    echo "==> 完成：$CERT_NAME 已是有效的代码签名身份"
    echo "    之后 ./Scripts/package.sh 会自动用它签名，覆盖安装不再丢辅助功能授权"
else
    echo "证书已导入但仍是无效身份" >&2
    print_manual_trust_steps
    exit 1
fi
