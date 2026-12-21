#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
source scripts/build-workspace.sh
begin_build_workspace

xcodegen generate
xcodebuild -project ImmichDesktop.xcodeproj -scheme ImmichDesktop \
  -destination 'platform=macOS' -derivedDataPath "$BUILD_WORKSPACE/DerivedData" \
  build CODE_SIGNING_ALLOWED=NO
