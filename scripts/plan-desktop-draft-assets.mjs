import { copyFile, readFile, readdir, writeFile } from 'node:fs/promises';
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
  const installerNames = expected.filter((name) => name !== 'desktop-release.json');
  const metadataPresent = existingNames.includes('desktop-release.json');
  for (const name of existingNames) {
    if (!expected.includes(name)) throw new Error(`Existing draft contains unexpected asset: ${name}`);
  }
  if (metadataPresent && installerNames.some((name) => !existingNames.includes(name))) {
    throw new Error('Existing desktop metadata is present before all installers');
  }
  for (const name of existingNames) {
    await copyFile(path.join(existingDirectory, name), path.join(desiredDirectory, name));
  }
  return {
    metadataPresent,
    missingInstallerPaths: installerNames
      .filter((name) => !existingNames.includes(name))
      .map((name) => path.join(desiredDirectory, name)),
  };
}

async function main() {
  const [productVersion, desiredDirectory, existingDirectory, existingNamesPath, missingPathsPath, metadataStatePath] = process.argv.slice(2);
  if (!metadataStatePath) {
    throw new Error('Usage: plan-desktop-draft-assets.mjs <version> <desired-directory> <existing-directory> <existing-names-file> <missing-paths-file> <metadata-state-file>');
  }
  const existingNames = (await readFile(existingNamesPath, 'utf8')).split(/\r?\n/).filter(Boolean);
  const plan = await planDesktopDraftAssets({ desiredDirectory, existingDirectory, existingNames, productVersion });
  await writeFile(missingPathsPath, plan.missingInstallerPaths.length > 0 ? `${plan.missingInstallerPaths.join('\n')}\n` : '');
  await writeFile(metadataStatePath, plan.metadataPresent ? 'existing\n' : 'upload\n');
}

if (process.argv[1] && import.meta.filename === path.resolve(process.argv[1])) await main();
