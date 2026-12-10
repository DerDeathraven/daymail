#!/bin/bash
# Runs against a fresh in-memory GreenMail server. Requires Java and curl.
set -euo pipefail
cd "$(dirname "$0")/.."
fixture_dir=$(mktemp -d)
fixture_pid=""
ack_pid=""
cleanup() {
  if [[ -n "$fixture_pid" ]]; then kill "$fixture_pid" 2>/dev/null || true; wait "$fixture_pid" 2>/dev/null || true; fi
  if [[ -n "$ack_pid" ]]; then kill "$ack_pid" 2>/dev/null || true; wait "$ack_pid" 2>/dev/null || true; fi
  rm -rf "$fixture_dir"
}
trap cleanup EXIT
version=2.1.4
jar="$fixture_dir/greenmail.jar"
if [[ -n "${GREENMAIL_JAR:-}" ]]; then
  cp "$GREENMAIL_JAR" "$jar"
else
  curl -fsSL "https://repo.maven.apache.org/maven2/com/icegreen/greenmail-standalone/$version/greenmail-standalone-$version.jar" -o "$jar"
fi
shasum -a 256 -c <<< "65067ff5d59b4fc7a363c35019158cfadb5d208a6a4cf7bb73819d910addfe36  $jar"
for port in 48143 48025 48026; do
  if nc -z 127.0.0.1 "$port"; then echo "Loopback port $port already occupied" >&2; exit 1; fi
done
python3 Scripts/lost-ack-fixture.py >"$fixture_dir/ack.log" 2>&1 &
ack_pid=$!
java -Dgreenmail.imap.hostname=127.0.0.1 -Dgreenmail.imap.port=48143 \
  -Dgreenmail.smtp.hostname=127.0.0.1 -Dgreenmail.smtp.port=48025 \
  -Dgreenmail.users=reader:fixture@example.org,other:fixture@example.org,rules:fixture@example.org -jar "$jar" >"$fixture_dir/server.log" 2>&1 &
fixture_pid=$!
for _ in {1..100}; do
  if ! kill -0 "$fixture_pid" 2>/dev/null; then cat "$fixture_dir/server.log"; exit 1; fi
  if nc -z 127.0.0.1 48143 && nc -z 127.0.0.1 48025; then break; fi
  sleep 0.1
done
if [[ "${BRIDGE_MAIL_FIXTURE:-0}" == 1 ]]; then
  cd ../..
  # Xcode’s standalone package scheme includes package tests and compiles the
  # Metal shaders with the installed Xcode Metal toolchain.
  root="$PWD"
  project="$root/.build/mail-integration-package"
  mkdir -p "$project/Sources/DaymailBridge" "$project/Sources/DaymailAlertSupport" "$project/Tests/DaymailBridgeTests"
  rsync -a --delete Sources/DaymailBridge/ "$project/Sources/DaymailBridge/"
  rsync -a --delete Sources/DaymailAlertSupport/ "$project/Sources/DaymailAlertSupport/"
  rsync -a --delete Tests/DaymailBridgeTests/ "$project/Tests/DaymailBridgeTests/"
  rsync -a Package.resolved "$project/"
  python3 - "$root" "$project" <<'PYTHON'
import json
from pathlib import Path
import sys
root, project = map(Path, sys.argv[1:])
manifest = (root / "Package.swift").read_text()
for package in ("MailStore", "MailTransportKit", "MailIntelligence"):
    manifest = manifest.replace('"Packages/' + package + '"', json.dumps(str(root / "Packages" / package)))
target = project / "Package.swift"
if not target.exists() or target.read_text() != manifest:
    target.write_text(manifest)
PYTHON
  cd "$project"
  # Optional local model cache contains Models/<verified revision>.
  if [[ -n "${MAIL_AI_MODEL_CACHE:-}" ]]; then
    export TEST_RUNNER_BRIDGE_MAIL_MODEL_CACHE="$MAIL_AI_MODEL_CACHE"
  fi
  TEST_RUNNER_BRIDGE_MAIL_FIXTURE=1 TEST_RUNNER_BRIDGE_MAIL_FIXTURE_DIRECTORY="$fixture_dir" xcodebuild -scheme DaymailBridge-Package \
    -destination platform=macOS,arch=arm64 -derivedDataPath "$root/.build/integration" \
    -clonedSourcePackagesDirPath "$root/.build/xcode-packages" -onlyUsePackageVersionsFromResolvedFile \
    -parallel-testing-enabled NO -jobs 4 test | tee "$fixture_dir/tests.log"
  grep -q 'completeMailboxWorkflowSurvivesRestart() passed' "$fixture_dir/tests.log"
  if [[ -n "${MAIL_AI_MODEL_CACHE:-}" ]]; then
    grep -q 'ownerDefinedRuleFilesOnlyVerifiedMail() passed' "$fixture_dir/tests.log"
  fi
else
  MAIL_FIXTURE_TEST=1 swift test --jobs 4
fi
