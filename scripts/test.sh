#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

bash "$SCRIPT_DIR/build.sh" build
bash "$SCRIPT_DIR/build.sh" build test
node "$SCRIPT_DIR/local-stack.test.js"
node "$SCRIPT_DIR/release-store-smoke.js"
node "$SCRIPT_DIR/native-tls-security-smoke.mjs"
node --test "$SCRIPT_DIR/../tests/release-store-proxy.test.mjs"
node "$SCRIPT_DIR/run-local-package-manager-tests.js" --all
node --test \
  "$SCRIPT_DIR/stdio-redirection.test.js" \
  "$SCRIPT_DIR/r2-settings.test.js" \
  "$SCRIPT_DIR/release-contract.test.js" \
  "$SCRIPT_DIR/release-version.test.js" \
  "$SCRIPT_DIR/verify-linux-glibc.test.js" \
  "$SCRIPT_DIR/verify-macos-deployment-target.test.js"
node --test --test-concurrency=1 \
  "$SCRIPT_DIR/../tests/storage-contract.test.js" \
  "$SCRIPT_DIR/../tests/bun-script-runner.test.mjs" \
  "$SCRIPT_DIR/../tests/package-manager-selected-runtime.test.mjs" \
  "$SCRIPT_DIR/../tests/electrobun/default-runtime.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/helper-runtime.test.js"
node --test --test-concurrency=1 \
  "$SCRIPT_DIR/../tests/electrobun/build-lifecycle-lock.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/spark-aot.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/native-zig-cache.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/native-rust-cache.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/cross-architecture-build.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/decorator-bundle.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/init-scaffold.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/javascript-sdk-subpaths.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/managed-build-config.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/managed-deploy.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/managed-native.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/non-index-main-entrypoint.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/published-platform-artifact.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/tsconfig-path-alias-bundle.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/update-command.test.js" \
  "$SCRIPT_DIR/../tests/electrobun/v2-devkit-sync.test.js"
node --test "$SCRIPT_DIR/zig-hostname-connect-patch.test.js"
node --test "$SCRIPT_DIR/zig-tls-patch.test.js"
