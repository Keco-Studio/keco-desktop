import { createHash } from 'node:crypto';
import { createReadStream } from 'node:fs';
import { readFile } from 'node:fs/promises';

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

export async function sha256(filePath) {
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

export function assertEqual(label, actual, expected) {
  if (actual !== expected) throw new Error(`${label} does not match: expected ${expected}; found ${actual}`);
}

export function assertExactNames(actual, expected, description = 'Release assets') {
  const sortedActual = [...actual].sort();
  const sortedExpected = [...expected].sort();
  if (JSON.stringify(sortedActual) !== JSON.stringify(sortedExpected)) {
    throw new Error(`${description} do not match. Expected ${sortedExpected.join(', ')}; found ${sortedActual.join(', ') || 'none'}`);
  }
}

export async function readAndValidateDesktopReleaseMetadata({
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

  if (!Array.isArray(metadata.assets)) throw new Error('Metadata assets must be an array');
  const installerNames = expectedArtifactNames(expectedInputs.productVersion)
    .filter((name) => name !== 'desktop-release.json');
  assertExactNames(metadata.assets.map((asset) => asset?.name), installerNames, 'Metadata assets');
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
  }
  return metadata;
}
