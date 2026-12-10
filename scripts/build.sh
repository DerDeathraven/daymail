#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
xcodebuild -project Daymail.xcodeproj -scheme Daymail -configuration "${DAYMAIL_CONFIGURATION:-Release}" -destination 'platform=macOS,arch=arm64' -derivedDataPath build -clonedSourcePackagesDirPath .build/xcode-packages -jobs 4 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build "$@"
