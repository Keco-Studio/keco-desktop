import { readdir, stat } from 'node:fs/promises';
import path from 'node:path';

import { expectedArtifactNames } from './desktop-release-contract.mjs';
import {
  assertEqual,
  assertExactNames,
  readAndValidateDesktopReleaseMetadata,
  sha256,
} from './desktop-release-metadata.mjs';

export async function verifyDesktopReleaseMetadata({
  assetDirectory,
  metadataPath,
  productVersion,
  webCommit,
  desktopCommit,
  protocolVersion,
  releaseId,
}) {
  const metadata = await readAndValidateDesktopReleaseMetadata({
    metadataPath,
    productVersion,
    webCommit,
    desktopCommit,
    protocolVersion,
    releaseId,
  });

  const expectedNames = expectedArtifactNames(metadata.productVersion);
  assertExactNames(
    (await readdir(assetDirectory)).filter((name) => !name.startsWith('.')),
    expectedNames,
  );
  const installerNames = expectedNames.filter((name) => name !== 'desktop-release.json');
  assertExactNames(metadata.assets.map((asset) => asset.name), installerNames, 'Metadata assets');
  for (const asset of metadata.assets) {
    const filePath = path.join(assetDirectory, asset.name);
    const fileStat = await stat(filePath);
    assertEqual(`Asset size for ${asset.name}`, fileStat.size, asset.size);
    assertEqual(`Asset SHA-256 for ${asset.name}`, await sha256(filePath), asset.sha256);
  }
  return metadata;
}

async function main() {
  const [assetDirectory, metadataPath, productVersion, webCommit, desktopCommit, protocolVersion, releaseId] = process.argv.slice(2);
  if (!releaseId) {
    throw new Error('Usage: verify-desktop-release-metadata.mjs <asset-directory> <metadata-path> <product-version> <web-commit> <desktop-commit> <protocol-version> <release-id>');
  }
  await verifyDesktopReleaseMetadata({
    assetDirectory,
    metadataPath,
    productVersion,
    webCommit,
    desktopCommit,
    protocolVersion,
    releaseId,
  });
}

if (process.argv[1] && import.meta.filename === path.resolve(process.argv[1])) await main();
