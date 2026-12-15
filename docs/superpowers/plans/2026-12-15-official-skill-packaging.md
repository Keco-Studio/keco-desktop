# Official Skill Packaging Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build deterministic, signed, self-contained packages and a signed static catalog from Keco's official Skill sources.

**Architecture:** `keco-studio` owns JSON Schemas, reviewed distribution metadata, a deterministic ZIP builder, Ed25519 signing, and the rolling GitHub asset publication job. Package creation copies only declared files, rewrites only declared shared-reference links, and produces artifacts that the desktop verifier can consume without trusting filenames or URLs from the WebView.

**Tech Stack:** Node.js 24, TypeScript 5.9 through `tsx`, JSZip 3.10, Node `crypto`, Jest 30, GitHub Actions.

**Spec:** `../keco-desktop/docs/superpowers/specs/2026-12-15-official-skill-installation-upgrade-design.md`

## Global Constraints

- Work in `../keco-studio`; preserve the existing unrelated changes in `next-env.d.ts` and `supabase/config.toml`.
- Packages are official-only; no CLI argument may introduce an unreviewed source root, URL, permission, or MCP identifier.
- Registry limit: 4 MiB and 1,000 entries. Archive limit: 32 MiB compressed, 128 MiB expanded, 2,048 files, and 32 MiB per file.
- Paths are UTF-8, at most 512 bytes total and 128 bytes per segment; portable collision and traversal rules from the spec apply.
- Skill IDs are at most 64 bytes and match `^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$`; versions are stable SemVer without prerelease/build metadata.
- Production signing keys never enter source control, build artifacts, command output, or logs.
- Every task uses RED/GREEN tests and commits only its own listed files.

## File map

- `contracts/skills/keco-skill.schema.json`: installed package manifest schema.
- `contracts/skills/registry-v1.schema.json`: signed catalog payload schema.
- `plugins/keco-codex/skill-distribution.json`: reviewed ID, version, permissions, MCP dependencies, and shared-reference mappings.
- `scripts/skill-packaging/contracts.mjs`: schema-independent closed enums and semantic validators.
- `scripts/skill-packaging/portable-path.mjs`: cross-platform path normalization and collision checks.
- `scripts/skill-packaging/package-builder.mjs`: source collection, exact link substitution, manifest creation, and deterministic ZIP output.
- `scripts/skill-packaging/signing.mjs`: Ed25519 detached signature helpers.
- `scripts/build-skill-registry.mjs`: bounded CLI and registry assembly.
- `tests/unit/scripts/skill-packaging.test.ts`: contract, determinism, mapping, and signing tests.
- `tests/fixtures/skill-packaging/`: minimal good and adversarial source trees plus test keypair.
- `.github/workflows/publish-skills.yml`: protected manual catalog publication.

---

### Task 1: Package schemas and reviewed distribution metadata

**Files:**
- Create: `../keco-studio/contracts/skills/keco-skill.schema.json`
- Create: `../keco-studio/contracts/skills/registry-v1.schema.json`
- Create: `../keco-studio/plugins/keco-codex/skill-distribution.json`
- Create: `../keco-studio/scripts/skill-packaging/contracts.mjs`
- Test: `../keco-studio/tests/unit/scripts/skill-packaging.test.ts`

**Interfaces:**
- Produces: `validateSkillMetadata(value)`, `validateRegistry(value)`, `KNOWN_PERMISSIONS`, and `KNOWN_MCP_SERVERS` from `contracts.mjs`.
- Produces: one metadata entry per directory under `plugins/keco-codex/skills/` with `id`, stable `version`, `description`, `requiredMcp`, `permissions`, and `sharedReferences`.

- [ ] **Step 1: Write failing schema and metadata coverage tests**

```ts
it('accounts for every official skill and uses closed capability names', async () => {
  const skills = readdirSync('plugins/keco-codex/skills', { withFileTypes: true })
    .filter((entry) => entry.isDirectory()).map((entry) => entry.name).sort();
  const metadata = JSON.parse(readFileSync('plugins/keco-codex/skill-distribution.json', 'utf8'));
  expect(metadata.skills.map((skill: { id: string }) => skill.id).sort()).toEqual(skills);
  for (const skill of metadata.skills) expect(() => validateSkillMetadata(skill)).not.toThrow();
});

it.each(['../escape', 'CON', 'a/'.repeat(300), 'name.'])('rejects non-portable paths: %s', (name) => {
  expect(() => normalizePortablePath(name)).toThrow('invalid_package_path');
});
```

