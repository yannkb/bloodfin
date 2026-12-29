#!/bin/sh
# Makes the certificate that signs Bloodfin, once, in this Mac's Keychain. It is our own, not Apple's: macOS still blocks the
# first start of a download, but it knows each later build for the same app, so the Keychain doesn't ask again after an update.
# Keep the file it writes, and its password: with another certificate everyone is asked once more.
set -eu
backup="${1:?where to write the backup, such as ~/bloodfin-signing.p12}"
if security find-identity -p codesigning | grep -q '"Bloodfin"'; then echo "identity: there is one already" >&2; exit 1; fi
if [ -e "$backup" ]; then echo "identity: $backup is there already" >&2; exit 1; fi
umask 077
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=Bloodfin\n[ext]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n' > "$tmp/conf"
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$tmp/conf" -keyout "$tmp/key" -out "$tmp/cert" 2>/dev/null
password=$(/usr/bin/openssl rand -hex 16)
printf '%s' "$password" > "$tmp/password"
/usr/bin/openssl pkcs12 -export -name Bloodfin -inkey "$tmp/key" -in "$tmp/cert" -out "$tmp/p12" -passout "file:$tmp/password"
cp "$tmp/p12" "$backup"
security import "$tmp/p12" -f pkcs12 -P "$password" -T /usr/bin/codesign >/dev/null || { rm -f "$backup"; exit 1; }
echo "The certificate is in the Keychain, a backup in $backup. The password of the backup, to be kept elsewhere: $password"
