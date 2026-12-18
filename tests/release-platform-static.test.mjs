import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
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

test('desktop release tests run app-owned suites without importing the Native SDK test root', () => {
  const source = read('build.zig');

  assert.match(source, /const test_step\s*=\s*b\.step\("test",\s*"Run tests"\)/);
  assert.doesNotMatch(source, /b\.addTest\(\.\{\s*\.root_module\s*=\s*(?:native_sdk_mod|test_sdk_mod)/s);
  assert.match(source, /const oauth_tests\s*=\s*b\.addTest\(\.\{\s*\.root_module\s*=\s*oauth_tests_mod/s);
  assert.match(source, /const url_policy_tests\s*=\s*b\.addTest\(\.\{\s*\.root_module\s*=\s*url_policy_tests_mod/s);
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

test('Git preserves the signed Skill catalog bytes on Windows checkouts', () => {
  const output = execFileSync(
    'git',
    ['check-attr', 'eol', '--', 'tests/fixtures/skills/registry-v1.json'],
    { cwd: repoRoot, encoding: 'utf8' },
  ).trim();

  assert.equal(output, 'tests/fixtures/skills/registry-v1.json: eol: lf');
});

test('macOS builds use supported Intel and Apple Silicon runner labels', () => {
  const source = read('.github/workflows/release-desktop.yml');

  assert.match(source, /build-macos-x64:[\s\S]*?runs-on:\s*macos-15-intel/);
  assert.match(source, /build-macos-arm64:[\s\S]*?runs-on:\s*macos-15\s*\n/);
  assert.doesNotMatch(source, /build-macos-arm64:[\s\S]*?runs-on:\s*macos-14\s*\n/);
});

test('desktop packaging accepts only a published stable Studio release with one reservation manifest', () => {
  const source = read('.github/workflows/release-desktop.yml');

  assert.match(source, /if \(shell\.draft \|\| shell\.prerelease\)/);
  assert.match(source, /assets\.length !== 1/);
  assert.doesNotMatch(source, /release\.assets\?\.length !== 1/);
  assert.doesNotMatch(source, /shell\.target_commitish !== process\.env\.WEB_COMMIT/);
  assert.match(source, /\['reserved', 'desktop_ready'\]/);
});
