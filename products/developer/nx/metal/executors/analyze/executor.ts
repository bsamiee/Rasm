import { relative, resolve } from 'node:path';
import { stderr } from 'node:process';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Order, Predicate, Schema, Stream, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { Air } from '#/executors/analyze/air';

// --- [VALUES] --------------------------------------------------------------------------

const SEARCH_FLAGS = ['-I', '-isystem', '-F'] as const;
const REFRESH_INSTRUCTIONS = 21_300_000;
const DIAGNOSTIC_SPLIT = /(?<!^In file included from [^\n\r\u{2028}\u{2029}]*(?:\r\n|[\n\r\u{2028}\u{2029}]))(?=^(?:In file included from |[^\n\r\u{2028}\u{2029}]+:\d+:\d+: (?:fatal )?(?:error|warning): |\d+ (?:error|warning)s? generated\.$))/mv;

// --- [TYPES] ---------------------------------------------------------------------------

const Group = Schema.Struct({
    units: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Workspace-relative .metal translation units to compile and analyze' }),
    includes: executor.defaulted(Schema.Array(Schema.String), [], 'Workspace-relative include search directories passed as -I'),
    pkgConfig: executor.defaulted(Schema.Array(Schema.NonEmptyString), [], 'pkg-config modules supplying system header and framework search paths'),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const analyze = executor(
    Schema.Struct({
        config: Schema.NonEmptyString.annotate({ description: 'Metal compiler and static analyzer configuration file relative to the workspace root' }),
        groups: Schema.NonEmptyArray(Group).annotate({ description: 'Shader translation unit groups analyzed with their include paths' }),
        instructions: executor.defaulted(Schema.Finite, REFRESH_INSTRUCTIONS, 'Most instructions one thread may run, by default what it issues in one 60 Hz refresh at the 1.278 GHz of an M1 GPU'),
    }).annotate({ description: 'Runs Metal static analysis and LLVM AIR recursion and instruction limit checks over shader groups' }),
    function* ({ config, groups, instructions }, { root, project, parallel }) {
        const packageOptions = Effect.fnUntraced(function* (name: string) {
            const { stdout } = yield* run(['pkg-config', '--cflags', name], { cwd: root });
            const flags = (yield* Effect.fromResult(CommandLine.template(Object.assign([stdout], { raw: [stdout] })))).filter(Predicate.isString);
            const options = flags.flatMap((flag, index) => {
                const prefix = SEARCH_FLAGS.find((option) => flag.startsWith(option));
                return prefix === undefined ? [] : Array.fromNullishOr(flag === prefix ? flags[index + 1] : flag.slice(prefix.length)).map((path) => `${prefix === '-F' ? prefix : '-isystem'}${path}`);
            });
            return [name, options] as const;
        });
        const packages = new Map(yield* Effect.forEach(Array.dedupe(groups.flatMap(Struct.get('pkgConfig'))), packageOptions, { concurrency: parallel }));
        const tasks = groups.flatMap(({ units, includes, pkgConfig }) => {
            const search = Array.dedupe([...includes.map((at) => `-I${at}`), ...pkgConfig.flatMap((name) => packages.get(name) ?? [])]);
            const compile = (...args: readonly string[]) => run(['xcrun', '--sdk', 'macosx', 'metal', '--config', config, ...search, '-x', 'metal', ...args], { cwd: root });
            return units.flatMap((unit) => [
                compile('--analyze', unit).pipe(Effect.map((analyzed) => ({ diagnostics: analyzed.stderr, passed: true }))),
                compile('-S', '-emit-llvm', '-fno-finite-loops', '-gline-tables-only', '-o', '-', unit).pipe(
                    Effect.flatMap((compiled) => Effect.map(run(['xcrun', '--sdk', 'macosx', 'metal-opt', ...Air.counting], { cwd: root, stdin: Stream.encodeText(Stream.make(Air.native(compiled.stdout))) }), (counted) => ({ compiled, ...Air.inspect(counted.stdout, counted.stderr, instructions) }))),
                    Effect.map(({ compiled, recursive, excess }) => {
                        const at = ({ path = unit, line = '1' }: { readonly path?: string | undefined; readonly line?: string | undefined }) => `${relative(root, resolve(root, path))}:${line}:1: error:`;
                        const heaviest = Object.values(Array.groupBy(excess, at)).map((held) => Array.max(held, Order.mapInput(Order.Number, Struct.get('instructions'))));
                        const errors = [
                            ...recursive.map((place) => `${at(place)} recursion survives compilation of ${unit} and can exceed maxCallStackDepth. Return a scalar or vector from the fold or move the final transformation into its terminal branch.\n`),
                            ...heaviest.map(
                                (held) =>
                                    `${at(held)} one thread can run ${held.instructions.toLocaleString('en-US')} instructions in ${held.rounds.toLocaleString('en-US')} rounds here, compiled in ${unit}, and one display refresh fits ${instructions.toLocaleString('en-US')}. End the count at a constant with an integer min, or split the work over dispatches.\n`,
                            ),
                        ];
                        return { diagnostics: [compiled.stderr, ...errors].join(''), passed: errors.length === 0 };
                    }),
                ),
            ]);
        });
        const reports = yield* Effect.forEach(
            tasks,
            Effect.catchTag('ExitError', (error) => Effect.succeed({ diagnostics: error.stderr || `${error.message}\n`, passed: false })),
            { concurrency: parallel },
        );
        const blocks = new Map(reports.flatMap(({ diagnostics }) => diagnostics.split(DIAGNOSTIC_SPLIT).map((block) => [block.replace(/^(?:In file included from [^\n]*\n)+/v, ''), block] as const)));
        const written = [...blocks.values()].join('');
        yield* written.length > 0 ? Effect.sync(() => stderr.write(written)) : Effect.void;
        yield* reports.every(Struct.get('passed')) ? Effect.void : NxError.of({ _tag: 'Refused', detail: 'Metal static analysis or AIR check failed' }, project.name);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyze };
