import { basename, extname, relative, resolve } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { Includes } from '@rasm/compilation/includes';
import { MetalCompiler } from '@rasm/compilation/metal/compiler';
import { CMakeTree } from '@rasm/nx-cpp/cmake-tree';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { ExecutorCommand } from '@rasm/nx/executor-command';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Cache, Effect, Function, Option, Order, Record, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Air } from '#/executors/analyze/air';

// --- [VALUES] --------------------------------------------------------------------------

const DRIVER = fileURLToPath(import.meta.resolve('@rasm/compilation/metal/compile'));

const PREAMBLE = /^(?:In (?:file included|module '[^\n']+' imported) from [^\n]*|\d+ (?:error|warning)s? (?:and \d+ errors? )?generated\.)\n?/gmv;
const LOCATED = /^[^\s:][^\n:]*(?=:\d+:\d+: )/gmv;
const DIAGNOSTIC = /^(?=(?:[^\n\r:\u{2028}\u{2029}]+:(?:\d+:\d+:)? )*(?:fatal )?(?:error|warning): )/mv;

// --- [TYPES] ---------------------------------------------------------------------------

const Findings = Schema.Array(Schema.Struct({ key: Schema.String, text: Schema.String, headroom: Schema.Finite }));

const Group = Schema.Struct({
    units: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Workspace-relative .metal translation units to compile and analyze' }),
    includes: executor.withDefault(Schema.Array(Schema.String), [], 'Workspace-relative include search directories passed as -I'),
    pkgConfig: executor.withDefault(Schema.Array(Schema.NonEmptyString), [], 'pkg-config modules supplying system header and framework search paths'),
    options: executor.withDefault(Schema.Array(Schema.NonEmptyString), [], 'Metal compiler options supplied by the owning target'),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCommands = Schema.decodeEffect(Includes.Database);
const decodeFindings = Schema.decodeEffect(Schema.fromJsonString(Findings));
const encodeFindings = Schema.encodeEffect(Schema.fromJsonString(Findings));
const readers = Schema.decodeUnknownOption(Schema.Struct({ groups: Schema.Array(Group), __overrides_unparsed__: Schema.Array(Schema.String) }));

const diagnosed = (root: string, unit: string, ended: { readonly text: string; readonly failed: boolean }): typeof Findings.Type =>
    Array.match(
        ended.text
            .replaceAll(PREAMBLE, '')
            .replaceAll(LOCATED, (path) => relative(root, resolve(root, path)))
            .split(DIAGNOSTIC)
            .filter(String.isNonEmpty),
        { onEmpty: () => (ended.failed ? [`${unit}:1:1: error: compiler failed without a diagnostic\n`] : []), onNonEmpty: (blocks) => blocks },
    ).map((text) => ({ key: text, text, headroom: 1 }));

const gathered = (shaders: readonly { readonly unit: string; readonly findings: typeof Findings.Type }[]) =>
    Record.values(
        Array.groupBy(
            shaders.flatMap(({ unit, findings }) => findings.map((finding) => ({ unit, ...finding }))),
            Struct.get('key'),
        ),
    )
        .map((held) => ({ ...Array.min(held, Order.mapInput(Order.Number, Struct.get('headroom'))), stopped: new Set(held.map(Struct.get('unit'))).size }))
        .toSorted(Order.mapInput(Order.flip(Order.Number), Struct.get('stopped')))
        .map(({ text, unit, stopped }) => `${text}stops ${stopped > 1 ? `${stopped} files` : unit}\n`);

const analysis = Effect.fnUntraced(function* (root: string) {
    const { xcrun, sidecar, compile, analyze } = yield* MetalCompiler(root);
    const inspection = hashObject([import.meta.url, import.meta.resolve('#/executors/analyze/air')].map((url) => hashFile(fileURLToPath(url))));
    const inspected = Effect.fnUntraced(function* (unit: string, at: string) {
        const air = yield* xcrun(['metal-opt', '-S', at, '-o', '-']);
        const stack = air.hasExitCode(0) ? yield* xcrun(['metal-opt', ...Air.passes], { stdin: Stream.encodeText(Stream.make(Air.layout(air.stdout))) }) : air;
        const failed = !stack.hasExitCode(0);
        const { recursive, oversized } = failed ? { recursive: [], oversized: [] } : Air.inspect(air.stdout, stack.stderr);
        const place = ({ path = unit, line = '1' }: { readonly path?: string | undefined; readonly line?: string | undefined }) => `${relative(root, resolve(root, path))}:${line}:1: error:`;
        const refused = [
            ...recursive.map((held) => ({ key: `${place(held)} recursion`, text: `${place(held)} recursion survives compilation and can exceed maxCallStackDepth. Return a scalar or vector from the fold or move the final transformation into its terminal branch.\n`, headroom: 0 })),
            ...oversized.map((held) => {
                const heading = place(held);
                const directions = [
                    { bytes: held.parameters, verb: 'passes', remedy: 'pass large inputs by `const thread T&` or `thread T&`' },
                    { bytes: held.returned, verb: 'returns', remedy: 'write large results through `thread T&`' },
                ].filter(({ bytes }) => bytes > Air.valueLimit);
                const values = directions.map(({ bytes, verb }) => `${verb} ${bytes} bytes`).join(' and ');
                return {
                    key: `${heading} by-value`,
                    text: `${heading} out-of-line call ${values} by value, above the ${Air.valueLimit}-byte project limit based on AIR layout estimates. To reduce the payload, ${directions.map(Struct.get('remedy')).join(' and ')}, or inline the helper.\n`,
                    headroom: Air.valueLimit / Math.max(held.parameters, held.returned),
                };
            }),
        ];
        return { text: yield* encodeFindings(failed ? diagnosed(root, unit, { text: stack.stderr, failed }) : refused), failed };
    });
    return Effect.fnUntraced(function* <S extends { readonly unit: string; readonly words: readonly string[]; readonly textures: string | undefined }>(shader: S) {
        const { unit, words, textures } = shader;
        const compiled = yield* compile(unit, words, textures);
        const read = Effect.gen(function* () {
            const [inspectedAir, analyzed] = yield* Effect.all([sidecar(compiled.at, inspection, inspected(unit, compiled.at)), analyze(unit, words)]);
            return [...(yield* decodeFindings(inspectedAir.text)), ...diagnosed(root, unit, analyzed)];
        });
        const findings = compiled.failed ? [] : yield* read;
        return { ...shader, reused: compiled.reused, findings: [...diagnosed(root, unit, compiled), ...findings] };
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const analyzeExecutor = executor.batch(
    Schema.Struct({
        config: Schema.NonEmptyString.annotate({ description: 'Metal compiler and static analyzer configuration file relative to the workspace root' }),
        textures: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Workspace-relative folder of the module map and header precompiled once for every shader' }),
        groups: Schema.Array(Group).annotate({ description: 'Shader translation unit groups analyzed with their include paths' }),
        cmake: Schema.optionalKey(Schema.Struct({ tree: Schema.String, preset: Schema.NonEmptyString, units: Schema.Array(Schema.String) })).annotate({ description: 'CMake tree and preset supplying commands for selected shaders' }),
    }).annotate({ description: 'Compiles shaders, inspects LLVM AIR, and runs Metal static analysis. Paths select shaders below them and shaders that include a file there. An explicitly named header is also analyzed in each selected reader context' }),
    (batch, { root, projectGraph, requested, parallel }) =>
        Effect.gen(function* () {
            const each = { concurrency: parallel };

            // --- [SELECTION]

            const parser = yield* Effect.cached(ExecutorCommand.parse);
            const reached = new Includes({ root });
            const located = (path: string) => reached.resolve(root, path);
            const absolute = (path: string) => reached.absolute(located(path));
            const packageOptions = Effect.fnUntraced(function* (name: string) {
                const { stdout } = yield* runProcess(['pkg-config', '--cflags', name], { cwd: root });
                const flags = String.hasNonWhitespace(stdout) ? yield* Effect.fromOption((yield* parser)(stdout), NxError.undecodable(name)) : [];
                const searches = Array.takeWhile(Includes.options(flags), ({ word }) => word !== '--').filter(({ search }) => search === '-I' || search === '-isystem' || search === '-F');
                return yield* Effect.forEach(searches, ({ word, search, path }) => (path === undefined || path === '' ? NxError.of({ _tag: 'Missing', expected: `an operand for ${word}` }, name) : Effect.succeed(`${search === '-I' ? '-isystem' : search}${absolute(path)}`)));
            });
            const packages = yield* Cache.make({ capacity: Infinity, lookup: packageOptions });
            const argumentsFor = Effect.fnUntraced(function* ({ includes, pkgConfig, options }: typeof Group.Type) {
                const flags = yield* Effect.forEach(pkgConfig, (name) => Cache.get(packages, name));
                return [...includes.map((folder) => `-I${absolute(folder)}`), ...Array.dedupe(flags.flat()), ...Includes.options(options, absolute).flatMap(Struct.get('args'))];
            });
            const deployment = Array.fromNullishOr(process.env['MACOSX_DEPLOYMENT_TARGET']).map((version) => `-mmacosx-version-min=${version}`);
            const native = Effect.fnUntraced(function* ({ tree, preset, units }: NonNullable<(typeof batch)[number]['options']['cmake']>) {
                const presets = yield* new CMakeTree({ workspaceRoot: root, tree }).presets;
                const selected = new Map(units.map((unit) => [reached.real(unit), unit]));
                const cwd = presets.binaryDir(preset);
                const { stdout } = yield* runProcess(['ninja', '-t', 'compdb', 'CUSTOM_COMMAND'], { cwd });
                const rows = (yield* decodeCommands(stdout)).flatMap((row) =>
                    Array.fromNullishOr(row.output)
                        .filter((output) => extname(output) === '.air')
                        .flatMap((output) => {
                            const directory = reached.resolve(cwd, row.directory);
                            const file = reached.real(reached.resolve(directory, row.file));
                            return Array.fromNullishOr(selected.get(file)).map((unit) => ({ row, directory, file, unit, output: reached.real(reached.resolve(directory, output)) }));
                        }),
                );
                const parse = rows.some(({ row }) => row.arguments === undefined && row.command !== undefined) ? yield* parser : undefined;
                return rows.flatMap(({ row, directory, file, unit, output }) => {
                    const matches = (path: string | undefined, expected: string) => path !== undefined && path !== '' && reached.real(reached.resolve(directory, path)) === expected;
                    const driver = ([program, script, toolchain, workspace, , source, target]: Array.NonEmptyReadonlyArray<string>) =>
                        basename(program) === 'metal' || (basename(program) === 'node' && matches(script, reached.real(DRIVER)) && toolchain !== '--link' && matches(workspace, reached.real(root)) && matches(source, file) && matches(target, output));
                    const command = row.arguments === undefined ? Option.flatMap(Option.fromUndefinedOr(row.command), (text) => parse?.(text, driver) ?? Option.none()) : Option.liftPredicate(row.arguments, driver);
                    const direct = (flags: readonly string[]) => {
                        const options = Includes.options(flags, (path) => reached.absolute(reached.resolve(directory, path)));
                        const valid = options.every(({ word, path }) => (word !== '-o' || matches(path, output)) && (word.startsWith('-') || extname(word) !== '.metal' || matches(word, file)));
                        return valid ? options.flatMap(({ word, args }) => (word === '-o' || word === '-c' || (!word.startsWith('-') && matches(word, file)) ? [] : args)) : [];
                    };
                    return Option.toArray(command).flatMap((args) => {
                        const words = basename(args[0]) === 'metal' ? direct(args.slice(1)) : Includes.options(args.slice(7), absolute).flatMap(Struct.get('args'));
                        return Includes.inputs(words).length > 0 ? [{ unit, words }] : [];
                    });
                });
            });
            const sources = yield* Effect.forEach(
                batch,
                Effect.fnUntraced(function* ({ id, options: { cmake, config, groups, textures, __unparsed__ } }) {
                    const commands = cmake === undefined ? [] : yield* native(cmake);
                    const compiled = new Set(commands.map(Struct.get('unit')));
                    const folder = UndefinedOr.map(textures, absolute);
                    const fallback = yield* Effect.forEach(
                        groups,
                        Effect.fnUntraced(function* (group) {
                            const remaining = group.units.filter((unit) => !compiled.has(unit));
                            const flags = remaining.length === 0 ? [] : yield* argumentsFor(group);
                            const words = ['--config', absolute(config), ...deployment, ...flags];
                            return remaining.map((unit) => ({ unit, words }));
                        }),
                    );
                    return { id, paths: __unparsed__.map(located), shaders: [...commands, ...fallback.flat()].map((shader) => ({ ...shader, textures: folder })) };
                }),
                each,
            );
            const dependencies = Function.memoize(({ unit, words }: { readonly unit: string; readonly words: readonly string[] }) => reached.dependencies(unit, words));
            const indexed = (shaders: (typeof sources)[number]['shaders']) => new Map(shaders.map((shader) => [hashObject(shader), shader] as const));
            const readersOf = (path: string) => {
                const physical = reached.real(path);
                const below = (file: string) => NxWorkspace.isContained(relative(path, file)) || NxWorkspace.isContained(relative(physical, reached.real(file)));
                return (shader: Parameters<typeof dependencies>[0]) => below(shader.unit) || dependencies(shader).files.some(below) || dependencies(shader).assets.some(below);
            };
            const tasks = sources.map(({ id, paths, shaders }) => {
                const all = indexed(shaders);
                const found = paths.map((path) => {
                    const chosen = all.values().filter(readersOf(path)).toArray();
                    const headers =
                        Includes.header(path) && reached.present(path)
                            ? chosen.flatMap((reader) => {
                                  const header = dependencies(reader).files.find((file) => reached.real(file) === reached.real(path));
                                  return header === undefined || header === reader.unit ? [] : [{ ...reader, unit: header }];
                              })
                            : [];
                    return { path, shaders: [...chosen, ...headers] };
                });
                return { id, total: all.size, found, units: paths.length === 0 ? all : indexed(found.flatMap(Struct.get('shaders'))) };
            });
            const found = tasks.flatMap(Struct.get('found'));
            const coveredPaths = new Set(found.filter(({ shaders }) => shaders.length > 0).map(Struct.get('path')));
            const uncovered = new Set(found.map(Struct.get('path'))).difference(coveredPaths);
            const owners = new Set(batch.map(({ project }) => project.name));
            const targets = new Set(batch.map(Struct.get('target')));
            const peers = (uncovered.size === 0 ? [] : Record.values(requested))
                .filter(({ target }) => !owners.has(target.project) && targets.has(target.target))
                .flatMap(({ target: { project, target, configuration }, overrides }) => {
                    const configured = projectGraph.nodes[project]?.data.targets?.[target];
                    return Option.toArray(readers({ ...configured?.options, ...configured?.configurations?.[configuration ?? ''], ...overrides }));
                })
                .flatMap(({ groups, __overrides_unparsed__ }) => __overrides_unparsed__.map((file) => ({ path: located(file), groups })));
            const byPath = Map.groupBy(peers, Struct.get('path'));
            const missing = yield* Effect.filter(uncovered, (path) => {
                const reads = readersOf(path);
                const groups = (byPath.get(path) ?? []).flatMap(Struct.get('groups'));
                return Effect.map(
                    Effect.findFirst(groups, (group) => Effect.map(argumentsFor(group), (words) => group.units.some((unit) => reads({ unit, words })))),
                    Option.isNone,
                );
            });
            yield* missing.length === 0 ? Effect.void : NxError.of({ _tag: 'Refused', detail: `no shader of ${[...owners].join(', ')} is there or includes a file there` }, missing.join(', '));

            // --- [ANALYSIS]

            const shaders = new Map(tasks.flatMap(({ units }) => [...units]));
            const analyzed = new Map(shaders.size === 0 ? [] : yield* Effect.flatMap(analysis(root), (check) => Effect.forEach(shaders, ([key, shader]) => Effect.map(check(shader), (report) => [key, report] as const), each)));
            return tasks.map(({ id, total, units }) => {
                const covered = units
                    .keys()
                    .flatMap((key) => Array.fromNullishOr(analyzed.get(key)))
                    .toArray();
                const headers = Array.countBy(covered, ({ unit }) => extname(unit) !== '.metal');
                const kept = Array.countBy(covered, Struct.get('reused'));
                const stopped = covered.filter(({ findings }) => findings.length > 0);
                return { task: id, result: { success: stopped.length === 0, terminalOutput: `${gathered(stopped).join('')}Shaders ${covered.length - headers}/${total}, header contexts ${headers}. Compiled ${covered.length - kept}, unchanged ${kept}, refused ${stopped.length}\n` } };
            });
        }).pipe(Effect.scoped, Effect.map(Stream.fromIterable), Stream.unwrap),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyzeExecutor };
