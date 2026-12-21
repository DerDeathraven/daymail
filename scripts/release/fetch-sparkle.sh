#!/bin/bash
# Keep the release tool independent from the build's writable SwiftPM checkout.
set -euo pipefail
export PATH=/usr/bin:/bin
mkdir -p "$1"
cd "$1"
curl -qfsSL --proto '=https' --proto-redir '=https' --retry 3 --max-time 120 \
  https://github.com/sparkle-project/Sparkle/releases/download/2.11.0/Sparkle-for-Swift-Package-Manager.zip -o sparkle.zip
echo 'f5328479d1cc4474e22ee872b4bba05f1db736490aedf9edfa50cf07f98a6c15  sparkle.zip' | shasum -a 256 -c -
unzip -q sparkle.zip bin/sign_update
test -x bin/sign_update
