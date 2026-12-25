import { dirname, join } from 'node:path';
import process from 'node:process';
import { hyperfine } from '@rasm/benchmark/hyperfine';
import { Array, Cause, Effect, FileSystem, Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const INHERITED_VARIABLES = /^(?:HOME|PATH|USER|UV_[A-Z_]+|CARGO_HOME|RUSTUP_HOME)$/v;
const WARMUP = 3;

// --- [OPERATIONS] ----------------------------------------------------------------------

const measureCommands = Effect.fnUntraced(function* <E, R, E2, R2>(
    { environment, mode, profiles }: { readonly environment: Record.ReadonlyRecord<string, string>; readonly mode: string; readonly profiles: string },
    commands: (
        scratch: string,
    ) => Effect.Effect<
        Array.NonEmptyReadonlyArray<Pick<Parameters<typeof hyperfine>[1], 'name' | 'runs' | 'setup' | 'prepare' | 'input'> & { readonly argv: readonly [string, ...string[]]; readonly profile?: Record.ReadonlyRecord<string, string>; readonly verify: (output: string, name: string) => Effect.Effect<void, E2, R2> }>,
        E,
        R
    >,
) {
    const fs = yield* FileSystem.FileSystem;
    const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'bench-commands-' });
    const env = { ...Record.filter({ ...process.env, ...environment }, (_, key) => INHERITED_VARIABLES.test(key)), LANG: 'C.UTF-8', TMPDIR: scratch };
    const rows = Array.map(yield* commands(scratch), ({ argv, runs, verify, profile, ...row }) => {
        const start = (flags: Pick<Parameters<typeof hyperfine>[1], 'runs' | 'warmup' | 'output'>, added = {}) => hyperfine(argv, { ...row, ...flags, cwd: scratch, env: { ...env, ...added } });
        const runToFile = (folder: string, added = {}) => {
            const output = join(folder, `${row.name.replaceAll(/[^\w\-.=]+/gv, '-')}.txt`);
            return Effect.andThen(fs.makeDirectory(dirname(output), { recursive: true }), start({ runs: 1, output }, added)).pipe(Effect.andThen(fs.readFileString(output)));
        };
        return { check: Effect.andThen(runToFile(join(scratch, 'verify')).pipe(Effect.flatMap((output) => verify(output, row.name))), mode === 'profile' && profile !== undefined ? runToFile(profiles, profile) : Effect.void), measured: start(mode === 'compare' ? { runs, warmup: WARMUP } : { runs: 1 }) };
    });
    const failWithAll = <F>(failures: Array.NonEmptyReadonlyArray<F>) => Effect.failCause(Cause.fromReasons(Array.map(failures, (failure) => Cause.makeFailReason(failure))));
    yield* Effect.validate(rows, ({ check }) => check, { discard: true }).pipe(Effect.catch(failWithAll));
    return Array.flatten(yield* Effect.validate(rows, ({ measured }) => measured).pipe(Effect.catch(failWithAll)));
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { measureCommands };
