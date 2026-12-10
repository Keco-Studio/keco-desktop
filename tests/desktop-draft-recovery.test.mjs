import assert from 'node:assert/strict';
import { copyFile, mkdtemp, mkdir, readFile, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import { planDesktopDraftAssets } from '../scripts/plan-desktop-draft-assets.mjs';
import { expectedArtifactNames } from '../scripts/desktop-release-contract.mjs';
import { createDesktopReleaseMetadata } from '../scripts/create-desktop-release-metadata.mjs';
import { verifyDesktopDraftAttestation } from '../scripts/verify-desktop-draft-attestation.mjs';

const identity = {
  productVersion: '0.5.1',
  webCommit: '1111111111111111111111111111111111111111',
  desktopCommit: '2222222222222222222222222222222222222222',
  protocolVersion: 2,
  releaseId: '4e6908de-0e2b-48d8-a98c-7c5183807b9a',
};

test('keeps existing installers and returns only missing installer paths', async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'keco-draft-assets-'));
  const desired = path.join(root, 'desired');
  const existing = path.join(root, 'existing');
  await mkdir(desired);
  await mkdir(existing);
  const names = expectedArtifactNames('0.5.1');
  for (const [index, name] of names.entries()) await writeFile(path.join(desired, name), `asset-${index}`);
  for (const name of names.slice(0, 2)) await writeFile(path.join(existing, name), await readFile(path.join(desired, name)));

  await expectPlan(
    planDesktopDraftAssets({ desiredDirectory: desired, existingDirectory: existing, existingNames: names.slice(0, 2), productVersion: '0.5.1' }),
    {
      metadataPresent: false,
      missingInstallerPaths: names.slice(2).filter(name => name !== 'desktop-release.json').map(name => path.join(desired, name)),
    },
  );
});

test('uses an existing installer as canonical even when a rebuilt artifact has different bytes', async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'keco-draft-conflict-'));
  const desired = path.join(root, 'desired');
  const existing = path.join(root, 'existing');
  await mkdir(desired);
  await mkdir(existing);
  const names = expectedArtifactNames('0.5.1');
  for (const name of names) await writeFile(path.join(desired, name), 'expected');
  await writeFile(path.join(existing, names[0]), 'conflict');

  const plan = await planDesktopDraftAssets({
    desiredDirectory: desired,
    existingDirectory: existing,
    existingNames: [names[0]],
    productVersion: '0.5.1',
  });

  assert.equal((await readFile(path.join(desired, names[0]), 'utf8')), 'conflict');
  assert.equal(plan.metadataPresent, false);
});

test('rejects metadata uploaded before all installers', async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'keco-draft-metadata-order-'));
  const desired = path.join(root, 'desired');
  const existing = path.join(root, 'existing');
  await mkdir(desired);
  await mkdir(existing);
  const names = expectedArtifactNames('0.5.1');
  for (const name of names) await writeFile(path.join(desired, name), 'rebuilt');
  await writeFile(path.join(existing, 'desktop-release.json'), '{}');

  await assert.rejects(
    planDesktopDraftAssets({ desiredDirectory: desired, existingDirectory: existing, existingNames: ['desktop-release.json'], productVersion: '0.5.1' }),
    /metadata.*installers/i,
  );
});

test('restores a complete metadata-last draft without rebuilding any asset identity', async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'keco-draft-complete-'));
  const desired = path.join(root, 'desired');
  const existing = path.join(root, 'existing');
  await mkdir(desired);
  await mkdir(existing);
  const names = expectedArtifactNames('0.5.1');
  for (const name of names) {
    await writeFile(path.join(desired, name), `rebuilt-${name}`);
    await writeFile(path.join(existing, name), `existing-${name}`);
  }

  const plan = await planDesktopDraftAssets({ desiredDirectory: desired, existingDirectory: existing, existingNames: names, productVersion: '0.5.1' });

  assert.deepEqual(plan, { metadataPresent: true, missingInstallerPaths: [] });
  for (const name of names) assert.equal(await readFile(path.join(desired, name), 'utf8'), `existing-${name}`);
});

test('accepts an existing installer only when a release-identity attestation covers its bytes', async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'keco-draft-attestation-'));
  const attested = path.join(root, 'attested');
  const existing = path.join(root, 'existing');
  await mkdir(attested);
  await mkdir(existing);
  const installerNames = expectedArtifactNames(identity.productVersion).filter(name => name !== 'desktop-release.json');
  for (const [index, name] of installerNames.entries()) await writeFile(path.join(attested, name), `original-installer-${index}`);
  const attestationPath = path.join(root, 'attestation.json');
  await createDesktopReleaseMetadata({ assetDirectory: attested, outputPath: attestationPath, ...identity });
  await copyFile(path.join(attested, installerNames[0]), path.join(existing, installerNames[0]));

  await assert.doesNotReject(verifyDesktopDraftAttestation({
    existingDirectory: existing,
    existingNames: [installerNames[0]],
    attestationPath,
    ...identity,
  }));

  await writeFile(path.join(existing, installerNames[0]), 'replaced-installer-0');
  await assert.rejects(verifyDesktopDraftAttestation({
    existingDirectory: existing,
    existingNames: [installerNames[0]],
    attestationPath,
    ...identity,
  }), /SHA-256.*does not match/i);
});

