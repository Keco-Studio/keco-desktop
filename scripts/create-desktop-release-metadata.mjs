import { createHash } from 'node:crypto';
import { createReadStream } from 'node:fs';
import { readdir, stat, writeFile } from 'node:fs/promises';
import path from 'node:path';

import { expectedArtifactNames, parseReleaseInputs } from './desktop-release-contract.mjs';

async function sha256(filePath) {
  const hash = createHash('sha256');
  for await (const chunk of createReadStream(filePath)) hash.update(chunk);
  return hash.digest('hex');
}

function expectedInstallerNames(productVersion) {
  return expectedArtifactNames(productVersion).filter((name) => name !== 'desktop-release.json');
}

function assertExactNames(actual, expected) {
  const sortedActual = [...actual].sort();
  const sortedExpected = [...expected].sort();
  if (JSON.stringify(sortedActual) !== JSON.stringify(sortedExpected)) {
    throw new Error(`Installer assets do not match. Expected ${sortedExpected.join(', ')}; found ${sortedActual.join(', ') || 'none'}`);
  }
}

export async function createDesktopReleaseMetadata({
  assetDirectory,
  outputPath,
  productVersion,
  webCommit,
  desktopCommit,
  protocolVersion,
  releaseId,
}) {
  const inputs = parseReleaseInputs({
    productVersion,
    webCommit,
    desktopCommit,
    protocolVersion,
    releaseId,
  });
  const installerNames = expectedInstallerNames(inputs.productVersion);
  const outputInAssetDirectory = path.dirname(path.resolve(outputPath)) === path.resolve(assetDirectory)
    ? path.basename(outputPath)
    : null;
  const actualNames = (await readdir(assetDirectory))
    .filter((name) => !name.startsWith('.') && name !== outputInAssetDirectory);
  assertExactNames(actualNames, installerNames);

  const assets = [];
  for (const name of installerNames) {
    const filePath = path.join(assetDirectory, name);
    const fileStat = await stat(filePath);
    if (!fileStat.isFile() || fileStat.size <= 0) {
      throw new Error(`Installer asset must be a non-empty file: ${name}`);
    }
    assets.push({
      name,
      size: fileStat.size,
      sha256: await sha256(filePath),
    });
  }

  const metadata = {
    schemaVersion: 1,
    productVersion: inputs.productVersion,
    releaseId: inputs.releaseId,
    webCommit: inputs.webCommit,
    desktopCommit: inputs.desktopCommit,
    desktopProtocolVersion: inputs.protocolVersion,
    releaseUrl: `https://github.com/Keco-Studio/keco-desktop/releases/tag/v${inputs.productVersion}`,
    assets,
  };
  await writeFile(outputPath, `${JSON.stringify(metadata, null, 2)}\n`);
  return metadata;
}

async function main() {
  const [assetDirectory, outputPath, productVersion, webCommit, desktopCommit, protocolVersion, releaseId] = process.argv.slice(2);
  if (!releaseId) {
    throw new Error('Usage: create-desktop-release-metadata.mjs <asset-directory> <output-path> <product-version> <web-commit> <desktop-commit> <protocol-version> <release-id>');
  }
  await createDesktopReleaseMetadata({
    assetDirectory,
    outputPath,
    productVersion,
    webCommit,
    desktopCommit,
    protocolVersion,
    releaseId,
  });
}

if (process.argv[1] && import.meta.filename === path.resolve(process.argv[1])) await main();
