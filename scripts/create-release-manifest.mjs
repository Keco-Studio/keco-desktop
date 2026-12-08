import { readFileSync, writeFileSync } from 'node:fs';

import { createGeneratedAppManifest } from './desktop-release-contract.mjs';

const [version, outputPath] = process.argv.slice(2);
if (!version || !outputPath) throw new Error('Usage: create-release-manifest.mjs <version> <output-path>');

const source = JSON.parse(readFileSync('app.json', 'utf8'));
const manifest = createGeneratedAppManifest(source, version);
writeFileSync(outputPath, `${JSON.stringify(manifest, null, 2)}\n`);
