#!/bin/zsh
set -eu
cd "${0:A:h}"
umask 077

archName=$(uname -m)
target="${archName}-apple-macosx15.0"
# A copied binary can be newer than the sources but target a newer macOS.
rebuild=0
if [[ ! -x ./QQBotUtil ]] ||
   ! xcrun vtool -arch "$archName" -show-build ./QQBotUtil 2>/dev/null |
     grep -Eq '^[[:space:]]*minos[[:space:]]+15\.0(\.0)?[[:space:]]*$'; then
    rebuild=1
fi
for sourceFile in Start.command Sources/*.swift; do
    if [[ "$sourceFile" -nt ./QQBotUtil ]]; then
        rebuild=1
        break
    fi
done
if (( rebuild )); then
    swiftc -target "$target" -swift-version 5 -O Sources/*.swift -o QQBotUtil
fi
exec ./QQBotUtil