- [ ] **Step 2: Run the focused test and confirm RED**

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/scripts/skill-packaging.test.ts`

Expected: FAIL because the schemas, metadata, and helper modules do not exist.

- [ ] **Step 3: Add exact schemas, enums, and metadata**

Use JSON Schema draft 2020-12 with `additionalProperties: false`. Define the manifest required fields exactly as `schemaVersion`, `id`, `displayName`, `version`, `description`, `entry`, `minRuntimeVersion`, `requiredMcp`, `permissions`, and `files`. Define registry fields exactly as `schemaVersion`, `sequence`, `generatedAt`, and `skills`.

Start the closed enum module with:

```js
export const KNOWN_PERMISSIONS = Object.freeze([
  'prompt:inject', 'mcp:keco:read', 'mcp:keco:write',
]);
export const KNOWN_MCP_SERVERS = Object.freeze(['keco']);
export const SKILL_ID = /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/;
export function validateStableSemver(value) {
  if (!/^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/.test(value)) throw new Error('invalid_version');
}
```

Populate metadata from the current official directories. For every `../../references/...` link, add an exact mapping object:

```json
{
  "source": "references/interaction-contract.md",
  "destination": "references/shared/interaction-contract.md",
  "replace": {
    "from": "../../references/interaction-contract.md",
    "to": "references/shared/interaction-contract.md"
  }
}
```

- [ ] **Step 4: Run focused tests and repository plugin tests**

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/scripts/skill-packaging.test.ts tests/unit/plugins/keco-plugin.test.ts`

Expected: PASS; every current official directory has exactly one reviewed metadata entry.

- [ ] **Step 5: Commit**

```bash
cd ../keco-studio
git add contracts/skills plugins/keco-codex/skill-distribution.json scripts/skill-packaging/contracts.mjs tests/unit/scripts/skill-packaging.test.ts
git commit -m "feat: define official skill package contracts"
```

### Task 2: Portable paths and deterministic self-contained ZIPs

**Files:**
- Create: `../keco-studio/scripts/skill-packaging/portable-path.mjs`
- Create: `../keco-studio/scripts/skill-packaging/package-builder.mjs`
- Create: `../keco-studio/tests/fixtures/skill-packaging/good-skill/SKILL.md`
- Create: `../keco-studio/tests/fixtures/skill-packaging/shared/interaction-contract.md`
- Modify: `../keco-studio/tests/unit/scripts/skill-packaging.test.ts`

**Interfaces:**
- Consumes: validated distribution metadata from Task 1.
- Produces: `normalizePortablePath(path): string`, `assertNoPortableCollisions(paths): void`, and `buildSkillPackage({ repositoryRoot, metadata }): Promise<{ archive: Buffer; manifest: object }>`.

- [ ] **Step 1: Add RED tests for normalization, exact substitution, completeness, and reproducibility**

```ts
it('builds a byte-identical self-contained package', async () => {
  const first = await buildSkillPackage({ repositoryRoot: fixtureRoot, metadata: fixtureMetadata });
  const second = await buildSkillPackage({ repositoryRoot: fixtureRoot, metadata: fixtureMetadata });
  expect(first.archive.equals(second.archive)).toBe(true);
  const zip = await JSZip.loadAsync(first.archive);
  expect(await zip.file('SKILL.md')!.async('text')).toContain('references/shared/interaction-contract.md');
  expect(zip.file('references/shared/interaction-contract.md')).not.toBeNull();
  expect(Object.keys(first.manifest.files).sort()).toEqual(
    Object.keys(zip.files).filter((name) => !zip.files[name].dir && name !== 'keco-skill.json').sort(),
  );
});

it.each([['Readme', 'README'], ['name', 'name.'], ['é.md', 'é.md']])(
  'rejects portable collision %s / %s', (left, right) => {
    expect(() => assertNoPortableCollisions([left, right])).toThrow('portable_path_collision');
  },
);
```

- [ ] **Step 2: Run and confirm RED**

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/scripts/skill-packaging.test.ts`

Expected: FAIL with missing `portable-path.mjs` and `package-builder.mjs`.

- [ ] **Step 3: Implement bounded collection and deterministic ZIP assembly**

`normalizePortablePath` must convert neither separators nor Unicode silently: reject backslashes, normalize each segment to NFC only for collision comparison, reject Windows device stems case-insensitively, and return the original validated forward-slash path.

Build archives with stable lexical UTF-8 ordering, fixed `2000-01-01T00:00:00Z` timestamps, DEFLATE level 9, no directory entries, and regular-file mode `0o100600`. Apply each declared substitution exactly once; zero or multiple matches are errors. Re-scan Markdown links and reject any relative target that escapes the package or is absent. Enforce all size/count limits before emitting bytes.

The package builder returns this concrete shape:

```js
return {
  archive: await zip.generateAsync({
    type: 'nodebuffer', platform: 'UNIX', compression: 'DEFLATE',
    compressionOptions: { level: 9 }, streamFiles: false,
  }),
  manifest,
};
```

- [ ] **Step 4: Run focused tests twice and compare fixture output digest**

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/scripts/skill-packaging.test.ts && npx jest --runInBand tests/unit/scripts/skill-packaging.test.ts`

