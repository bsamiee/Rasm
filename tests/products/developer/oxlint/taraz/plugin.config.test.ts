import { spawnSync } from 'node:child_process';
import { mkdtempDisposableSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { Record, Schema } from 'effect';
import plugin from 'oxlint-plugin-taraz';
import { expect, it } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const OXLINT = fileURLToPath(new URL('bin/oxlint', import.meta.resolve('oxlint/package.json')));
const CONFIG = fileURLToPath(import.meta.resolve('oxlint-plugin-taraz/plugin.config'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = (...args: readonly string[]): string => spawnSync(process.execPath, [OXLINT, '--config', CONFIG, ...args], { encoding: 'utf-8' }).stdout;

// --- [TESTS] ---------------------------------------------------------------------------

it('loads the exported configuration and enables every plugin rule as an error', () => {
    expect(Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(run('--print-config'))).toMatchObject({ jsPlugins: [fileURLToPath(import.meta.resolve('oxlint-plugin-taraz'))], rules: Record.mapEntries(plugin.rules, (_, name) => [`taraz/${name}`, 'deny']) });
});

it.for([
    ['eslint(no-nested-ternary)', 'const label = isOpen ? open : isWide ? wide : narrow;'],
    ['oxc(no-accumulating-spread)', 'const byId = rows.reduce((held, row) => ({ ...held, [row.id]: row }), {});'],
] as const)('reports %s, whose form no plugin rule reports', ([code, text]) => {
    using folder = mkdtempDisposableSync(join(tmpdir(), 'oxlint-config-'));
    writeFileSync(join(folder.path, 'sample.ts'), text);

    expect(run('--format=unix', folder.path)).toContain(code);
});
