import { readFileSync, readdirSync } from 'node:fs';

import { expectedArtifactNames } from './desktop-release-contract.mjs';

const [version, source, namesFile] = process.argv.slice(2);
if (!version || !source) throw new Error('Usage: assert-release-assets.mjs <version> <directory> | <version> --names-file <path>');
const expected = expectedArtifactNames(version).sort();
let actual;
try {
  actual = source === '--names-file'
    ? readFileSync(namesFile ?? '', 'utf8').split(/\r?\n/).filter(Boolean).sort()
    : readdirSync(source).filter((name) => !name.startsWith('.')).sort();
} catch (error) {
  if (error?.code !== 'ENOENT') throw error;
  actual = [];
}
if (JSON.stringify(actual) !== JSON.stringify(expected)) throw new Error(`Release assets do not match. Expected ${expected.join(', ')}; found ${actual.join(', ') || 'none'}`);
