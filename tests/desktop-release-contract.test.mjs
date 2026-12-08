import assert from 'node:assert/strict';
import test from 'node:test';

import {
  createGeneratedAppManifest,
  expectedArtifactNames,
  parseReleaseInputs,
} from '../scripts/desktop-release-contract.mjs';

const validInputs = {
  productVersion: '0.5.1',
  webCommit: '1111111111111111111111111111111111111111',
  desktopCommit: '2222222222222222222222222222222222222222',
  protocolVersion: '2',
  releaseId: '4e6908de-0e2b-48d8-a98c-7c5183807b9a',
};

test('parses canonical desktop release inputs', () => {
  assert.deepEqual(parseReleaseInputs(validInputs), {
    ...validInputs,
    protocolVersion: 2,
  });
});

test('rejects product versions that are not stable SemVer', () => {
  for (const productVersion of ['v0.5.1', '0.5.1-rc.1', '0.5.1+build.7', '0.5', '01.5.1']) {
    assert.throws(
      () => parseReleaseInputs({ ...validInputs, productVersion }),
      /product version/i,
      productVersion,
    );
  }
});

test('rejects commits that are not full lowercase SHA-1 values', () => {
  for (const field of ['webCommit', 'desktopCommit']) {
    for (const commit of ['1'.repeat(39), 'A'.repeat(40), 'g'.repeat(40)]) {
      assert.throws(
        () => parseReleaseInputs({ ...validInputs, [field]: commit }),
        new RegExp(field, 'i'),
        `${field}: ${commit}`,
      );
    }
  }
});

test('rejects protocol versions that are not positive integers', () => {
  for (const protocolVersion of ['0', '-1', '2.0', '2beta', '', Number.NaN]) {
    assert.throws(
      () => parseReleaseInputs({ ...validInputs, protocolVersion }),
      /protocol version/i,
      String(protocolVersion),
    );
  }
});

test('rejects release IDs that are not canonical UUIDs', () => {
  for (const releaseId of [
    '4e6908de-0e2b-48d8-a98c-7c5183807b9',
    '4E6908DE-0E2B-48D8-A98C-7C5183807B9A',
    'not-a-uuid',
  ]) {
    assert.throws(
      () => parseReleaseInputs({ ...validInputs, releaseId }),
      /release id/i,
      releaseId,
    );
  }
});

test('returns the exact release artifact names', () => {
  assert.deepEqual(expectedArtifactNames('0.5.1'), [
    'Keco-Studio-0.5.1-macos-arm64.dmg',
    'Keco-Studio-0.5.1-macos-x64.dmg',
    'Keco-Studio-Setup-0.5.1-windows-x64.exe',
    'desktop-release.json',
  ]);
  assert.throws(() => expectedArtifactNames('v0.5.1'), /product version/i);
});

test('creates a versioned app manifest without mutating its source', () => {
  const source = {
    name: 'keco-studio',
    version: '0.0.0',
    platforms: ['macos', 'windows'],
  };

  const generated = createGeneratedAppManifest(source, '0.5.1');

  assert.deepEqual(generated, {
    name: 'keco-studio',
    version: '0.5.1',
    platforms: ['macos', 'windows'],
  });
  generated.platforms.push('linux');
  assert.deepEqual(source, {
    name: 'keco-studio',
    version: '0.0.0',
    platforms: ['macos', 'windows'],
  });
  assert.throws(() => createGeneratedAppManifest(source, '0.5.1-rc.1'), /product version/i);
});
