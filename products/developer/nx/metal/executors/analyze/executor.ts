import { findPackageJSON } from 'node:module';
import { availableParallelism, loadavg } from 'node:os';
import { dirname, join, relative, resolve } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Clock, Effect, FileSystem, Number, Option, Order, Predicate, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { Air } from '#/executors/analyze/air';

// --- [VALUES] --------------------------------------------------------------------------

const REFRESH_INSTRUCTIONS = 21_300_000;
const SEARCH = /^-(?:F|I|isystem)/v;
const PREAMBLE = /^(?:In file included from [^\n]*|\d+ (?:error|warning)s? (?:and \d+ errors? )?generated\.)\n?/gmv;
const LOCATED = /^[^\s:][^\n:]*(?=:\d+:\d+: )/gmv;
const DIAGNOSTIC = /^(?=[^\n\r:\u{2028}\u{2029}]+:\d+:\d+: (?:fatal )?(?:error|warning): )/mv;
const AIR = ['-S', '-emit-llvm', '-fno-finite-loops', '-gline-tables-only', '-o', '-'] as const;
const ANALYSIS = ['--analyze', '-D__metal_clamp(value,least,most,...)=__metal_##__VA_OPT__(f)##min(__metal_##__VA_OPT__(f)##max(value,least __VA_OPT__(,) __VA_ARGS__),most __VA_OPT__(,) __VA_ARGS__)'] as const;
const DEEP_STACK = ['sh', '-c', 'ulimit -s "$(ulimit -H -s)" && exec "$@"', 'sh'] as const;
const MODULE = 'textures';
const MODULE_MAP = join(dirname(findPackageJSON(import.meta.url) ?? ''), 'executors', 'analyze', MODULE, 'module.modulemap');
const INSPECTION = hashFile(fileURLToPath(import.meta.resolve('#/executors/analyze/air')));

// --- [TYPES] ---------------------------------------------------------------------------

const Group = Schema.Struct({
    units: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Workspace-relative .metal translation units to compile and analyze' }),
    includes: executor.defaulted(Schema.Array(Schema.String), [], 'Workspace-relative include search directories passed as -I'),
    pkgConfig: executor.defaulted(Schema.Array(Schema.NonEmptyString), [], 'pkg-config modules supplying system header and framework search paths'),
});
const Findings = Schema.Array(Schema.Struct({ key: Schema.String, text: Schema.String, headroom: Schema.Finite }));
const Held = Schema.fromJsonString(Schema.Struct({ key: Schema.String, files: Schema.Record(Schema.String, Schema.String), findings: Findings }));
type Ended = Effect.Success<ReturnType<typeof run>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const exited = ({ reason }: Pick<Ended, 'reason'>) => reason._tag === 'Exited';
const failed = ({ reason }: Pick<Ended, 'reason'>) => reason._tag !== 'Exited' || reason.code !== 0;

const dependencies = (root: string, rule: string) =>
    Array.dedupe(
        rule
            .replaceAll('\\\n', '')
            .trim()
            .split(/(?<!\\) +/v)
            .slice(1)
            .map((path) => relative(root, resolve(root, path.replaceAll(/\\(?=.)/gv, '')))),
    );

const diagnosed = (root: string, ended: Ended): typeof Findings.Type =>
    Array.match(
        ended.stderr
            .replaceAll(PREAMBLE, '')
            .replaceAll(LOCATED, (path) => relative(root, resolve(root, path)))
            .split(DIAGNOSTIC)
            .filter(String.isNonEmpty),
        { onEmpty: () => (failed(ended) ? [`${ended.subject} failed without a diagnostic\n`] : []), onNonEmpty: (blocks) => blocks },
    ).map((text) => ({ key: text.split('\n', 1).join(''), text, headroom: 1 }));

