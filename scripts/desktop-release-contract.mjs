const STABLE_SEMVER_PATTERN = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;
const FULL_COMMIT_PATTERN = /^[0-9a-f]{40}$/;
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;

function parseProductVersion(productVersion) {
  if (typeof productVersion !== 'string' || !STABLE_SEMVER_PATTERN.test(productVersion)) {
    throw new Error(`Product version must be stable SemVer without a leading v: ${productVersion}`);
  }
  return productVersion;
}

function parseCommit(name, commit) {
  if (typeof commit !== 'string' || !FULL_COMMIT_PATTERN.test(commit)) {
    throw new Error(`${name} must be a full lowercase 40-character commit SHA: ${commit}`);
  }
  return commit;
}

function parseProtocolVersion(protocolVersion) {
  const serialized = String(protocolVersion);
  if (!/^[1-9]\d*$/.test(serialized)) {
    throw new Error(`Protocol version must be a positive integer: ${protocolVersion}`);
  }
  const parsed = Number(serialized);
  if (!Number.isSafeInteger(parsed)) {
    throw new Error(`Protocol version must be a positive integer: ${protocolVersion}`);
  }
  return parsed;
}

export function parseReleaseInputs({
  productVersion,
  webCommit,
  desktopCommit,
  protocolVersion,
  releaseId,
} = {}) {
  if (typeof releaseId !== 'string' || !UUID_PATTERN.test(releaseId)) {
    throw new Error(`Release ID must be a canonical lowercase UUID: ${releaseId}`);
  }
  return {
    productVersion: parseProductVersion(productVersion),
    webCommit: parseCommit('webCommit', webCommit),
    desktopCommit: parseCommit('desktopCommit', desktopCommit),
    protocolVersion: parseProtocolVersion(protocolVersion),
    releaseId,
  };
}

export function expectedArtifactNames(productVersion) {
  const version = parseProductVersion(productVersion);
  return [
    `Keco-Studio-${version}-macos-arm64.dmg`,
    `Keco-Studio-${version}-macos-x64.dmg`,
    `Keco-Studio-Setup-${version}-windows-x64.exe`,
    'desktop-release.json',
  ];
}

export function createGeneratedAppManifest(source, productVersion) {
  const version = parseProductVersion(productVersion);
  const generated = structuredClone(source);
  generated.version = version;
  return generated;
}
