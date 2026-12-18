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

async function main() {
  const [platform, packagePath, agentBinaryPath] = process.argv.slice(2);
  if (!agentBinaryPath) {
    throw new Error('Usage: stage-agent-package.mjs <windows|macos> <package-path> <agent-binary>');
  }
  await stageAgentBinary(platform, packagePath, agentBinaryPath);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) await main();