Expected: both runs PASS and report the same fixture archive digest.

- [ ] **Step 5: Commit**

```bash
cd ../keco-studio
git add scripts/skill-packaging tests/fixtures/skill-packaging tests/unit/scripts/skill-packaging.test.ts
git commit -m "feat: build deterministic official skill packages"
```

### Task 3: Detached signing and catalog CLI

**Files:**
- Create: `../keco-studio/scripts/skill-packaging/signing.mjs`
- Create: `../keco-studio/scripts/build-skill-registry.mjs`
- Create: `../keco-studio/tests/fixtures/skill-packaging/test-private-key.pem`
- Create: `../keco-studio/tests/fixtures/skill-packaging/test-public-key.pem`
- Modify: `../keco-studio/package.json`
- Modify: `../keco-studio/tests/unit/scripts/skill-packaging.test.ts`

**Interfaces:**
- Consumes: `buildSkillPackage` from Task 2.
- Produces: `signDetached(bytes, privateKeyPem): Buffer`, `verifyDetached(bytes, signature, publicKeyPem): boolean`, and CLI artifacts `registry-v1.json`, `registry-v1.json.sig`, `*.zip`, `*.zip.sig`.

- [ ] **Step 1: Add RED signing and CLI tests**

```ts
it('signs exact bytes and rejects one-byte tampering', () => {
  const bytes = Buffer.from('catalog');
  const signature = signDetached(bytes, testPrivateKey);
  expect(signature).toHaveLength(64);
  expect(verifyDetached(bytes, signature, testPublicKey)).toBe(true);
  expect(verifyDetached(Buffer.from('Catalog'), signature, testPublicKey)).toBe(false);
});

it('emits a sorted signed registry without printing the key', () => {
  const result = spawnSync(process.execPath, ['scripts/build-skill-registry.mjs',
    '--sequence', '7', '--base-url', 'https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog',
    '--key-file', testPrivateKeyPath, '--output', outputDir], { cwd: process.cwd(), encoding: 'utf8' });
  expect(result.status).toBe(0);
  expect(result.stdout + result.stderr).not.toContain(testPrivateKey);
  expect(readdirSync(outputDir).sort()).toEqual(expect.arrayContaining(['registry-v1.json', 'registry-v1.json.sig']));
});
```

- [ ] **Step 2: Run and confirm RED**

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/scripts/skill-packaging.test.ts`

Expected: FAIL because signing and CLI modules are absent.

- [ ] **Step 3: Implement Ed25519 and the bounded CLI**

Use Node `crypto.sign(null, bytes, privateKey)` and `crypto.verify(null, bytes, publicKey, signature)`. Read the private key only from `--key-file`; reject a symlink key file, require a regular file, and never include its path or parser error in output. Write every artifact with mode `0o600` via a temporary output directory, then rename the completed directory.

Accept only these CLI flags: `--sequence`, `--base-url`, `--key-file`, and `--output`. Reject unknown flags. Fix `generatedAt` from `SOURCE_DATE_EPOCH` during reproducibility tests and use current UTC only when it is absent. Add:

```json
"skills:package": "node scripts/build-skill-registry.mjs"
```

to `package.json`.

- [ ] **Step 4: Run signing, determinism, plugin, lint, and type checks**

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/scripts/skill-packaging.test.ts tests/unit/plugins/keco-plugin.test.ts && npm run lint -- --quiet && npm run typecheck`

Expected: PASS; changing any emitted byte invalidates its detached signature.

- [ ] **Step 5: Commit**

```bash
cd ../keco-studio
git add package.json scripts/build-skill-registry.mjs scripts/skill-packaging/signing.mjs tests/fixtures/skill-packaging tests/unit/scripts/skill-packaging.test.ts
git commit -m "feat: sign official skill catalog artifacts"
```

### Task 4: Protected rolling catalog publication

**Files:**
- Create: `../keco-studio/.github/workflows/publish-skills.yml`
- Create: `../keco-studio/tests/unit/scripts/skill-publish-workflow.test.ts`
- Modify: `../keco-studio/.github/workflows/README.md`