test('rejects an attestation whose release identity or schema is not exact', async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'keco-draft-attestation-identity-'));
  const attested = path.join(root, 'attested');
  const existing = path.join(root, 'existing');
  await mkdir(attested);
  await mkdir(existing);
  const installerNames = expectedArtifactNames(identity.productVersion).filter(name => name !== 'desktop-release.json');
  for (const [index, name] of installerNames.entries()) await writeFile(path.join(attested, name), `installer-${index}`);
  const attestationPath = path.join(root, 'attestation.json');
  await createDesktopReleaseMetadata({ assetDirectory: attested, outputPath: attestationPath, ...identity });

  for (const [field, value, expectedError] of [
    ['productVersion', '0.5.2', /Product version.*does not match/i],
    ['webCommit', '3333333333333333333333333333333333333333', /Web commit.*does not match/i],
    ['desktopCommit', '4444444444444444444444444444444444444444', /Desktop commit.*does not match/i],
    ['protocolVersion', 3, /Desktop protocol version.*does not match/i],
    ['releaseId', '5e6908de-0e2b-48d8-a98c-7c5183807b9a', /Release ID.*does not match/i],
  ]) {
    await assert.rejects(verifyDesktopDraftAttestation({
      existingDirectory: existing,
      existingNames: [],
      attestationPath,
      ...identity,
      [field]: value,
    }), expectedError);
  }

  const attestation = JSON.parse(await readFile(attestationPath, 'utf8'));
  attestation.unexpected = true;
  await writeFile(attestationPath, JSON.stringify(attestation));
  await assert.rejects(verifyDesktopDraftAttestation({
    existingDirectory: existing,
    existingNames: [],
    attestationPath,
    ...identity,
  }), /Unknown metadata field/i);
});

test('rejects attestation assets that are not the complete canonical installer list', async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'keco-draft-attestation-assets-'));
  const attested = path.join(root, 'attested');
  const existing = path.join(root, 'existing');
  await mkdir(attested);
  await mkdir(existing);
  const installerNames = expectedArtifactNames(identity.productVersion).filter(name => name !== 'desktop-release.json');
  for (const [index, name] of installerNames.entries()) await writeFile(path.join(attested, name), `installer-${index}`);
  const attestationPath = path.join(root, 'attestation.json');
  await createDesktopReleaseMetadata({ assetDirectory: attested, outputPath: attestationPath, ...identity });

  const attestation = JSON.parse(await readFile(attestationPath, 'utf8'));
  [attestation.assets[0], attestation.assets[1]] = [attestation.assets[1], attestation.assets[0]];
  await writeFile(attestationPath, JSON.stringify(attestation));
  await assert.rejects(verifyDesktopDraftAttestation({
    existingDirectory: existing,
    existingNames: [],
    attestationPath,
    ...identity,
  }), /canonical artifact name/i);
});

test('requires uploaded metadata to follow all installers and match the draft attestation', async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'keco-draft-attestation-metadata-'));
  const attested = path.join(root, 'attested');
  const existing = path.join(root, 'existing');
  await mkdir(attested);
  await mkdir(existing);
  const installerNames = expectedArtifactNames(identity.productVersion).filter(name => name !== 'desktop-release.json');
  for (const [index, name] of installerNames.entries()) await writeFile(path.join(attested, name), `installer-${index}`);
  const attestationPath = path.join(root, 'attestation.json');
  await createDesktopReleaseMetadata({ assetDirectory: attested, outputPath: attestationPath, ...identity });
  await copyFile(attestationPath, path.join(existing, 'desktop-release.json'));

  await assert.rejects(verifyDesktopDraftAttestation({
    existingDirectory: existing,
    existingNames: ['desktop-release.json'],
    attestationPath,
    ...identity,
  }), /metadata.*installers/i);

  for (const name of installerNames) await copyFile(path.join(attested, name), path.join(existing, name));
  const existingNames = [...installerNames, 'desktop-release.json'];
  await assert.doesNotReject(verifyDesktopDraftAttestation({
    existingDirectory: existing,
    existingNames,
    attestationPath,
    ...identity,
  }));

  const metadata = JSON.parse(await readFile(path.join(existing, 'desktop-release.json'), 'utf8'));
  metadata.assets[0].size += 1;
  await writeFile(path.join(existing, 'desktop-release.json'), JSON.stringify(metadata));
  await assert.rejects(verifyDesktopDraftAttestation({
    existingDirectory: existing,
    existingNames,
    attestationPath,
    ...identity,
  }), /metadata.*attestation/i);
});

async function expectPlan(promise, expected) {
  assert.deepEqual(await promise, expected);
}
