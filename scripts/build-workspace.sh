#!/bin/bash
# Sourced by command-line builds. Never unregister or delete apps outside the
# private workspace these scripts create.

begin_build_workspace() {
  local parent=${TMPDIR:-/tmp}
  BUILD_WORKSPACE=$(mktemp -d "${parent%/}/immichdesktop-build.XXXXXX")
  trap cleanup_build_workspace EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

cleanup_build_workspace() {
  local path
  local lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  while IFS= read -r -d '' path; do
    "$lsregister" -u "$path" >/dev/null 2>&1 || true
  done < <(find "$BUILD_WORKSPACE" -type d -name ImmichDesktop.app -prune -print0)
  rm -rf -- "$BUILD_WORKSPACE"
}
