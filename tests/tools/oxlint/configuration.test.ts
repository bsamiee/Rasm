import { mkdtempDisposable, realpath, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { runProcess } from '@rasm/process/run';
import { Effect, Formatter, Schema, Struct } from 'effect';
import manifest from 'oxlint/package.json' with { type: 'json' };
import { expect, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const OXLINT = fileURLToPath(new URL(manifest.bin.oxlint, import.meta.resolve('oxlint/package.json')));
const ROOT = join(import.meta.dirname, '../../..');

// --- [TESTS] ---------------------------------------------------------------------------

it('reports native, type-aware, Effect and plugin findings of one file', async ({ signal }) => {
    await using project = await mkdtempDisposable(join(await realpath(tmpdir()), 'oxlint-program-'));
    const input = join(project.path, 'program.ts');
    await symlink(join(import.meta.dirname, 'node_modules'), join(project.path, 'node_modules'));
    await writeFile(join(project.path, 'tsconfig.json'), Formatter.formatJson({ extends: join(ROOT, '.config/typescript/base.json'), compilerOptions: { rootDir: '.' }, include: ['*.ts'] }));
    await writeFile(
        input,
        `import { Console, Effect } from 'effect';

Effect.runPromise(Effect.fail(new Error('missing')));
const failure = new Error('local');
export const missing = Effect.fail(failure);
export const emit = Effect.forEach(['a'], Console.log);
`,
    );
    const { stdout } = await Effect.runPromise(runProcess([execPath, OXLINT, '--config', join(ROOT, 'oxlint.config.ts'), '--format', 'json', input], { cwd: project.path, accepts: (result) => result.hasExitCode(1) }).pipe(Effect.provide(layer)), { signal });
    const { diagnostics } = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ diagnostics: Schema.Array(Schema.Struct({ code: Schema.String })) })))(stdout);

    expect(diagnostics.map(Struct.get('code'))).toStrictEqual(expect.arrayContaining(['typescript(no-floating-promises)', 'effecttsgo(global-error-in-effect-failure)', 'taraz(no-error-alias-in-failure)', 'taraz(no-field-in-log-message)']));
});
