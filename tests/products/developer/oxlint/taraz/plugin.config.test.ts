import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempDisposableSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { Record, Schema } from 'effect';
import plugin from 'oxlint-plugin-taraz';
import { expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OXLINT = fileURLToPath(new URL('bin/oxlint', import.meta.resolve('oxlint/package.json')));

// --- [COMPOSITION] ---------------------------------------------------------------------

it('loads the exported configuration and enables every plugin rule as an error', () => {
    const config = fileURLToPath(import.meta.resolve('oxlint-plugin-taraz/plugin.config'));
    const printed = execFileSync(process.execPath, [OXLINT, '--config', config, '--print-config'], { encoding: 'utf-8' });

    expect(Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(printed)).toMatchObject({ jsPlugins: [fileURLToPath(import.meta.resolve('oxlint-plugin-taraz'))], rules: Record.mapEntries(plugin.rules, (_, name) => [`taraz/${name}`, 'deny']) });
});

it('runs plugin rules beside native TypeScript and Effect diagnostics in the workspace configuration', () => {
    using project = mkdtempDisposableSync(join(import.meta.dirname, 'lint-'));
    const input = join(project.path, 'program.ts');
    writeFileSync(
        input,
        `import { Console, Effect } from 'effect';

Effect.runPromise(Effect.fail(new Error('missing')));
const failure = new Error('local');
export const missing = Effect.fail(failure);
export const emit = Effect.forEach(['a'], Console.log);
`,
    );
    const { status, stdout } = spawnSync(process.execPath, [OXLINT, '--format', 'json', input], { cwd: new URL('../../../../../', import.meta.url), encoding: 'utf-8' });
    const { diagnostics } = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ diagnostics: Schema.Array(Schema.Struct({ code: Schema.String })) })))(stdout);

    expect(diagnostics.map(({ code }) => code)).toStrictEqual(expect.arrayContaining(['typescript(no-floating-promises)', 'effecttsgo(global-error-in-effect-failure)', 'taraz(no-error-alias-in-failure)', 'taraz(no-field-in-log-message)']));
    expect(status).toBe(1);
});
