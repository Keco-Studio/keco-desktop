import { readFile, stat } from 'node:fs/promises';
import path from 'node:path';

import { expectedArtifactNames } from './desktop-release-contract.mjs';
import {
  assertEqual,
  readAndValidateDesktopReleaseMetadata,
  sha256,
} from './desktop-release-metadata.mjs';

export async function verifyDesktopDraftAttestation({
  existingDirectory,
  existingNames,
  attestationPath,
  productVersion,
  webCommit,
  desktopCommit,
  protocolVersion,
  releaseId,
}) {
  const metadata = await readAndValidateDesktopReleaseMetadata({
    metadataPath: attestationPath,
    productVersion,
    webCommit,
    desktopCommit,
    protocolVersion,
    releaseId,
  });
  const expectedNames = expectedArtifactNames(metadata.productVersion);
  if (new Set(existingNames).size !== existingNames.length) {
    throw new Error('Existing draft contains duplicate asset names');
  }
  for (const name of existingNames) {
    if (!expectedNames.includes(name)) throw new Error(`Existing draft contains unexpected asset: ${name}`);
  }

  const installerNames = expectedNames.filter((name) => name !== 'desktop-release.json');
  const metadataPresent = existingNames.includes('desktop-release.json');
  if (metadataPresent && installerNames.some((name) => !existingNames.includes(name))) {
    throw new Error('Existing desktop metadata is present before all installers');
  }

  const assetsByName = new Map(metadata.assets.map((asset) => [asset.name, asset]));
  for (const name of existingNames.filter((existingName) => existingName !== 'desktop-release.json')) {
    const asset = assetsByName.get(name);
    const filePath = path.join(existingDirectory, name);
    const fileStat = await stat(filePath);
    assertEqual(`Asset size for ${name}`, fileStat.size, asset.size);
    assertEqual(`Asset SHA-256 for ${name}`, await sha256(filePath), asset.sha256);
  }

  if (metadataPresent) {
    const existingMetadata = JSON.parse(await readFile(path.join(existingDirectory, 'desktop-release.json'), 'utf8'));
    if (JSON.stringify(existingMetadata) !== JSON.stringify(metadata)) {
      throw new Error('Existing desktop metadata does not match the draft attestation');
    }
  }
  return metadata;
}

async function main() {
  const [existingDirectory, existingNamesPath, attestationPath, productVersion, webCommit, desktopCommit, protocolVersion, releaseId] = process.argv.slice(2);
  if (!releaseId) {
    throw new Error('Usage: verify-desktop-draft-attestation.mjs <existing-directory> <existing-names-file> <attestation-path> <product-version> <web-commit> <desktop-commit> <protocol-version> <release-id>');
  }
  const existingNames = (await readFile(existingNamesPath, 'utf8')).split(/\r?\n/).filter(Boolean);
  await verifyDesktopDraftAttestation({
    existingDirectory,
    existingNames,
    attestationPath,
    productVersion,
    webCommit,
    desktopCommit,
    protocolVersion,
    releaseId,
  });
}

if (process.argv[1] && import.meta.filename === path.resolve(process.argv[1])) await main();
