#!/bin/zsh
# 빌드 → 공증 → Macro.zip 만들기. 먼저 notarytool store-credentials notary 가 돼 있어야 함
set -e
cd "${0:A:h}"
./build.sh
codesign -dvv build/Macro.app 2>&1 | grep -q "Developer ID" || { echo "Developer ID 인증서 없음"; exit 1; }
rm -f Macro.zip
ditto -c -k --keepParent build/Macro.app Macro.zip
xcrun notarytool submit Macro.zip --keychain-profile notary --wait
xcrun stapler staple build/Macro.app
rm Macro.zip && ditto -c -k --keepParent build/Macro.app Macro.zip
spctl -a -vv build/Macro.app
echo "공증 끝: Macro.zip"
