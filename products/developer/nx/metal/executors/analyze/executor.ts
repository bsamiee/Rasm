import { readdirSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { dirname, join, relative, resolve } from 'node:path';
import process from 'node:process';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Clock, Effect, FileSystem, Number, Option, Order, Predicate, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { type ChildProcess, CommandLine } from 'effect/process';
import { Air } from '#/executors/analyze/air';

// --- [VALUES] --------------------------------------------------------------------------

const SEARCH_FLAGS = ['-I', '-isystem', '-F'] as const;
const REFRESH_INSTRUCTIONS = 21_300_000;
const DIAGNOSTIC_SPLIT = /(?<!^In file included from [^\n\r\u{2028}\u{2029}]*(?:\r\n|[\n\r\u{2028}\u{2029}]))(?=^(?:In file included from |[^\n\r\u{2028}\u{2029}]+:\d+:\d+: (?:fatal )?(?:error|warning): |\d+ (?:error|warning)s? generated\.$))/mv;
const DIAGNOSTIC = /^(?<includes>(?:In file included from [^\n]*\n)*)(?<key>[^\n]+:\d+:\d+: [^\n]*)/v;
const LOCATED = /^(?<opening>In file included from )?(?<path>[^\n:]+)(?=:\d+[:,])/gmv;
const DEPENDENCY = /(?:\\.|[^\s\\])+(?=\s|$)/gv;
const TEXTURES = join(dirname(findPackageJSON(import.meta.url) ?? ''), 'executors', 'analyze', 'textures', 'module.modulemap');
const CODE = readdirSync(import.meta.dirname, { recursive: true, encoding: 'utf-8' }).map((file) => hashFile(join(import.meta.dirname, file)));

// --- [TYPES] ---------------------------------------------------------------------------

const Group = Schema.Struct({
    units: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Workspace-relative .metal translation units to compile and analyze' }),
    includes: executor.defaulted(Schema.Array(Schema.String), [], 'Workspace-relative include search directories passed as -I'),
    pkgConfig: executor.defaulted(Schema.Array(Schema.NonEmptyString), [], 'pkg-config modules supplying system header and framework search paths'),
});
const Finding = Schema.Struct({ key: Schema.String, text: Schema.String, weight: Schema.Number });
const Verdict = Schema.Struct({ passed: Schema.Boolean, findings: Schema.Array(Finding) });
const Held = Schema.fromJsonString(Schema.toCodecJson(Schema.Struct({ key: Schema.String, files: Schema.Record(Schema.String, Schema.NullOr(Schema.String)), verdict: Verdict })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const heaviest = Array.max(Order.mapInput(Order.Number, Struct.get<typeof Finding.Type, 'weight'>('weight')));

const diagnosed = (root: string, unit: string, printed: string): readonly (typeof Finding.Type)[] => {
    const text = printed.replaceAll(LOCATED, (_, opening: string | undefined, path: string) => `${opening ?? ''}${relative(root, resolve(root, path))}`);
    const blocks = text.split(DIAGNOSTIC_SPLIT).flatMap((block) => Array.fromNullishOr(DIAGNOSTIC.exec(block)?.groups?.['key']).map((key) => ({ key, text: block, weight: 0 })));
    return blocks.length === 0 && String.isNonEmpty(text.trim()) ? [{ key: unit, text: `${unit}: ${text}`, weight: 0 }] : blocks;
};

const reports = (verdicts: readonly { readonly id: string; readonly unit: string; readonly verdict: typeof Verdict.Type }[]) =>
    Map.groupBy(
        verdicts.flatMap(({ id, unit, verdict }) => verdict.findings.map((finding) => ({ id, unit, finding }))),
        ({ finding }) => finding.key,
    )
        .values()
        .filter(Array.isArrayNonEmpty)
        .map((held) => ({ id: held[0].id, text: heaviest(Array.map(held, Struct.get('finding'))).text, shaders: new Set(held.map(Struct.get('unit'))).size }))
        .toArray()
        .toSorted(Order.mapInput(Order.flip(Order.Number), Struct.get('shaders')))
        .map(({ id, text, shaders }) => ({ id, text: shaders > 1 ? `${text}found in ${shaders} shaders\n` : text }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const analyze = executor.batch(
    Schema.Struct({
        config: Schema.NonEmptyString.annotate({ description: 'Metal compiler and static analyzer configuration file relative to the workspace root' }),
        groups: Schema.NonEmptyArray(Group).annotate({ description: 'Shader translation unit groups analyzed with their include paths' }),
        instructions: executor.defaulted(Schema.Finite, REFRESH_INSTRUCTIONS, 'Most instructions one thread may run, by default what it issues in one 60 Hz refresh at the 1.278 GHz of an M1 GPU'),
    }).annotate({ description: 'Compiles the shaders of each batched project whose files changed, then checks LLVM AIR for recursion and instruction limits and runs Metal static analysis over those that compile. Files or folders named after the target select shaders below them, and a header compiles by itself' }),
    (batch, { root, cwd, parallel }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const folder = join(root, NxWorkspace.cacheRoot(root), 'metal');
            const scratch = yield* fs.makeTempDirectoryScoped();
            const hashes = new Map<string, string | null>();
            const hashed = (file: string) => hashes.getOrInsertComputed(file, (at) => hashFile(resolve(root, at)));
            const xcrun = (words: readonly string[], options?: ChildProcess.CommandOptions) => run(['nice', 'xcrun', '--sdk', 'macosx', ...words], { cwd: root, ...options });
            const each = { concurrency: parallel } as const;
            const toolchain = yield* Effect.forEach([['--show-sdk-build-version'], ['metal', '--version']], (words) => Effect.map(xcrun(words), ({ stdout }) => stdout.split('\n', 1)));
            const machine = hashObject([toolchain, process.env['MACOSX_DEPLOYMENT_TARGET'] ?? null]);
            const identity = hashObject([machine, CODE]);

            // --- [RECORDS]

            const recorded = Effect.fnUntraced(function* (name: string, key: string) {
                const held = yield* Effect.option(NxWorkspace.decodeFile(Held, `${name}.json`, { root: folder }));
                return Option.filter(held, (found) => found.key === key && Record.toEntries(found.files).every(([file, hash]) => hash !== null && hashed(file) === hash)).pipe(Option.map(Struct.get('verdict')));
            });
            const record = Effect.fnUntraced(function* (name: string, key: string, started: number, dependencies: string, verdict: typeof Verdict.Type) {
                const listed = yield* NxWorkspace.read(dependencies);
                const files = Option.toArray(listed).flatMap((text) => Array.dedupe((text.slice(text.indexOf(': ') + 1).match(DEPENDENCY) ?? []).map((path) => relative(root, resolve(root, path.replaceAll(/\\(?=.)/gv, ''))))));
                const edited = yield* Effect.forEach(files, (file) => Effect.option(fs.stat(resolve(root, file))), each);
                const settled = files.length > 0 && edited.every(Option.exists(({ mtime }) => Option.exists(mtime, (date) => date.getTime() < started)));
                const at = join(folder, `${name}.json`);
                yield* settled
                    ? Schema.encodeEffect(Held)({ key, files: Record.fromIterableWith(files, (file) => [file, hashFile(resolve(root, file))]), verdict }).pipe(Effect.flatMap((text) => Effect.andThen(fs.makeDirectory(dirname(at), { recursive: true }), fs.writeFileString(at, text))))
                    : fs.remove(at, { force: true });
            });

            // --- [SELECTION]

            const packageOptions = Effect.fnUntraced(function* (name: string) {
                const { stdout } = yield* run(['pkg-config', '--cflags', name], { cwd: root });
                const flags = (yield* Effect.fromResult(CommandLine.template(Object.assign([stdout], { raw: [stdout] })))).filter(Predicate.isString);
                const options = flags.flatMap((flag, index) => {
                    const prefix = SEARCH_FLAGS.find((option) => flag.startsWith(option));
                    return prefix === undefined ? [] : Array.fromNullishOr(flag === prefix ? flags[index + 1] : flag.slice(prefix.length)).map((path) => `${prefix === '-F' ? prefix : '-isystem'}${path}`);
                });
                return [name, options] as const;
            });
            const packages = new Map(yield* Effect.forEach(Array.dedupe(batch.flatMap(({ options }) => options.groups.flatMap(Struct.get('pkgConfig')))), packageOptions, each));
            const shaders = batch.flatMap(({ id, options: { config, groups, instructions } }) =>
                groups.flatMap(({ units, includes, pkgConfig }) => {
                    const search = Array.dedupe([...includes.map((at) => `-I${at}`), ...pkgConfig.flatMap((name) => packages.get(name) ?? [])]);
                    return units.map((unit) => ({ id, unit, config, includes, instructions, search, header: false }));
                }),
            );
            const named = Array.dedupe(batch.flatMap(({ options }) => options.__unparsed__)).map((path) => relative(root, resolve(cwd, path)));
            const under = (path: string) => (unit: string) => NxWorkspace.isContained(relative(path, unit));
            const [selected, uncovered] = Array.partition(named, (path) => {
                const found = shaders.filter(({ unit }) => under(path)(unit));
                const owner = found.length === 0 && hashFile(join(root, path)) !== null ? shaders.find(({ includes }) => includes.some((at) => under(at)(path))) : undefined;
                return Result.liftPredicate([...found, ...Array.fromNullishOr(owner).map((held) => ({ ...held, unit: path, header: true }))], Array.isReadonlyArrayNonEmpty, () => path);
            });
            yield* Effect.forEach(Array.take(uncovered, 1), (path) => Effect.fail(NxError.of({ _tag: 'Refused', detail: `no shader or header of ${batch.map(({ project }) => project.name).join(', ')} is at ${uncovered.join(', ')}` }, path)), { discard: true });
            const chosen = named.length === 0 ? shaders : Array.dedupeWith(selected.flat(), (one, other) => one.unit === other.unit);

            // --- [COMPILATION]

            const textures = Effect.fnUntraced(function* (config: string) {
                const module = join(folder, `${config}.pcm`);
                const dependencies = join(scratch, 'textures.d');
                const build = Effect.gen(function* () {
                    const started = yield* Clock.currentTimeMillis;
                    yield* fs.makeDirectory(dirname(module), { recursive: true });
                    yield* xcrun(['metal', '--config', config, '-fmodules-validate-input-files-content', '-MMD', '-MF', dependencies, '-Xclang', '-emit-module', '-Xclang', '-fmodule-name=textures', '-x', 'metal', '-c', TEXTURES, '-o', module]);
                    yield* record(config, machine, started, dependencies, { passed: true, findings: [] });
                });
                yield* Option.isSome(yield* recorded(config, machine)) && (yield* fs.exists(module)) ? Effect.void : build;
                return [config, ['-fmodules-validate-input-files-content', '-Xclang', `-fmodule-file=${module}`]] as const;
            });
            const refused = (unit: string) => Effect.catchTag('ExitError', (error) => Effect.succeed({ passed: false, findings: diagnosed(root, unit, error.stderr || `${error.message}\n`) }));
            const known = yield* Effect.forEach(chosen, (shader) => {
                const key = hashObject([identity, shader.config, shader.search, shader.instructions]);
                return Effect.map(shader.header ? Effect.succeed(Option.none<typeof Verdict.Type>()) : recorded(shader.unit, key), (verdict) => ({ ...shader, key, verdict }));
            });
            const [stale, current] = Array.partition(known, ({ verdict, ...shader }) => Option.match(verdict, { onNone: () => Result.succeed(shader), onSome: (held) => Result.fail({ ...shader, verdict: held }) }));
            const modules = new Map(yield* Effect.forEach(Array.dedupe(stale.map(Struct.get('config'))), textures));
            const inspected = (unit: string, instructions: number, { recursive, excess }: ReturnType<typeof Air.inspect>): readonly (typeof Finding.Type)[] => {
                const at = ({ path = unit, line = '1' }: { readonly path?: string | undefined; readonly line?: string | undefined }) => `${relative(root, resolve(root, path))}:${line}:1: error:`;
                return [
                    ...recursive.map((place) => ({ key: `${at(place)} recursion`, text: `${at(place)} recursion survives compilation of ${unit} and can exceed maxCallStackDepth. Return a scalar or vector from the fold or move the final transformation into its terminal branch.\n`, weight: 0 })),
                    ...excess.map((held) => ({
                        key: `${at(held)} instructions`,
                        text: `${at(held)} one thread can run ${held.instructions.toLocaleString('en-US')} instructions in ${held.rounds.toLocaleString('en-US')} rounds here, compiled in ${unit}, and one display refresh fits ${instructions.toLocaleString('en-US')}. End the count at a constant with an integer min, or split the work over dispatches.\n`,
                        weight: held.instructions,
                    })),
                ];
            };
            const compiled = yield* Effect.forEach(
                stale,
                Effect.fnUntraced(function* (shader, index) {
                    const { unit, config, search, instructions, header } = shader;
                    const started = yield* Clock.currentTimeMillis;
                    const dependencies = join(scratch, `${index}.d`);
                    const source = header ? { words: ['-'], options: { stdin: Stream.encodeText(Stream.make(`#include "${join(root, unit)}"\n`)) } } : { words: [unit], options: {} };
                    const verdict = yield* xcrun(['metal', '--config', config, ...(modules.get(config) ?? []), ...search, '-MMD', '-MF', dependencies, '-S', '-emit-llvm', '-fno-finite-loops', '-gline-tables-only', '-x', 'metal', '-o', '-', ...source.words], source.options).pipe(
                        Effect.flatMap((air) =>
                            Effect.map(xcrun(['metal-opt', ...Air.counting], { stdin: Stream.encodeText(Stream.make(Air.native(air.stdout))) }), (counted) => {
                                const found = inspected(unit, instructions, Air.inspect(counted.stdout, counted.stderr, instructions));
                                return { passed: found.length === 0, findings: [...diagnosed(root, unit, air.stderr), ...found] };
                            }),
                        ),
                        refused(unit),
                    );
                    return { ...shader, started, dependencies, verdict };
                }),
                each,
            );

            // --- [ANALYSIS]

            const analyzed = yield* Effect.forEach(
                compiled,
                Effect.fnUntraced(function* (shader) {
                    const { unit, key, config, search, started, dependencies, header, verdict } = shader;
                    const found = yield* verdict.passed && !header
                        ? xcrun(['metal', '--config', config, ...search, '-x', 'metal', '--analyze', unit]).pipe(
                              Effect.map(({ stderr: printed }) => ({ passed: true, findings: diagnosed(root, unit, printed) })),
                              refused(unit),
                          )
                        : Effect.succeed({ passed: true, findings: [] });
                    yield* header ? Effect.void : record(unit, key, started, dependencies, { passed: verdict.passed && found.passed, findings: [...verdict.findings, ...found.findings] });
                    return { ...shader, verdict: found };
                }),
                each,
            );
            const findings = [...reports([...current, ...compiled]), ...reports(analyzed)];
            return batch.map(({ id }) => {
                const own = <A extends { readonly id: string }>(held: readonly A[]) => held.filter((shader) => shader.id === id);
                const failed = new Set(own([...current, ...compiled, ...analyzed]).flatMap(({ unit, verdict }) => (verdict.passed ? [] : [unit]))).size;
                const [fresh, kept] = [own(compiled).length, own(current).length];
                const terminalOutput = `${own(findings).map(Struct.get('text')).join('')}${fresh + kept} of ${own(shaders).length} shaders covered: ${fresh} checked, ${kept} unchanged, ${failed} refused\n`;
                return { task: id, result: { success: failed === 0, terminalOutput } };
            });
        }).pipe(Effect.scoped, Effect.map(Stream.fromIterable), Stream.unwrap),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyze };
