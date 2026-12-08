import { readFile, readdir, writeFile } from 'node:fs/promises';
import path from 'node:path';

import { expectedArtifactNames } from './desktop-release-contract.mjs';

export async function planDesktopDraftAssets({
  desiredDirectory,
  existingDirectory,
  existingNames,
  productVersion,
}) {
  const expected = expectedArtifactNames(productVersion);
  const desiredNames = (await readdir(desiredDirectory)).filter((name) => !name.startsWith('.')).sort();
  if (JSON.stringify(desiredNames) !== JSON.stringify([...expected].sort())) {
    throw new Error(`Desired release assets do not match the ${productVersion} contract`);
  }
  if (new Set(existingNames).size !== existingNames.length) throw new Error('Existing draft contains duplicate asset names');
  for (const name of existingNames) {
    if (!expected.includes(name)) throw new Error(`Existing draft contains unexpected asset: ${name}`);
    const desired = await readFile(path.join(desiredDirectory, name));
    const existing = await readFile(path.join(existingDirectory, name));
    if (!desired.equals(existing)) throw new Error(`Existing draft asset conflicts with rebuilt artifact: ${name}`);
  }
  return expected.filter((name) => !existingNames.includes(name)).map((name) => path.join(desiredDirectory, name));
}

async function main() {
  const [productVersion, desiredDirectory, existingDirectory, existingNamesPath, missingPathsPath] = process.argv.slice(2);
  if (!missingPathsPath) {
    throw new Error('Usage: plan-desktop-draft-assets.mjs <version> <desired-directory> <existing-directory> <existing-names-file> <missing-paths-file>');
  }
  const existingNames = (await readFile(existingNamesPath, 'utf8')).split(/\r?\n/).filter(Boolean);
  const missing = await planDesktopDraftAssets({ desiredDirectory, existingDirectory, existingNames, productVersion });
  await writeFile(missingPathsPath, missing.length > 0 ? `${missing.join('\n')}\n` : '');
}

if (process.argv[1] && import.meta.filename === path.resolve(process.argv[1])) await main();
