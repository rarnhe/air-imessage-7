#!/usr/bin/env bash
set -euo pipefail
root="$(cd .. && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
for tool in od awk; do ln -s "$(command -v "$tool")" "$tmp/$tool"; done
printf 'const s = "中文\\n";\r\n' > "$tmp/config file.js"
cat "$root/src/daemon/config.js" >> "$tmp/config file.js"
PATH="$tmp" /bin/bash -s -- "$tmp/config file.js" < <(tr -d '\r' < "$root/scripts/embed-config.sh") > "$tmp/config.inc"
cat > "$tmp/check.c" <<'C'
#include <stdio.h>
static const unsigned char bytes[] = {
#include "config.inc"
};
int main(void) {
    if (bytes[sizeof(bytes)-1] != 0) return 1;
    return fwrite(bytes, 1, sizeof(bytes)-1, stdout) != sizeof(bytes)-1;
}
C
"${CC:-cc}" "$tmp/check.c" -o "$tmp/check"
"$tmp/check" | cmp - "$tmp/config file.js"
echo '[PASS] Config embedded without Node and byte-for-byte verified'
