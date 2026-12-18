import { readFile } from 'node:fs/promises';
import path from 'node:path';

import { expectedArtifactNames } from './desktop-release-contract.mjs';

function assertVersion(location, actual, expected) {
  if (actual !== expected) {
    throw new Error(`${location} does not match: expected ${expected}; found ${actual ?? 'missing'}`);
  }
}

function packageManifestVersion(source) {
  return source.match(/\.version\s*=\s*"([^"]+)"/)?.[1];
}

function plistString(source, key) {
  const escapedKey = key.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  return source.match(new RegExp(`<key>\\s*${escapedKey}\\s*</key>\\s*<string>([^<]*)</string>`))?.[1];
}

async function assertBinaryVersion(binaryPath, expectedVersion, label) {
  let binary;
  try {
    binary = await readFile(binaryPath);
  } catch (error) {
    if (error?.code === 'ENOENT') throw new Error(`${label} is missing`);
    throw error;
  }
  const marker = Buffer.from(`runtime-version=${expectedVersion}\0`);
  if (!binary.includes(marker)) {
    throw new Error(`${label} version does not match: expected ${expectedVersion}`);
  }
}

export async function verifyPackagedVersion(expectedVersion, platform, packagePath) {
  expectedArtifactNames(expectedVersion);
  if (!['windows', 'macos'].includes(platform)) {
    throw new Error(`Platform must be windows or macos: ${platform}`);
  }

  if (platform === 'windows') {
    const report = await readFile(path.join(packagePath, 'package-manifest.zon'), 'utf8');
    assertVersion('Package manifest version', packageManifestVersion(report), expectedVersion);
    await assertBinaryVersion(
      path.join(packagePath, 'bin', 'keco-studio.exe'),
      expectedVersion,
      'Runtime binary',
    );
    await assertBinaryVersion(
      path.join(packagePath, 'bin', 'KecoAgent.exe'),
      expectedVersion,
      'Agent binary',
    );
    return;
  }

  const infoPlist = await readFile(path.join(packagePath, 'Contents', 'Info.plist'), 'utf8');
  assertVersion(
    'CFBundleShortVersionString',
    plistString(infoPlist, 'CFBundleShortVersionString'),
    expectedVersion,
  );
  assertVersion('CFBundleVersion', plistString(infoPlist, 'CFBundleVersion'), expectedVersion);
  const report = await readFile(
    path.join(packagePath, 'Contents', 'Resources', 'package-manifest.zon'),
    'utf8',
  );
  assertVersion('Package manifest version', packageManifestVersion(report), expectedVersion);
  await assertBinaryVersion(
    path.join(packagePath, 'Contents', 'MacOS', 'keco-studio'),
    expectedVersion,
    'Runtime binary',
  );
  await assertBinaryVersion(
    path.join(packagePath, 'Contents', 'MacOS', 'KecoAgent'),
    expectedVersion,
    'Agent binary',
  );
}

async function main() {
  const [version, platform, packagePath] = process.argv.slice(2);
  if (!packagePath) {
    throw new Error('Usage: verify-packaged-version.mjs <version> <windows|macos> <package-path>');
  }
  await verifyPackagedVersion(version, platform, packagePath);
}

if (process.argv[1] && import.meta.filename === path.resolve(process.argv[1])) await main();
