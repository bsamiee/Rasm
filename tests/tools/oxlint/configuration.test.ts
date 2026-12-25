import { spawnSync } from 'node:child_process';
import { mkdtempDisposableSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { Schema } from 'effect';
import { expect, it } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const OXLINT = fileURLToPath(new URL('bin/oxlint', import.meta.resolve('oxlint/package.json')));

// --- [TESTS] ---------------------------------------------------------------------------

it('reports native, type-aware, Effect and plugin findings of one file', () => {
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
    const { status, stdout } = spawnSync(process.execPath, [OXLINT, '--format', 'json', input], { cwd: new URL('../../../', import.meta.url), encoding: 'utf-8' });
    const { diagnostics } = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ diagnostics: Schema.Array(Schema.Struct({ code: Schema.String })) })))(stdout);

    expect(diagnostics.map(({ code }) => code)).toStrictEqual(expect.arrayContaining(['typescript(no-floating-promises)', 'effecttsgo(global-error-in-effect-failure)', 'taraz(no-error-alias-in-failure)', 'taraz(no-field-in-log-message)']));
    expect(status).toBe(1);
});
