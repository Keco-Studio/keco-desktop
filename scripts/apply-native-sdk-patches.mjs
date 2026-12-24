import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const desktopRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const sdkPath = process.env.NATIVE_SDK_PATH ?? path.join(desktopRoot, 'node_modules', '@native-sdk', 'cli');
const packageJson = JSON.parse(readFileSync(path.join(sdkPath, 'package.json'), 'utf8'));
const patchedSourcePath = path.join(sdkPath, 'src/platform/windows/webview2_host.cpp');
const gitEnv = { ...process.env, GIT_CEILING_DIRECTORIES: desktopRoot };
const patches = [
  {
    path: path.join(desktopRoot, 'patches', 'native-sdk-0.10.1-popup-block.patch'),
    markers: [
      'kNativeSdkIID_NewWindowRequestedHandler',
      'WebView2HandlerIid<ICoreWebView2NewWindowRequestedEventHandler>',
      'found->second.webview->add_NewWindowRequested',
      'ICoreWebView2NewWindowRequestedEventArgs *args',
      'if (args) args->put_Handled(TRUE);',
    ],
  },
  {
    path: path.join(desktopRoot, 'patches', 'native-sdk-0.10.1-windows-credential-limit.patch'),
    markers: [
      'constexpr size_t kNativeSdkCredentialBlobMaxBytes = 5 * 512;',
      'if (secret_len > kNativeSdkCredentialBlobMaxBytes) return -4;',
    ],
  },
];

if (packageJson.version !== '0.10.1') {
  throw new Error(`Expected @native-sdk/cli@0.10.1, found ${packageJson.version}`);
}

for (const patch of patches) {
  try {
    execFileSync('git', ['apply', '--check', '--unidiff-zero', patch.path], { cwd: sdkPath, env: gitEnv, stdio: 'pipe' });
    execFileSync('git', ['apply', '--unidiff-zero', patch.path], { cwd: sdkPath, env: gitEnv, stdio: 'inherit' });
  } catch {
    const source = readFileSync(patchedSourcePath, 'utf8');
    if (!patch.markers.every((marker) => source.includes(marker))) {
      throw new Error(`Native SDK patch context changed or the complete patch is not applied: ${path.basename(patch.path)}`);
    }
  }
}
