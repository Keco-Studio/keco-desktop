import { createHash } from 'node:crypto';
import { createReadStream } from 'node:fs';
import { readFile, readdir, stat } from 'node:fs/promises';
import path from 'node:path';

import { expectedArtifactNames, parseReleaseInputs } from './desktop-release-contract.mjs';

const TOP_LEVEL_FIELDS = [
  'schemaVersion',
  'productVersion',
  'releaseId',
  'webCommit',
  'desktopCommit',
  'desktopProtocolVersion',
  'releaseUrl',
  'assets',
];
const ASSET_FIELDS = ['name', 'size', 'sha256'];

async function sha256(filePath) {
  const hash = createHash('sha256');
  for await (const chunk of createReadStream(filePath)) hash.update(chunk);
  return hash.digest('hex');
}

function assertExactFields(value, expectedFields, description) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    throw new Error(`${description} must be an object`);
  }
  const actualFields = Object.keys(value);
  const unknown = actualFields.filter((field) => !expectedFields.includes(field));
  if (unknown.length > 0) throw new Error(`Unknown ${description} field: ${unknown.join(', ')}`);
  const missing = expectedFields.filter((field) => !actualFields.includes(field));
  if (missing.length > 0) throw new Error(`Missing ${description} field: ${missing.join(', ')}`);
}

function assertEqual(label, actual, expected) {
  if (actual !== expected) throw new Error(`${label} does not match: expected ${expected}; found ${actual}`);
}

function assertExactNames(actual, expected) {
  const sortedActual = [...actual].sort();
  const sortedExpected = [...expected].sort();
  if (JSON.stringify(sortedActual) !== JSON.stringify(sortedExpected)) {
    throw new Error(`Release assets do not match. Expected ${sortedExpected.join(', ')}; found ${sortedActual.join(', ') || 'none'}`);
  }
}

export async function verifyDesktopReleaseMetadata({
  assetDirectory,
  metadataPath,
  productVersion,
  webCommit,
  desktopCommit,
  protocolVersion,
  releaseId,
}) {
  const expectedInputs = parseReleaseInputs({
    productVersion,
    webCommit,
    desktopCommit,
    protocolVersion,
    releaseId,
  });
  const metadata = JSON.parse(await readFile(metadataPath, 'utf8'));
  assertExactFields(metadata, TOP_LEVEL_FIELDS, 'metadata');
  assertEqual('Schema version', metadata.schemaVersion, 1);

  const metadataInputs = parseReleaseInputs({
    productVersion: metadata.productVersion,
    webCommit: metadata.webCommit,
    desktopCommit: metadata.desktopCommit,
    protocolVersion: metadata.desktopProtocolVersion,
    releaseId: metadata.releaseId,
  });
  assertEqual('Product version', metadataInputs.productVersion, expectedInputs.productVersion);
  assertEqual('Web commit', metadataInputs.webCommit, expectedInputs.webCommit);
  assertEqual('Desktop commit', metadataInputs.desktopCommit, expectedInputs.desktopCommit);
  assertEqual('Desktop protocol version', metadataInputs.protocolVersion, expectedInputs.protocolVersion);
  assertEqual('Release ID', metadataInputs.releaseId, expectedInputs.releaseId);
  assertEqual(
    'Release URL',
    metadata.releaseUrl,
    `https://github.com/Keco-Studio/keco-desktop/releases/tag/v${expectedInputs.productVersion}`,
  );

  const expectedNames = expectedArtifactNames(expectedInputs.productVersion);
  assertExactNames(
    (await readdir(assetDirectory)).filter((name) => !name.startsWith('.')),
    expectedNames,
  );
  if (!Array.isArray(metadata.assets)) throw new Error('Metadata assets must be an array');
  const installerNames = expectedNames.filter((name) => name !== 'desktop-release.json');
  assertExactNames(metadata.assets.map((asset) => asset?.name), installerNames);
  if (JSON.stringify(metadata.assets.map((asset) => asset.name)) !== JSON.stringify(installerNames)) {
    throw new Error('Metadata assets must be sorted by canonical artifact name');
  }

  for (const [index, asset] of metadata.assets.entries()) {
    assertExactFields(asset, ASSET_FIELDS, `asset ${index}`);
    if (!Number.isSafeInteger(asset.size) || asset.size <= 0) {
      throw new Error(`Asset size must be a positive integer: ${asset.name}`);
    }
    if (typeof asset.sha256 !== 'string' || !/^[0-9a-f]{64}$/.test(asset.sha256)) {
      throw new Error(`Asset SHA-256 is invalid: ${asset.name}`);
    }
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
