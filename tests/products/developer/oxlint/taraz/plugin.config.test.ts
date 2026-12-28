import { mkdtempDisposable, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { runProcess } from '@rasm/process/run';
import { Effect, Record, Schema } from 'effect';
import plugin from 'oxlint-plugin-taraz';
import manifest from 'oxlint/package.json' with { type: 'json' };
import { expect, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const OXLINT = [execPath, fileURLToPath(new URL(manifest.bin.oxlint, import.meta.resolve('oxlint/package.json'))), '--config', fileURLToPath(import.meta.resolve('oxlint-plugin-taraz/plugin.config'))] as const;

// --- [TESTS] ---------------------------------------------------------------------------

it('loads the exported configuration and enables every plugin rule as an error', async ({ signal }) => {
    const { stdout } = await Effect.runPromise(runProcess([...OXLINT, '--print-config']).pipe(Effect.provide(layer)), { signal });

    expect(Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(stdout)).toMatchObject({ jsPlugins: [fileURLToPath(import.meta.resolve('oxlint-plugin-taraz'))], rules: Record.mapEntries(plugin.rules, (_, name) => [`${plugin.meta.name}/${name}`, 'deny']) });
});

it.for([
    ['eslint(no-nested-ternary)', 'const label = isOpen ? open : isWide ? wide : narrow;'],
    ['oxc(no-accumulating-spread)', 'const byId = rows.reduce((held, row) => ({ ...held, [row.id]: row }), {});'],
] as const)('reports %s, whose form no plugin rule reports', async ([code, text], { signal }) => {
    await using folder = await mkdtempDisposable(join(tmpdir(), 'oxlint-config-'));
    await writeFile(join(folder.path, 'sample.ts'), text);
    const { stdout } = await Effect.runPromise(runProcess([...OXLINT, '--format=unix', folder.path], { accepts: (result) => result.hasExitCode(1) }).pipe(Effect.provide(layer)), { signal });

    expect(stdout).toContain(code);
});