**Interfaces:**
- Consumes: `npm run skills:package -- --sequence 42` from Task 3 and Actions secret `KECO_SKILL_ED25519_PRIVATE_KEY_PEM`.
- Produces: rolling GitHub release tag `skills-catalog` containing signed registry assets and immutable version-named archives.

- [ ] **Step 1: Add a RED static workflow contract test**

```ts
it('publishes only signed bounded artifacts from a protected manual job', () => {
  const workflow = readFileSync('.github/workflows/publish-skills.yml', 'utf8');
  expect(workflow).toContain('workflow_dispatch:');
  expect(workflow).toContain('sequence:');
  expect(workflow).toContain('KECO_SKILL_ED25519_PRIVATE_KEY_PEM');
  expect(workflow).toContain('npm ci');
  expect(workflow).toContain('npm run skills:package');
  expect(workflow).toContain('gh release upload skills-catalog');
  expect(workflow).not.toMatch(/pull_request:|push:/);
  expect(workflow).not.toMatch(/set -x|echo .*PRIVATE_KEY/);
});
```

- [ ] **Step 2: Run and confirm RED**

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/scripts/skill-publish-workflow.test.ts`

Expected: FAIL because the workflow does not exist.

- [ ] **Step 3: Implement the manual publication workflow**

Use `permissions: contents: write`, environment protection `skill-catalog-production`, Node 24, `npm ci`, full focused tests, and a temporary key file created with `umask 077`. Fetch the current signed registry when present and fail unless the input sequence is greater. Upload new version-named archives without `--clobber`; update only `registry-v1.json` and `registry-v1.json.sig` with `--clobber`. Always delete the temporary key file in an `if: always()` step. Do not log asset URLs containing redirects or the key path.

- [ ] **Step 4: Run workflow contract and package tests**

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/scripts/skill-packaging.test.ts tests/unit/scripts/skill-publish-workflow.test.ts`

Expected: PASS.

- [ ] **Step 5: Commit**

```bash
cd ../keco-studio
git add .github/workflows/publish-skills.yml .github/workflows/README.md tests/unit/scripts/skill-publish-workflow.test.ts
git commit -m "ci: publish signed official skill catalog"
```

### Task 5: Packaging-plan verification

**Files:**
- Modify only if verification exposes a defect in files from Tasks 1-4.

**Interfaces:**
- Produces: signed fixture artifacts usable by the desktop verifier plan.

- [ ] **Step 1: Generate fixture artifacts twice**

Run twice with separate output directories and the same `SOURCE_DATE_EPOCH`:

```bash
cd ../keco-studio
SOURCE_DATE_EPOCH=1797374400 npm run skills:package -- --sequence 1 --base-url https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog --key-file tests/fixtures/skill-packaging/test-private-key.pem --output /tmp/keco-skills-a
SOURCE_DATE_EPOCH=1797374400 npm run skills:package -- --sequence 1 --base-url https://github.com/Keco-Studio/keco-studio/releases/download/skills-catalog --key-file tests/fixtures/skill-packaging/test-private-key.pem --output /tmp/keco-skills-b
```

Expected: both commands exit 0.

- [ ] **Step 2: Compare exact bytes**

Run: `diff -qr /tmp/keco-skills-a /tmp/keco-skills-b`

Expected: no output and exit 0.

- [ ] **Step 3: Run the complete focused gate**

Run: `cd ../keco-studio && npx jest --runInBand tests/unit/scripts/skill-packaging.test.ts tests/unit/scripts/skill-publish-workflow.test.ts tests/unit/plugins/keco-plugin.test.ts && npm run lint -- --quiet && npm run typecheck`

Expected: PASS.

- [ ] **Step 4: Inspect repository scope**

Run: `cd ../keco-studio && git status --short && git diff --check`

Expected: only intentional task files plus the pre-existing user changes in `next-env.d.ts` and `supabase/config.toml`; no private key outside `tests/fixtures` and no generated production artifact is tracked.

- [ ] **Step 5: Commit verification fixes if needed**

```bash
cd ../keco-studio
git add contracts/skills plugins/keco-codex/skill-distribution.json scripts/skill-packaging scripts/build-skill-registry.mjs tests/fixtures/skill-packaging tests/unit/scripts/skill-packaging.test.ts tests/unit/scripts/skill-publish-workflow.test.ts .github/workflows/publish-skills.yml .github/workflows/README.md package.json
git commit -m "test: verify official skill packaging"
```

Skip this commit when verification required no fixes.
