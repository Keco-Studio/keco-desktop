import assert from 'node:assert/strict';
import { mkdtemp, mkdir, readFile, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import { planDesktopDraftAssets } from '../scripts/plan-desktop-draft-assets.mjs';
import { expectedArtifactNames } from '../scripts/desktop-release-contract.mjs';

test('keeps identical draft assets and returns only missing artifact paths', async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'keco-draft-assets-'));
  const desired = path.join(root, 'desired');
  const existing = path.join(root, 'existing');
  await mkdir(desired);
  await mkdir(existing);
  const names = expectedArtifactNames('0.5.1');
  for (const [index, name] of names.entries()) await writeFile(path.join(desired, name), `asset-${index}`);
  for (const name of names.slice(0, 2)) await writeFile(path.join(existing, name), await readFile(path.join(desired, name)));

  await expectPlan(planDesktopDraftAssets({ desiredDirectory: desired, existingDirectory: existing, existingNames: names.slice(0, 2), productVersion: '0.5.1' }), names.slice(2).map(name => path.join(desired, name)));
});

test('rejects an existing draft asset whose content conflicts with the rebuilt artifact', async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'keco-draft-conflict-'));
  const desired = path.join(root, 'desired');
  const existing = path.join(root, 'existing');
  await mkdir(desired);
  await mkdir(existing);
  const names = expectedArtifactNames('0.5.1');
  for (const name of names) await writeFile(path.join(desired, name), 'expected');
  await writeFile(path.join(existing, names[0]), 'conflict');

  await assert.rejects(
    planDesktopDraftAssets({ desiredDirectory: desired, existingDirectory: existing, existingNames: [names[0]], productVersion: '0.5.1' }),
    /conflicts/i,
  );
});

async function expectPlan(promise, expected) {
  assert.deepEqual(await promise, expected);
}
