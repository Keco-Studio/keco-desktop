import { chmod, copyFile, mkdir } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

export async function stageAgentBinary(platform, packagePath, agentBinaryPath) {
  if (!['windows', 'macos'].includes(platform)) {
    throw new Error(`Platform must be windows or macos: ${platform}`);
  }
  const destination = platform === 'windows'
    ? path.join(packagePath, 'bin', 'KecoAgent.exe')
    : path.join(packagePath, 'Contents', 'MacOS', 'KecoAgent');
  await mkdir(path.dirname(destination), { recursive: true });
  await copyFile(agentBinaryPath, destination);
  if (platform === 'macos') await chmod(destination, 0o755);
  return destination;
}

export async function stageAgentRunSibling(platform, desktopBinaryPath, agentBinaryPath) {
  if (!['windows', 'macos', 'linux'].includes(platform)) {
    throw new Error(`Platform must be windows, macos, or linux: ${platform}`);
  }
  const destination = path.join(path.dirname(desktopBinaryPath), platform === 'windows' ? 'KecoAgent.exe' : 'KecoAgent');
  await copyFile(agentBinaryPath, destination);
  if (platform !== 'windows') await chmod(destination, 0o755);
  return destination;
}

async function main() {
  const [mode, firstPath, secondPath, thirdPath] = process.argv.slice(2);
  if (mode === '--run-sibling') {
    if (!thirdPath) {
      throw new Error('Usage: stage-agent-package.mjs --run-sibling <windows|macos|linux> <desktop-binary> <agent-binary>');
    }
    await stageAgentRunSibling(firstPath, secondPath, thirdPath);
    return;
  }
  const platform = mode;
  const packagePath = firstPath;
  const agentBinaryPath = secondPath;
  if (!agentBinaryPath) {
    throw new Error('Usage: stage-agent-package.mjs <windows|macos> <package-path> <agent-binary>');
  }
  await stageAgentBinary(platform, packagePath, agentBinaryPath);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) await main();
