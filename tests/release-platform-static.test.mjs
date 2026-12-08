import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import test from 'node:test';

const repoRoot = path.resolve(import.meta.dirname, '..');
const read = (relativePath) => readFileSync(path.join(repoRoot, relativePath), 'utf8').replaceAll('\r\n', '\n');

test('Native SDK validation launches its JavaScript CLI through Node on every OS', () => {
  const source = read('scripts/resolve-native-sdk-path.mjs');

  assert.match(source, /execFileSync\(process\.execPath,\s*\[/);
  assert.match(source, /path\.join\(sdkPath,\s*'bin',\s*'native\.js'\)/);
});

test('Native SDK tests do not link the production Objective-C host into the test runner', () => {
  const source = read('build.zig');

  assert.match(source, /const tests\s*=\s*b\.addTest\(\.\{\s*\.root_module\s*=\s*test_sdk_mod/s);
  assert.doesNotMatch(source, /const tests\s*=\s*b\.addTest\(\.\{\s*\.root_module\s*=\s*app_mod/s);
  assert.match(source, /native_sdk_mod\.addImport\("terminal_vt",\s*externalModule\(b,\s*target,\s*optimize,\s*native_sdk_path,\s*"src\/runtime\/terminal_vt_stub\.zig"\)\)/);
  assert.match(source, /const test_sdk_mod\s*=\s*nativeSdkModule\(b,\s*target,\s*\.Debug,\s*native_sdk_path\)/);
  assert.match(source, /addSqliteEngine\(b,\s*test_sdk_mod,\s*native_sdk_path\)/);
  assert.match(source, /test_sdk_mod\.addFrameworkPath\(\.\{\s*\.cwd_relative\s*=\s*b\.pathJoin\(&\.\{\s*sysroot,\s*"System\/Library\/Frameworks"\s*\}\)/s);
  assert.match(source, /test_sdk_mod\.addCSourceFile\(\.\{\s*\.file\s*=\s*nativeSdkPath\(b,\s*native_sdk_path,\s*"src\/platform\/macos\/image_fit_test\.m"\)/s);
});

test('Windows OAuth deadline socket tests avoid the Zig 0.16 cancellation panic', () => {
  const source = read('tests/oauth.test.zig');

  assert.match(source, /test "partial loopback request cannot outlive callback deadline" \{[\s\S]{0,300}if \(builtin\.os\.tag == \.windows\) return;/);
  assert.match(source, /test "partial request times out before a valid callback arrives" \{[\s\S]{0,300}if \(builtin\.os\.tag == \.windows\) return;/);
});

test('static workflow checks normalize Windows checkout line endings', () => {
  const source = read('tests/desktop-shell-static.test.mjs');

  assert.match(source, /replaceAll\('\\r\\n', '\\n'\)/);
});

test('macOS builds use supported Intel and Apple Silicon runner labels', () => {
  const source = read('.github/workflows/release-desktop.yml');

  assert.match(source, /build-macos-x64:[\s\S]*?runs-on:\s*macos-15-intel/);
  assert.match(source, /build-macos-arm64:[\s\S]*?runs-on:\s*macos-15\s*\n/);
  assert.doesNotMatch(source, /build-macos-arm64:[\s\S]*?runs-on:\s*macos-14\s*\n/);
});
