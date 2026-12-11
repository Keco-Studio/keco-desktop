import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';

const repositoryRoot = path.resolve(import.meta.dirname, '..');

function workflowRunScript(stepName) {
  const workflow = readFileSync(
    path.join(repositoryRoot, '.github/workflows/release-desktop.yml'),
    'utf8',
  ).replaceAll('\r\n', '\n');
  const stepMarker = `      - name: ${stepName}\n`;
  const stepStart = workflow.indexOf(stepMarker);
  assert.notEqual(stepStart, -1, `Missing workflow step: ${stepName}`);

  const runMarker = '        run: |\n';
  const runStart = workflow.indexOf(runMarker, stepStart);
  assert.notEqual(runStart, -1, `Missing multiline run block: ${stepName}`);

  const lines = workflow.slice(runStart + runMarker.length).split('\n');
  const scriptLines = [];
  for (const line of lines) {
    if (line.length > 0 && !line.startsWith('          ')) break;
    scriptLines.push(line.slice(10));
  }
  return `${scriptLines.join('\n')}\n`;
}

test('desktop draft release shell is syntactically valid', () => {
  const script = workflowRunScript('Create or reuse exact draft release');
  const result = spawnSync('bash', ['-n'], { input: script, encoding: 'utf8' });

  assert.equal(result.status, 0, result.stderr);
});