const reported = (shaders: readonly { readonly unit: string; readonly findings: typeof Findings.Type }[]) =>
    Record.values(
        Array.groupBy(
            shaders.flatMap(({ unit, findings }) => findings.map((finding) => ({ unit, ...finding }))),
            Struct.get('key'),
        ),
    )
        .map((held) => ({ worst: Array.min(held, Order.mapInput(Order.Number, Struct.get('headroom'))), stopped: new Set(held.map(Struct.get('unit'))).size }))
        .toSorted(Order.mapInput(Order.flip(Order.Number), Struct.get('stopped')))
        .map(({ worst: { text, unit }, stopped }) => `${text}stops ${stopped > 1 ? `${stopped} shaders` : unit}\n`)
        .join('');

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const analyze = executor.batch(
    Schema.Struct({
        config: Schema.NonEmptyString.annotate({ description: 'Metal compiler and static analyzer configuration file relative to the workspace root' }),
        groups: Schema.NonEmptyArray(Group).annotate({ description: 'Shader translation unit groups analyzed with their include paths' }),
        instructions: executor.defaulted(Schema.Finite, REFRESH_INSTRUCTIONS, 'Most instructions one thread may run, by default what it issues in one 60 Hz refresh at the 1.278 GHz of an M1 GPU'),
    }).annotate({
        description: 'Compiles shaders whose files changed, checks the LLVM AIR of those that compile for recursion and instruction limits, then runs Metal static analysis over them. Workspace-relative files or folders after the target select the shaders below them, or else the shaders that include a file there',
    }),
    (batch, { root, parallel }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const folder = join(root, NxWorkspace.cacheRoot(root), 'metal');
            const scratch = yield* fs.makeTempDirectoryScoped();
            const [busy = 0] = loadavg();
            const jobs = Number.clamp(Math.floor(availableParallelism() - busy), { minimum: 1, maximum: parallel });
            const each = { concurrency: jobs } as const;
            const xcrun = (words: Array.NonEmptyReadonlyArray<string>, options?: Parameters<typeof run>[1]) => run([...DEEP_STACK, 'nice', 'xcrun', '--sdk', 'macosx', ...words], { cwd: root, ...options });

            // --- [SELECTION]

            const packageOptions = Effect.fnUntraced(function* (name: string) {
                const { stdout } = yield* run(['pkg-config', '--cflags', name], { cwd: root });
                const flags = (yield* Effect.fromResult(CommandLine.template(Object.assign([stdout], { raw: [stdout] })))).filter(Predicate.isString);
                const options = flags.flatMap((flag, index) => Array.fromNullishOr(SEARCH.exec(flag)?.[0]).map((option) => `${option === '-F' ? option : '-isystem'}${flag === option ? (flags[index + 1] ?? '') : flag.slice(option.length)}`));
                return [name, options] as const;
            });
            const packages = new Map(yield* Effect.forEach(Array.dedupe(batch.flatMap(({ options }) => options.groups.flatMap(Struct.get('pkgConfig')))), packageOptions, each));
            const shaders = batch.flatMap(({ id, options: { config, groups, instructions } }) =>
                groups.flatMap(({ units, includes, pkgConfig }) => {
                    const search = Array.dedupe([...includes.map((at) => `-I${at}`), ...pkgConfig.flatMap((name) => packages.get(name) ?? [])]);
                    return units.map((unit) => ({ id, unit, instructions, compiler: ['metal', '--config', config, ...search, '-x', 'metal', unit] as const, config }));
                }),
            );
            const named = Array.dedupe(batch.flatMap(({ options }) => options.__unparsed__)).map((path) => relative(root, resolve(root, path)));
            const below = (path: string) => (file: string) => NxWorkspace.isContained(relative(path, file));
            const scanned = yield* Effect.cached(Effect.forEach(shaders, (shader) => Effect.map(xcrun([...shader.compiler, '-M', '-MG'], { accepts: exited }), (rule) => ({ shader, includes: (path: string) => failed(rule) || dependencies(root, rule.stdout).some(below(path)) })), each));
            const readers = (path: string) => Effect.map(scanned, (held) => held.flatMap(({ shader, includes }) => (includes(path) ? [shader] : [])));
            const found = yield* Effect.forEach(named, (path) =>
                Effect.map(
                    Array.match(
                        shaders.filter(({ unit }) => below(path)(unit)),
                        { onEmpty: () => readers(path), onNonEmpty: Effect.succeed },
                    ),
                    (selected) => ({ path, selected }),
                ),
            );
            const uncovered = found.flatMap(({ path, selected }) => (selected.length === 0 ? [path] : []));
            yield* uncovered.length === 0 ? Effect.void : NxError.of({ _tag: 'Refused', detail: `no shader of ${batch.map(({ project }) => project.name).join(', ')} is there or includes a file there` }, uncovered.join(', '));
            const chosen = named.length === 0 ? shaders : Array.dedupeWith(found.flatMap(Struct.get('selected')), (one, other) => one.unit === other.unit);

            // --- [RECORDS]

            const hashes = new Map<string, string | null>();
            const toolchain = yield* Effect.forEach([['--show-sdk-build-version'], ['metal', '--version']] as const, (words) => Effect.map(xcrun(words), ({ stdout }) => stdout.split('\n', 1)));
            const machine = hashObject([toolchain, process.env['MACOSX_DEPLOYMENT_TARGET'] ?? null]);
            const recall = Effect.fnUntraced(function* (name: string, key: string) {
                const held = yield* Effect.option(NxWorkspace.decodeFile(Held, `${name}.json`, { root: folder }));
                const unchanged = (file: string, hash: string) => hashes.getOrInsertComputed(file, (at) => hashFile(resolve(root, at))) === hash;
                return Option.filter(held, (stored) => stored.key === key && Record.toEntries(stored.files).every(([file, hash]) => unchanged(file, hash))).pipe(Option.map(Struct.get('findings')));
            });
            const record = Effect.fnUntraced(function* ({ name, key, started, rule }: { readonly name: string; readonly key: string; readonly started: number; readonly rule: string }, findings: typeof Findings.Type) {
                const at = join(folder, `${name}.json`);
                const listed = yield* NxWorkspace.read(rule);
                const files = Option.toArray(listed)
                    .flatMap((text) => dependencies(root, text))
                    .filter((file) => !file.endsWith('.pcm'));
                const read = yield* Effect.forEach(
                    files,
                    (file) =>
                        Effect.option(fs.stat(resolve(root, file))).pipe(
                            Effect.map(Option.flatMap(Struct.get('mtime'))),
                            Effect.map(Option.filter((written) => written.getTime() < started)),
                            Effect.map(Option.flatMap(() => Option.fromNullishOr(hashFile(resolve(root, file))))),
                            Effect.map(Option.map((hash) => [file, hash] as const)),
                        ),
                    each,
                );
                yield* Option.match(Option.filter(Option.all(read), Array.isReadonlyArrayNonEmpty), {
                    onNone: () => fs.remove(at, { force: true }),
                    onSome: (settled) =>
                        Effect.andThen(
                            fs.makeDirectory(dirname(at), { recursive: true }),
                            Effect.flatMap(Schema.encodeEffect(Held)({ key, files: Record.fromEntries(settled), findings }), (text) => fs.writeFileString(at, text)),
                        ),
                });
            });
            const known = yield* Effect.forEach(chosen, (shader) => {
                const key = hashObject([machine, INSPECTION, AIR, ANALYSIS, shader.compiler, shader.instructions]);
                return Effect.map(recall(shader.unit, key), (findings) => ({ ...shader, key, findings }));
            });
            const [changed, unchanged] = Array.partition(known, ({ findings, ...shader }) => Option.match(findings, { onNone: () => Result.succeed(shader), onSome: (held) => Result.fail({ ...shader, findings: held }) }));

            // --- [ANALYSIS]

            const loadTextures = Effect.fnUntraced(function* (config: string) {
                const module = join(folder, `${config}.pcm`);
                const rule = join(scratch, `${MODULE}.d`);
                const build = Effect.gen(function* () {
                    const started = yield* Clock.currentTimeMillis;
                    yield* fs.makeDirectory(dirname(module), { recursive: true });
                    yield* xcrun(['metal', '--config', config, '-fmodules-validate-input-files-content', '-MMD', '-MF', rule, '-Xclang', '-emit-module', '-Xclang', `-fmodule-name=${MODULE}`, '-x', 'metal', '-c', MODULE_MAP, '-o', module]);
                    yield* record({ name: config, key: machine, started, rule }, []);
                });
                const built = Option.isSome(yield* recall(config, machine)) && (yield* fs.exists(module));
                yield* built ? Effect.void : build;
                return [config, ['-fmodules-validate-input-files-content', '-Xclang', `-fmodule-file=${module}`]] as const;
            });
            const modules = new Map(yield* Effect.forEach(Array.dedupe(changed.map(Struct.get('config'))), loadTextures));
            const inspected = Effect.fnUntraced(function* (unit: string, instructions: number, air: string) {
                const counted = yield* xcrun(['metal-opt', ...Air.counting], { accepts: exited, stdin: Stream.encodeText(Stream.make(Air.native(air))) });
                const { recursive, excess } = Air.inspect(counted.stdout, counted.stderr, instructions);
                const at = ({ path = unit, line = '1' }: { readonly path?: string | undefined; readonly line?: string | undefined }) => `${relative(root, resolve(root, path))}:${line}:1: error:`;
                const refused = [
                    ...recursive.map((place) => ({ key: `${at(place)} recursion`, text: `${at(place)} recursion survives compilation and can exceed maxCallStackDepth. Return a scalar or vector from the fold or move the final transformation into its terminal branch.\n`, headroom: 0 })),
                    ...excess.map((held) => ({
                        key: `${at(held)} instructions`,
                        text: `${at(held)} one thread can run ${held.instructions.toLocaleString('en-US')} instructions in ${held.rounds.toLocaleString('en-US')} rounds here, and one display refresh fits ${instructions.toLocaleString('en-US')}. End the count at a constant with an integer min, or split the work over dispatches.\n`,
                        headroom: instructions / held.instructions,
                    })),
                ];
                return failed(counted) ? diagnosed(root, counted) : refused;
            });
            const analyzed = yield* Effect.forEach(
                changed,
                Effect.fnUntraced(function* (shader, index) {
                    const { unit, config, compiler, instructions } = shader;
                    const started = yield* Clock.currentTimeMillis;
                    const rule = join(scratch, `${index}.d`);
                    const compiled = yield* xcrun([...compiler, ...(modules.get(config) ?? []), '-MMD', '-MF', rule, ...AIR], { accepts: exited });
                    const refused = [...diagnosed(root, compiled), ...(failed(compiled) ? [] : yield* inspected(unit, instructions, compiled.stdout))];
                    const findings = refused.length > 0 ? refused : diagnosed(root, yield* xcrun([...compiler, ...ANALYSIS], { accepts: exited }));
                    yield* record({ ...shader, name: unit, started, rule }, findings);
                    return { ...shader, findings };
                }),
                each,
            );
            return batch.map(({ id }) => {
                const covered = [...unchanged, ...analyzed].filter((shader) => shader.id === id);
                const kept = unchanged.filter((shader) => shader.id === id).length;
                const stopped = covered.filter(({ findings }) => findings.length > 0);
                return { task: id, result: { success: stopped.length === 0, terminalOutput: `${reported(stopped)}${covered.length} of ${shaders.filter((shader) => shader.id === id).length} shaders covered: ${covered.length - kept} compiled, ${kept} unchanged, ${stopped.length} refused, ${jobs} at a time\n` } };
            });
        }).pipe(Effect.scoped, Effect.map(Stream.fromIterable), Stream.unwrap),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyze };
