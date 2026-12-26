import { relative, resolve } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { ContentStore } from '@rasm/nx-cpp/content-store';
import { Includes } from '@rasm/nx-cpp/includes';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, Option, Order, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { MetalCompiler } from '#/compiler';
import { Air } from '#/executors/analyze/air';
import { Rounds } from '#/executors/analyze/rounds';

// --- [VALUES] --------------------------------------------------------------------------

const REFRESH_INSTRUCTIONS = 21_300_000;
const SEARCH = /^-(?:F|I|isystem)/v;
const PREAMBLE = /^(?:In (?:file included|module '[^\n']+' imported) from [^\n]*|\d+ (?:error|warning)s? (?:and \d+ errors? )?generated\.)\n?/gmv;
const LOCATED = /^[^\s:][^\n:]*(?=:\d+:\d+: )/gmv;
const DIAGNOSTIC = /^(?=[^\n\r:\u{2028}\u{2029}]+:\d+:\d+: (?:fatal )?(?:error|warning): )/mv;
const INSPECTION = hashFile(fileURLToPath(import.meta.resolve('#/executors/analyze/air')));

// --- [TYPES] ---------------------------------------------------------------------------

const Group = Schema.Struct({
    units: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Workspace-relative .metal translation units to compile and analyze' }),
    includes: executor.withDefault(Schema.Array(Schema.String), [], 'Workspace-relative include search directories passed as -I'),
    pkgConfig: executor.withDefault(Schema.Array(Schema.NonEmptyString), [], 'pkg-config modules supplying system header and framework search paths'),
    options: executor.withDefault(Schema.Array(Schema.NonEmptyString), [], 'Additional Metal compiler options derived from owning build targets'),
});
const Findings = Schema.Array(Schema.Struct({ key: Schema.String, text: Schema.String, headroom: Schema.Finite }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeFindings = Schema.encodeEffect(Schema.fromJsonString(Findings));
const decodeFindings = Schema.decodeEffect(Schema.fromJsonString(Findings));
const failed = (ended: Effect.Success<ReturnType<typeof runProcess>>) => !ended.hasExitCode(0);

const diagnosed = (root: string, unit: string, ended: { readonly text: string; readonly failed: boolean }): typeof Findings.Type =>
    Array.match(
        ended.text
            .replaceAll(PREAMBLE, '')
            .replaceAll(LOCATED, (path) => relative(root, resolve(root, path)))
            .split(DIAGNOSTIC)
            .filter(String.isNonEmpty),
        { onEmpty: () => (ended.failed ? [`${unit}:1:1: error: compiler failed without a diagnostic\n`] : []), onNonEmpty: (blocks) => blocks },
    ).map((text) => ({ key: text.split('\n', 1).join(''), text, headroom: 1 }));

const gathered = (shaders: readonly { readonly unit: string; readonly findings: typeof Findings.Type }[]) =>
    Record.values(
        Array.groupBy(
            shaders.flatMap(({ unit, findings }) => findings.map((finding) => ({ unit, ...finding }))),
            Struct.get('key'),
        ),
    )
        .map((held) => ({ ...Array.min(held, Order.mapInput(Order.Number, Struct.get('headroom'))), stopped: new Set(held.map(Struct.get('unit'))).size }))
        .toSorted(Order.mapInput(Order.flip(Order.Number), Struct.get('stopped')))
        .map(({ text, unit, stopped }) => `${text}stops ${stopped > 1 ? `${stopped} shaders` : unit}\n`);

const analysis = Effect.fnUntraced(function* (root: string) {
    const { xcrun, seat, remember, compile, analyze } = yield* MetalCompiler(root);
    const inspected = Effect.fnUntraced(function* (unit: string, instructions: number, at: string) {
        const air = yield* xcrun(['metal-opt', '-S', at, '-o', '-']);
        const counted = yield* xcrun(['metal-opt', ...Air.counting], { stdin: Stream.encodeText(Stream.make(Air.native(air.stdout))) });
        const { recursive, excess, oversized } = Air.inspect(counted.stdout, counted.stderr, instructions);
        const place = ({ path = unit, line = '1' }: { readonly path?: string | undefined; readonly line?: string | undefined }) => `${relative(root, resolve(root, path))}:${line}:1: error:`;
        const refused = [
            ...recursive.map((held) => ({ key: `${place(held)} recursion`, text: `${place(held)} recursion survives compilation and can exceed maxCallStackDepth. Return a scalar or vector from the fold or move the final transformation into its terminal branch.\n`, headroom: 0 })),
            ...excess.map((held) => ({
                key: `${place(held)} instructions`,
                text: `${place(held)} one thread can run ${held.instructions.toLocaleString('en-US')} instructions in ${held.rounds.toLocaleString('en-US')} rounds here and ${held.entry.instructions.toLocaleString('en-US')} in all of ${held.entry.name}, while one display refresh fits ${instructions.toLocaleString('en-US')}. End the count at a constant with an integer min, or split the work over dispatches.\n`,
                headroom: instructions / held.entry.instructions,
            })),
            ...oversized.map((held) => {
                const overParameters = held.parameters > Air.valueLimit;
                const direction = [...(overParameters ? [`passes ${held.parameters} bytes`] : []), ...(held.returned > Air.valueLimit ? [`returns ${held.returned} bytes`] : [])].join(' and ');
                const replacement = overParameters ? 'Pass large structs by `const thread T&` or `thread T&`, or inline the helper.' : 'Write large results through a `thread T&` parameter or inline the helper.';
                const heading = place(held);
                return { key: `${heading} by-value`, text: `${heading} out-of-line call ${direction} by value, past the ${Air.valueLimit}-byte Metal ABI limit where Apple's GPU backend corrupts fields. ${replacement}\n`, headroom: Air.valueLimit / Math.max(held.parameters, held.returned) };
            }),
        ];
        const broken = [air, counted].find(failed);
        return { started: 0, text: yield* encodeFindings(broken === undefined ? refused : diagnosed(root, unit, { text: broken.stderr, failed: true })), failed: broken !== undefined, files: broken === undefined ? Option.some([]) : Option.none() };
    });
    return Effect.fnUntraced(function* <S extends { readonly unit: string; readonly words: readonly string[]; readonly instructions: number }>(shader: S) {
        const { unit, words, instructions } = shader;
        const compiled = yield* compile(unit, words);
        const read = Effect.gen(function* () {
            const counted = yield* remember(hashObject([INSPECTION, instructions, unit, hashFile(compiled.at)]), () => seat(inspected(unit, instructions, compiled.at)));
            const refused = yield* decodeFindings(counted.text);
            return refused.length > 0 ? refused : diagnosed(root, unit, yield* analyze(unit, words)).filter(({ key }) => NxWorkspace.isContained(key.split(':', 1).join('')));
        });
        const refused = diagnosed(root, unit, compiled);
        return { ...shader, reused: compiled.reused, findings: refused.length > 0 ? refused : yield* read };
    });
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const analyzeExecutor = executor.batch(
    Schema.Struct({
        config: Schema.NonEmptyString.annotate({ description: 'Metal compiler and static analyzer configuration file relative to the workspace root' }),
        groups: Schema.NonEmptyArray(Group).annotate({ description: 'Shader translation unit groups analyzed with their include paths' }),
        instructions: executor.withDefault(
            Schema.Finite,
            REFRESH_INSTRUCTIONS,
            'Most instructions one thread may run, by default what it issues in one 60 Hz refresh at the 1.278 GHz of an M1 GPU. The count follows the longest path a thread can take, and a SIMD group with threads on different arms runs each arm in turn, so it takes up to as many times longer as it has arms',
        ),
        owners: Schema.optionalKey(Schema.NonEmptyString).annotate({
            description: 'JSON object of owner to path pattern, the first match owning a file. Runs on, checking a snapshot of each new state of the checkout with clangd beside the shaders, and writes the findings of each owner to found/<owner>.md beside this file',
        }),
        also: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Shell command each round of owners runs in the checkout, its findings handed out with the others' }),
    }).annotate({
        description:
            'Compiles shaders whose files changed, checks the LLVM AIR of those that compile for recursion, instruction limits, and oversized out-of-line by-value calls, then runs Metal static analysis over them. Workspace-relative files or folders after the target select the shaders below them, or else the shaders that include a file there, and a header named is compiled by itself too',
    }),
    (batch, { root }) =>
        Effect.gen(function* () {
            const each = { concurrency: ContentStore.places } as const;

            // --- [SELECTION]

            const packageOptions = Effect.fnUntraced(function* (name: string) {
                const { stdout } = yield* runProcess(['pkg-config', '--cflags', name], { cwd: root });
                const flags = (yield* Effect.fromResult(CommandLine.template(Object.assign([stdout], { raw: [stdout] })))).filter(Predicate.isString);
                const options = flags.flatMap((flag, index) => Array.fromNullishOr(SEARCH.exec(flag)?.[0]).map((option) => `${option === '-F' ? option : '-isystem'}${flag === option ? (flags[index + 1] ?? '') : flag.slice(option.length)}`));
                return [name, options] as const;
            });
            const packages = new Map(yield* Effect.forEach(Array.dedupe(batch.flatMap(({ options }) => options.groups.flatMap(Struct.get('pkgConfig')))), packageOptions, each));
            const target = Array.fromNullishOr(process.env['MACOSX_DEPLOYMENT_TARGET']).map((version) => `-mmacosx-version-min=${version}`);
            const shaders = batch.flatMap(({ id, options: { config, groups, instructions } }) =>
                groups.flatMap(({ units, includes, pkgConfig, options }) => {
                    const words = ['--config', config, ...target, ...options, ...includes.map((at) => `-I${at}`), ...pkgConfig.flatMap((name) => packages.get(name) ?? [])];
                    return units.map((unit) => ({ id, unit, instructions, includes, words }));
                }),
            );
            const reached = Includes(root);
            const named = Array.dedupe(batch.flatMap(({ options }) => options.__unparsed__)).map((path) => relative(root, resolve(root, path)));
            const found = named.map((path) => {
                const below = (file: string) => NxWorkspace.isContained(relative(path, file));
                const own = shaders.filter(({ unit }) => below(unit));
                const readers = own.length > 0 ? own : shaders.filter(({ unit, includes }) => reached(unit, includes).some(below));
                return { path, selected: [...(path.endsWith('.h') ? readers.slice(0, 1).map((reader) => ({ ...reader, unit: path })) : []), ...readers] };
            });
            const uncovered = found.flatMap(({ path, selected }) => (selected.length === 0 ? [path] : []));
            yield* uncovered.length === 0 ? Effect.void : NxError.of({ _tag: 'Refused', detail: `no shader of ${batch.map(({ project }) => project.name).join(', ')} is there or includes a file there` }, uncovered.join(', '));
            const chosen = named.length === 0 ? shaders : Array.dedupeWith(found.flatMap(Struct.get('selected')), (one, other) => one.unit === other.unit);

            // --- [ANALYSIS]

            const checking = (at: string, selected: typeof chosen) => Effect.flatMap(analysis(at), (check) => Effect.forEach(selected, check, each));
            yield* Effect.forEach(
                batch.flatMap(({ options: { owners, also } }) => (owners === undefined ? [] : [{ owners: resolve(root, owners), ...(also !== undefined && { also }) }])).slice(0, 1),
                (stated) =>
                    Rounds(root, stated, (tree, listed) => {
                        const units = new Map(shaders.map((shader) => [shader.unit, shader] as const));
                        const loose = shaders.filter(({ id }) => batch.some((task) => task.id === id && task.project.data.root === '.')).slice(0, 1);
                        return Effect.map(
                            checking(
                                tree,
                                listed.flatMap((unit) => Array.fromNullishOr(units.get(unit) ?? loose.map((shader) => ({ ...shader, unit }))[0])),
                            ),
                            (told) => ({ findings: gathered(told), summary: `${told.filter(({ findings }) => findings.length === 0).length} of ${told.length} shaders clean, ${told.filter(({ reused }) => !reused).length} compiled` }),
                        );
                    }),
                { discard: true },
            );
            const analyzed = yield* checking(root, chosen);
            return batch.map(({ id }) => {
                const covered = analyzed.filter((shader) => shader.id === id);
                const kept = covered.filter(Struct.get('reused')).length;
                const stopped = covered.filter(({ findings }) => findings.length > 0);
                return { task: id, result: { success: stopped.length === 0, terminalOutput: `${gathered(stopped).join('')}${covered.length} of ${shaders.filter((shader) => shader.id === id).length} shaders covered: ${covered.length - kept} compiled, ${kept} unchanged, ${stopped.length} refused\n` } };
            });
        }).pipe(Effect.scoped, Effect.map(Stream.fromIterable), Stream.unwrap),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyzeExecutor };
