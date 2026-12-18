import assert from 'node:assert/strict';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import { verifyPackagedVersion } from '../scripts/verify-packaged-version.mjs';
import { stageAgentBinary } from '../scripts/stage-agent-package.mjs';

const desktopRoot = path.resolve(import.meta.dirname, '..');
const readSource = (relativePath) => readFile(path.join(desktopRoot, relativePath), 'utf8');

async function createPackageFixture(platform, version = '0.5.1') {
  const packagePath = await mkdtemp(path.join(os.tmpdir(), `keco-${platform}-package-`));
  if (platform === 'windows') {
    await mkdir(path.join(packagePath, 'bin'), { recursive: true });
    await writeFile(path.join(packagePath, 'package-manifest.zon'), `.{\n  .version = "${version}",\n}\n`);
    await writeFile(path.join(packagePath, 'bin', 'keco-studio.exe'), `binary\0runtime-version=${version}\0`);
    await writeFile(path.join(packagePath, 'bin', 'KecoAgent.exe'), `agent\0runtime-version=${version}\0`);
  } else {
    await mkdir(path.join(packagePath, 'Contents', 'MacOS'), { recursive: true });
    await mkdir(path.join(packagePath, 'Contents', 'Resources'), { recursive: true });
    await writeFile(path.join(packagePath, 'Contents', 'Info.plist'), [
      '<plist><dict>',
      '<key>CFBundleShortVersionString</key>',
      `<string>${version}</string>`,
      '<key>CFBundleVersion</key>',
      `<string>${version}</string>`,
      '</dict></plist>',
    ].join('\n'));
    await writeFile(
      path.join(packagePath, 'Contents', 'Resources', 'package-manifest.zon'),
      `.{\n  .version = "${version}",\n}\n`,
    );
    await writeFile(path.join(packagePath, 'Contents', 'MacOS', 'keco-studio'), `binary\0runtime-version=${version}\0`);
    await writeFile(path.join(packagePath, 'Contents', 'MacOS', 'KecoAgent'), `agent\0runtime-version=${version}\0`);
  }
  return { packagePath, cleanup: () => rm(packagePath, { recursive: true, force: true }) };
}

test('accepts matching Windows and macOS packaged versions', async (t) => {
  for (const platform of ['windows', 'macos']) {
    await t.test(platform, async (t) => {
      const fixture = await createPackageFixture(platform);
      t.after(fixture.cleanup);
      await verifyPackagedVersion('0.5.1', platform, fixture.packagePath);
    });
  }
});

test('stages the Agent beside the packaged desktop runtime', async (t) => {
  for (const platform of ['windows', 'macos']) {
    await t.test(platform, async (t) => {
      const fixture = await createPackageFixture(platform);
      t.after(fixture.cleanup);
      const source = path.join(fixture.packagePath, 'new-agent');
      await writeFile(source, 'replacement-agent');
      await stageAgentBinary(platform, fixture.packagePath, source);
      const destination = platform === 'windows'
        ? path.join(fixture.packagePath, 'bin', 'KecoAgent.exe')
        : path.join(fixture.packagePath, 'Contents', 'MacOS', 'KecoAgent');
      assert.equal(await readFile(destination, 'utf8'), 'replacement-agent');
    });
  }
});

test('reports the exact mismatched package version location', async (t) => {
  await t.test('package manifest', async (t) => {
    const fixture = await createPackageFixture('windows');
    t.after(fixture.cleanup);
    await writeFile(path.join(fixture.packagePath, 'package-manifest.zon'), '.{ .version = "0.5.2" }\n');
    await assert.rejects(
      verifyPackagedVersion('0.5.1', 'windows', fixture.packagePath),
      /package manifest version/i,
    );
  });

  await t.test('CFBundleShortVersionString', async (t) => {
    const fixture = await createPackageFixture('macos');
    t.after(fixture.cleanup);
    const plistPath = path.join(fixture.packagePath, 'Contents', 'Info.plist');
    await writeFile(plistPath, (await readFile(plistPath, 'utf8')).replace(
      '<string>0.5.1</string>',
      '<string>0.5.2</string>',
    ));
    await assert.rejects(
      verifyPackagedVersion('0.5.1', 'macos', fixture.packagePath),
      /CFBundleShortVersionString/,
    );
  });

  await t.test('runtime binary', async (t) => {
    const fixture = await createPackageFixture('windows', '0.5.2');
    t.after(fixture.cleanup);
    await writeFile(path.join(fixture.packagePath, 'package-manifest.zon'), '.{ .version = "0.5.1" }\n');
    await assert.rejects(
      verifyPackagedVersion('0.5.1', 'windows', fixture.packagePath),
      /runtime binary version/i,
    );
  });

  await t.test('missing Agent binary', async (t) => {
    const fixture = await createPackageFixture('windows');
    t.after(fixture.cleanup);
    await rm(path.join(fixture.packagePath, 'bin', 'KecoAgent.exe'));
    await assert.rejects(
      verifyPackagedVersion('0.5.1', 'windows', fixture.packagePath),
      /Agent binary.*missing/i,
    );
  });

  await t.test('Agent binary version', async (t) => {
    const fixture = await createPackageFixture('macos');
    t.after(fixture.cleanup);
    await writeFile(
      path.join(fixture.packagePath, 'Contents', 'MacOS', 'KecoAgent'),
      'agent\0runtime-version=0.5.2\0',
    );
    await assert.rejects(
      verifyPackagedVersion('0.5.1', 'macos', fixture.packagePath),
      /Agent binary version/i,
    );
  });
});

test('build and installer sources require the assigned product version', async () => {
  const [build, installer, releaseWorkflow] = await Promise.all([
    readSource('build.zig'),
    readSource('installer/KecoStudio.iss'),
    readSource('.github/workflows/release-desktop.yml'),
  ]);

  assert.match(build, /addMacosInfoPlist\([^;]*product_version\)/);
  assert.match(build, /CFBundleShortVersionString/);
  assert.match(build, /const agent_exe_name = "KecoAgent"/);
  assert.match(build, /b\.installArtifact\(agent_exe\)/);
  assert.match(build, /agent_exe\.subsystem = \.windows/);
  assert.match(installer, /#if GetEnv\('KECO_DESKTOP_VERSION'\) == ""/);
  assert.match(installer, /#error KECO_DESKTOP_VERSION is required/);
  assert.match(installer, /VersionInfoVersion=\{#AppVersion\}/);
  assert.match(installer, /VersionInfoProductVersion=\{#AppVersion\}/);
  assert.match(installer, /KecoAgent\.exe/);
  assert.match(releaseWorkflow, /stage-agent-package\.mjs windows release\/windows zig-out\/bin\/KecoAgent\.exe/);
  assert.match(releaseWorkflow, /stage-agent-package\.mjs macos "release\/Keco Studio\.app" zig-out\/bin\/KecoAgent/);
  assert.match(releaseWorkflow, /codesign --force --deep --sign - --timestamp=none "release\/Keco Studio\.app"/);
});
