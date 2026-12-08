import assert from 'node:assert/strict';
import { mkdtemp, readFile, rename, rm, unlink, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import { createDesktopReleaseMetadata } from '../scripts/create-desktop-release-metadata.mjs';
import { verifyDesktopReleaseMetadata } from '../scripts/verify-desktop-release-metadata.mjs';

const releaseInputs = {
  productVersion: '0.5.1',
  releaseId: '4e6908de-0e2b-48d8-a98c-7c5183807b9a',
  webCommit: '1111111111111111111111111111111111111111',
  desktopCommit: '2222222222222222222222222222222222222222',
  protocolVersion: '2',
};

const installerContents = new Map([
  ['Keco-Studio-0.5.1-macos-arm64.dmg', 'arm64'],
  ['Keco-Studio-0.5.1-macos-x64.dmg', 'x64'],
  ['Keco-Studio-Setup-0.5.1-windows-x64.exe', 'windows'],
]);

async function createFixture() {
  const assetDirectory = await mkdtemp(path.join(os.tmpdir(), 'keco-desktop-release-'));
  for (const [name, contents] of installerContents) {
    await writeFile(path.join(assetDirectory, name), contents);
  }
  return {
    assetDirectory,
    metadataPath: path.join(assetDirectory, 'desktop-release.json'),
    cleanup: () => rm(assetDirectory, { recursive: true, force: true }),
  };
}

async function generateFixture(fixture) {
  return createDesktopReleaseMetadata({
    assetDirectory: fixture.assetDirectory,
    outputPath: fixture.metadataPath,
    ...releaseInputs,
  });
}

test('generates deterministic sorted desktop release metadata', async (t) => {
  const fixture = await createFixture();
  t.after(fixture.cleanup);

  const metadata = await generateFixture(fixture);

  assert.deepEqual(metadata, {
    schemaVersion: 1,
    productVersion: '0.5.1',
    releaseId: '4e6908de-0e2b-48d8-a98c-7c5183807b9a',
    webCommit: '1111111111111111111111111111111111111111',
    desktopCommit: '2222222222222222222222222222222222222222',
    desktopProtocolVersion: 2,
    releaseUrl: 'https://github.com/Keco-Studio/keco-desktop/releases/tag/v0.5.1',
    assets: [
      {
        name: 'Keco-Studio-0.5.1-macos-arm64.dmg',
        size: 5,
        sha256: 'f69162950f235e3cdbbad33f1f912d1a504be90d8a37d002c735d6f3e3882265',
      },
      {
        name: 'Keco-Studio-0.5.1-macos-x64.dmg',
        size: 3,
        sha256: '5609f728403e197bb255ef50c62aeabb1f93b09f7b7c379903440b65cd4319cb',
      },
      {
        name: 'Keco-Studio-Setup-0.5.1-windows-x64.exe',
        size: 7,
        sha256: '340d600392818df2413382dc7d8325c360d83ea49a262d31760348484bbc10b5',
      },
    ],
  });
  assert.equal(
    await readFile(fixture.metadataPath, 'utf8'),
    `${JSON.stringify(metadata, null, 2)}\n`,
  );
});

test('verifies metadata against release inputs and installer bytes', async (t) => {
  const fixture = await createFixture();
  t.after(fixture.cleanup);
  const generated = await generateFixture(fixture);

  const verified = await verifyDesktopReleaseMetadata({
    assetDirectory: fixture.assetDirectory,
    metadataPath: fixture.metadataPath,
    ...releaseInputs,
  });

  assert.deepEqual(verified, generated);
});

test('rejects missing, extra, renamed, and modified release assets', async (t) => {
  const mutations = [
    {
      name: 'missing',
      mutate: (fixture) => unlink(path.join(fixture.assetDirectory, 'Keco-Studio-0.5.1-macos-x64.dmg')),
      error: /release assets/i,
    },
    {
      name: 'extra',
      mutate: (fixture) => writeFile(path.join(fixture.assetDirectory, 'notes.txt'), 'unexpected'),
      error: /release assets/i,
    },
    {
      name: 'renamed',
      mutate: (fixture) => rename(
        path.join(fixture.assetDirectory, 'Keco-Studio-0.5.1-macos-arm64.dmg'),
        path.join(fixture.assetDirectory, 'Keco-Studio-0.5.1-macos-aarch64.dmg'),
      ),
      error: /release assets/i,
    },
    {
      name: 'modified',
      mutate: (fixture) => writeFile(
        path.join(fixture.assetDirectory, 'Keco-Studio-Setup-0.5.1-windows-x64.exe'),
        'changed',
      ),
      error: /sha-256/i,
    },
  ];

  for (const mutation of mutations) {
    await t.test(mutation.name, async (t) => {
      const fixture = await createFixture();
      t.after(fixture.cleanup);
      await generateFixture(fixture);
      await mutation.mutate(fixture);

      await assert.rejects(
        verifyDesktopReleaseMetadata({
          assetDirectory: fixture.assetDirectory,
          metadataPath: fixture.metadataPath,
          ...releaseInputs,
        }),
        mutation.error,
      );
    });
  }
});

test('rejects unknown metadata fields and mismatched release inputs', async (t) => {
  const fixture = await createFixture();
  t.after(fixture.cleanup);
  const metadata = await generateFixture(fixture);
  await writeFile(fixture.metadataPath, `${JSON.stringify({ ...metadata, unexpected: true }, null, 2)}\n`);

  await assert.rejects(
    verifyDesktopReleaseMetadata({
      assetDirectory: fixture.assetDirectory,
      metadataPath: fixture.metadataPath,
      ...releaseInputs,
    }),
    /unknown metadata field/i,
  );

  await writeFile(fixture.metadataPath, `${JSON.stringify(metadata, null, 2)}\n`);
  await assert.rejects(
    verifyDesktopReleaseMetadata({
      assetDirectory: fixture.assetDirectory,
      metadataPath: fixture.metadataPath,
      ...releaseInputs,
      webCommit: '3333333333333333333333333333333333333333',
    }),
    /web commit/i,
  );
});

test('rejects metadata with non-deterministic asset ordering', async (t) => {
  const fixture = await createFixture();
  t.after(fixture.cleanup);
  const metadata = await generateFixture(fixture);
  metadata.assets.reverse();
  await writeFile(fixture.metadataPath, `${JSON.stringify(metadata, null, 2)}\n`);

  await assert.rejects(
    verifyDesktopReleaseMetadata({
      assetDirectory: fixture.assetDirectory,
      metadataPath: fixture.metadataPath,
      ...releaseInputs,
    }),
    /sorted/i,
  );
});
