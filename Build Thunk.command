#!/bin/bash
# Double-click this file to build Thunk and install it in Applications.
cd "$(dirname "$0")" || exit 1
mkdir -p logs
{
  echo "date: $(date)"
  echo "macOS: $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
  echo "arch: $(uname -m)"
  echo "model: $(sysctl -n hw.model)"
  echo "chip: $(sysctl -n machdep.cpu.brand_string)"
  echo "developer dir: $(xcode-select -p 2>&1)"
  echo "node: $(command -v node) $(node -v 2>/dev/null)"
  echo "npx: $(command -v npx)"
  echo "quarantine on this file: $(xattr -p com.apple.quarantine "$0" 2>/dev/null || echo none)"
} > logs/env.txt 2>&1
script -q logs/build.txt bash -c 'bash build.sh; echo "exit: $?"'
echo
echo "You can close this window."
