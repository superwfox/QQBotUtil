#!/bin/zsh
set -eu
cd "${0:A:h}"
umask 077
for sourceFile in Sources/*.swift; do
    if [[ ! -x ./QQBotUtil || "$sourceFile" -nt ./QQBotUtil ]]; then
        swiftc -swift-version 5 -O Sources/*.swift -o QQBotUtil
        break
    fi
done
exec ./QQBotUtil
