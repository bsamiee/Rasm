import { dirname, join } from 'node:path';
import process from 'node:process';
import { Hyperfine } from '@rasm/benchmark/hyperfine';
import { Array, Cause, Effect, FileSystem, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEPT = /^(?:HOME|PATH|USER|UV_[A-Z_]+|CARGO_HOME|RUSTUP_HOME)$/v;
const WARMUP = 3;

// --- [COMPOSITION] ---------------------------------------------------------------------

const measureCommands = Effect.fnUntraced(function* <E, R, E2, R2>(
    { mode, diagnostic, profiles }: { readonly mode: string; readonly diagnostic: boolean; readonly profiles: string },
    commands: (
        scratch: string,
    ) => Effect.Effect<
        Array.NonEmptyReadonlyArray<
            Pick<Parameters<typeof Hyperfine.measure>[1], 'name' | 'runs' | 'setup' | 'prepare' | 'input'> & { readonly argv: readonly [string, ...string[]]; readonly profile?: Record.ReadonlyRecord<string, string>; readonly verify: (output: string, name: string) => Effect.Effect<void, E2, R2> }
        >,
        E,
        R
    >,
) {
    const fs = yield* FileSystem.FileSystem;
    const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'bench-commands-' });
    const env = { ...Record.filter(process.env, (_, key) => KEPT.test(key)), LANG: 'C.UTF-8', TMPDIR: scratch };
    const rows = Array.map(yield* commands(scratch), ({ argv, runs, verify, profile, ...row }) => {
        const start = (flags: Pick<Parameters<typeof Hyperfine.measure>[1], 'runs' | 'warmup' | 'output'>, added = {}) => Hyperfine.measure(argv, { ...row, ...flags, cwd: scratch, env: { ...env, ...added } });
        const written = (folder: string, added = {}) => {
            const output = join(folder, `${row.name.replaceAll(/[^\w\-.=]+/gv, '-')}.txt`);
            return Effect.andThen(fs.makeDirectory(dirname(output), { recursive: true }), start({ runs: 1, output }, added)).pipe(Effect.andThen(fs.readFileString(output)));
        };
        return { check: Effect.andThen(written(join(scratch, 'verify')).pipe(Effect.flatMap((output) => verify(output, row.name))), mode === 'profile' && profile !== undefined ? written(profiles, profile) : Effect.void), measured: start(diagnostic ? { runs: 1 } : { runs, warmup: WARMUP }) };
    });
    const every = <F>(failures: Array.NonEmptyReadonlyArray<F>) => Effect.failCause(Cause.fromReasons(Array.map(failures, (failure) => Cause.makeFailReason(failure))));
    yield* Effect.validate(rows, ({ check }) => check, { discard: true }).pipe(Effect.catch(every));
    return Array.flatten(yield* Effect.validate(rows, ({ measured }) => measured).pipe(Effect.catch(every)));
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { measureCommands };
