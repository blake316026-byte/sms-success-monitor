#!/bin/zsh
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
TEST_DIR=$(mktemp -d /tmp/sms-detached-tabs.XXXXXX)
fixture_pid=''
trap 'if [[ -n "$fixture_pid" ]]; then kill "$fixture_pid" 2>/dev/null || true; fi; rm -rf "$TEST_DIR"' EXIT
if [[ "${1:-}" == "--copies" ]]; then
  python3 - "$TEST_DIR/fixture-url" <<'PY' &
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import sys

class Fixture(BaseHTTPRequestHandler):
    def do_GET(self):
        body = b'''<!doctype html><meta charset="utf-8"><input id="draft" value="clean">
        <script>window.seedAtStart = {npg: sessionStorage.getItem('lt-user'),
        tc: sessionStorage.getItem('isLogin'), other: sessionStorage.getItem('draft-only')};</script>'''
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass

with ThreadingHTTPServer(('127.0.0.1', 0), Fixture) as server:
    Path(sys.argv[1]).write_text(f'http://127.0.0.1:{server.server_port}/fixture')
    server.serve_forever()
PY
  fixture_pid=$!
  for _ in {1..50}; do
    [[ -s "$TEST_DIR/fixture-url" ]] && break
    sleep 0.1
  done
  export SMS_MONITOR_COPY_FIXTURE_URL="$(cat "$TEST_DIR/fixture-url")"
fi
swift build >/dev/null
node --input-type=module - "$ROOT_DIR" "$TEST_DIR" <<'JS'
import fs from 'node:fs';
const [root,temp]=process.argv.slice(2);
fs.writeFileSync(temp+'/PlatformWorkspaceController.swift',
  fs.readFileSync(root+'/Sources/SMSMonitorApp/PlatformWorkspaceController.swift','utf8')+'\n'+
  fs.readFileSync(root+'/scripts/DetachedTabsWebKitCheck.swift','utf8'));
const store=fs.readFileSync(root+'/Sources/SMSMonitorApp/LocalCredentialStore.swift','utf8');
fs.writeFileSync(temp+'/LocalCredentialStore.swift',store.replace(
  'base.appendingPathComponent("SMS Platform Workbench", isDirectory: true)',
  'URL(fileURLWithPath: '+JSON.stringify(temp)+', isDirectory: true)'));
JS
sources=(Sources/SMSMonitorApp/*.swift)
sources=(${sources:#*/main.swift})
sources=(${sources:#*/PlatformWorkspaceController.swift})
sources=(${sources:#*/LocalCredentialStore.swift})
swiftc -target "$(uname -m)-apple-macosx13.0" -I .build/debug/Modules .build/debug/SMSMonitorCore.build/*.swift.o \
  "${sources[@]}" "$TEST_DIR/PlatformWorkspaceController.swift" "$TEST_DIR/LocalCredentialStore.swift" -o "$TEST_DIR/check"
"$TEST_DIR/check" | tee "$TEST_DIR/result"
rg -q '^PASS: detachable tabs complete$' "$TEST_DIR/result"
