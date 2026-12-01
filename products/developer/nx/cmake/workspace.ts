import { type } from 'node:os';
import { basename, delimiter, isAbsolute, join, posix, win32 } from 'node:path';
import process from 'node:process';
import { normalizePath } from '@nx/devkit';
import { above, below, inside } from '@rasm/nx/inference';
import { Array, Boolean, Cause, Combiner, Effect, Equal, FileSystem, Function, Graph, Match, Option, Predicate, Record, Result, Schema, SchemaTransformation, SemVer, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Tree = Effect.Success<ReturnType<typeof readTree>>;
type Workflow = Tree['workflows'][number];
type Condition = (typeof comparisons)[number]['Type'] | { readonly type: 'anyOf'; readonly conditions: readonly Condition[] } | { readonly type: 'allOf'; readonly conditions: readonly Condition[] } | { readonly type: 'not'; readonly condition: Condition };

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'CMakeLists.txt';
const PRESETS = 'CMakePresets.json';
const REGISTRY = { manifest: 'vcpkg.json', configuration: 'vcpkg-configuration.json' } as const;
const REGISTRIES = new Set<string>(Record.values(REGISTRY));
const VENDOR = 'rasm.dev/nx-cmake';
const DEFINING = new Set(['add_library', 'add_executable', 'add_custom_target']);
const RECORDING = new Map([
    ['function', 'endfunction'],
    ['macro', 'endmacro'],
]);
const ENDING = new Set(RECORDING.values());
const INHERITED = Record.makeReducerUnion<string, string | null>(Combiner.first());
const ON = new Set(['1', 'Y', 'ON', 'YES', 'TRUE']);
const TIDY = /^CMAKE_(?:C|CXX|OBJC|OBJCXX)_CLANG_TIDY$/u;
const DISABLING = /^CMAKE_DISABLE_FIND_PACKAGE_(?<name>.+)$/u;
const WORKING = '$env{PWD}';
const MACRO = /\$(?<space>env|penv)?\{(?<name>\w+)\}/gu;
const REFERENCE = /\$(?:ENV|CACHE)?\{/u;
const ENVIRONMENT = /\$ENV\{(?<name>\w+)\}/gu;
const HASHED = 'VCPKG_HASH_ADDITIONAL_FILES';
const TOKEN = /#\[(?<comment>=*)\[[\s\S]*?\]\k<comment>\]|#[^\n]*|\[(?<bracket>=*)\[[\s\S]*?\]\k<bracket>\]|"(?<quoted>(?:\\[\s\S]|[^"\\])*)"|(?<head>[A-Za-z_]\w*)[ \t]*\(|[^\s()#"]+|[()]/gu;
const SPENCER = /\\(?<escaped>[\s\S])|\[(?<members>\^?[\]-]?[^\]]*)\]|[{}\]]/gu;
const HOST = { hostSystemName: process.platform === 'win32' ? 'Windows' : type(), pathListSep: delimiter };
const SYSTEMS = {
    darwin: { hostSystemName: 'Darwin', pathListSep: posix.delimiter },
    linux: { hostSystemName: 'Linux', pathListSep: posix.delimiter },
    win32: { hostSystemName: 'Windows', pathListSep: win32.delimiter },
} satisfies Partial<Record<NodeJS.Platform, typeof HOST>>;

// --- [MODELS] --------------------------------------------------------------------------

const Text = Schema.Union([Schema.String, Schema.Boolean.pipe(Schema.decodeTo(Schema.String, SchemaTransformation.transform({ decode: (on): string => (on ? 'TRUE' : 'FALSE'), encode: (text) => text === 'TRUE' })))]);
const Cached = Schema.Union([Text, Schema.Struct({ value: Text }).pipe(Schema.decodeTo(Schema.String, SchemaTransformation.transform({ decode: ({ value }) => value, encode: (value) => ({ value }) })))]);
const equality = { lhs: Schema.String, rhs: Schema.String };
const membership = { string: Schema.String, list: Schema.Array(Schema.String) };
const search = { string: Schema.String, regex: Schema.String };
const aggregate = { conditions: Schema.Array(Schema.suspend((): Schema.Codec<Condition> => Condition)) };
const comparisons = [
    Schema.Boolean,
    Schema.Struct({ type: Schema.Literal('const'), value: Schema.Boolean }),
    Schema.Struct({ type: Schema.Literal('equals'), ...equality }),
    Schema.Struct({ type: Schema.Literal('notEquals'), ...equality }),
    Schema.Struct({ type: Schema.Literal('inList'), ...membership }),
    Schema.Struct({ type: Schema.Literal('notInList'), ...membership }),
    Schema.Struct({ type: Schema.Literal('matches'), ...search }),
    Schema.Struct({ type: Schema.Literal('notMatches'), ...search }),
] as const;
const Condition: Schema.Codec<Condition> = Schema.Union([...comparisons, Schema.Struct({ type: Schema.Literal('anyOf'), ...aggregate }), Schema.Struct({ type: Schema.Literal('allOf'), ...aggregate }), Schema.Struct({ type: Schema.Literal('not'), condition: Schema.suspend((): Schema.Codec<Condition> => Condition) })]);
class Presets extends Schema.Struct({
    vendor: Schema.optionalKey(Schema.Struct({ [VENDOR]: Schema.optionalKey(Schema.Struct({ inputs: Schema.Record(Schema.String, Schema.Array(Schema.String)) })) })),
    configurePresets: Schema.Array(
        Schema.Struct({
            name: Schema.String,
            inherits: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])),
            condition: Condition.pipe(Schema.NullOr, Schema.optionalKey),
            generator: Schema.optionalKey(Schema.String),
            binaryDir: Schema.optionalKey(Schema.String),
            toolchainFile: Schema.optionalKey(Schema.String),
            cacheVariables: Schema.optionalKey(Schema.Record(Schema.String, Schema.NullOr(Cached))),
            environment: Schema.optionalKey(Schema.Record(Schema.String, Schema.NullOr(Schema.String))),
        }),
    ).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    packagePresets: Schema.Array(Schema.Struct({ name: Schema.String, configurePreset: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    workflowPresets: Schema.Array(Schema.Struct({ name: Schema.String, steps: Schema.Array(Schema.Struct({ type: Schema.String, name: Schema.String })) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
}).pipe(Schema.fromJsonString, Schema.Opaque<Presets>()) {}
const overlaid = { 'overlay-triplets': Schema.String.pipe(Schema.Array, Schema.optionalKey) };
const Registry = Schema.Struct({ ...overlaid, 'vcpkg-configuration': Schema.Struct(overlaid).pipe(Schema.optionalKey) }).pipe(Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const parse = (text: string) => {
    const [, tokens] = Array.mapAccum(
        text.matchAll(TOKEN).filter(([token]) => !token.startsWith('#')),
        { depth: 0, call: -1 },
        ({ depth, call }, { 0: token, index, groups = {} }) => {
            const opened = depth === 0 && groups['head'] !== undefined;
            const next = { depth: Math.max(0, depth + Number(token.endsWith('(')) - Number(token === ')')), call: opened ? call + 1 : call };
            const value = groups['head'] ?? groups['quoted'] ?? token;
            const start = index + (groups['quoted'] === undefined ? 0 : 1);
            return [next, { call: next.call, name: opened ? Option.some(value.toLowerCase()) : Option.none(), argument: depth > 0 && token !== '(' && token !== ')' ? Option.some({ value, start, end: start + value.length }) : Option.none() }] as const;
        },
    );
    const argued = Map.groupBy(
        tokens.flatMap(({ call, argument }) => Option.toArray(argument).map((held) => ({ call, ...held }))),
        ({ call }) => call,
    );
    const [, calls] = Array.mapAccum(
        tokens.flatMap(({ call, name }) => Option.toArray(name).map((named) => ({ name: named, args: argued.get(call) ?? [] }))),
        Array.empty<string>(),
        (open, call) => {
            const recording = RECORDING.has(call.name) ? Array.take(call.args, 1).map(({ value }) => value.toLowerCase()) : [];
            return [Array.appendAll(ENDING.has(call.name) ? Array.dropRight(open, 1) : open, recording), { ...call, within: Array.last(open) }] as const;
        },
    );
    return calls;
};

const findVersion = (text: string, at: string) =>
    Array.findFirst(parse(text), ({ name }) => name === 'project').pipe(
        Option.flatMap(({ args }) => Array.findFirst(args, ({ value }, index) => (value === 'VERSION' ? Array.get(args, index + 1) : Option.none()))),
        Effect.fromOption,
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${at} states no VERSION in a project() call, which nx release reads and writes`)),
    );

const writeVersion = Effect.fnUntraced(function* (text: string, version: string, at: string) {
    yield* Effect.fromResult(SemVer.parse(version)).pipe(
        Effect.filterOrFail((parsed) => !(SemVer.isPrerelease(parsed) || SemVer.hasBuild(parsed))),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${at} takes a major.minor.patch version alone in project(VERSION), which ${version} is not`)),
    );
    const { start, end } = yield* findVersion(text, at);
    return `${text.slice(0, start)}${version}${text.slice(end)}`;
});

const expand = (named: Readonly<Record<string, string>>, environment: Readonly<Record<string, string>>) => (text: string) =>
    text.replaceAll(MACRO, (macro, space: string | undefined, name: string): string =>
        Match.value(space).pipe(
            Match.when(Match.undefined, () => named[name] ?? macro),
            Match.when('env', () => Option.match(Record.get(environment, name), { onNone: () => macro, onSome: expand(named, Record.remove(environment, name)) })),
            Match.orElse(() => `$env{${name}}`),
        ),
    );

const compile = Option.liftThrowable(
    (pattern: string) =>
        new RegExp(
            pattern.replaceAll(SPENCER, (held: string, escaped: string | undefined, members: string | undefined) => (members === undefined ? RegExp.escape(escaped ?? held) : `[${members.replaceAll(/[\\\]]/gu, String.raw`\$&`)}]`)),
            'su',
        ),
);

const shortCircuit = (stop: boolean, results: IteratorObject<Result.Result<boolean, string>>) => results.find((result) => Result.isFailure(result) || result.success === stop) ?? Result.succeed(!stop);

const evaluate = (macros: (text: string) => string) => {
    const expandOrFail = (text: string) =>
        Result.liftPredicate(
            macros(text),
            (held) => held.search(MACRO) === -1,
            () => text,
        );
    const decide = (condition: Condition): Result.Result<boolean, string> =>
        Match.value(condition).pipe(
            Match.when(Match.boolean, (value) => Result.succeed(value)),
            Match.discriminatorsExhaustive('type')({
                const: ({ value }) => Result.succeed(value),
                equals: ({ lhs, rhs }) => Result.map(Result.all([expandOrFail(lhs), expandOrFail(rhs)]), ([left, right]) => left === right),
                notEquals: ({ lhs, rhs }) => Result.map(decide({ type: 'equals', lhs, rhs }), Boolean.not),
                inList: ({ string, list }) =>
                    Result.flatMap(expandOrFail(string), (wanted) =>
                        shortCircuit(
                            true,
                            list.values().map((item) => Result.map(expandOrFail(item), Equal.equals(wanted))),
                        ),
                    ),
                notInList: ({ string, list }) => Result.map(decide({ type: 'inList', string, list }), Boolean.not),
                matches: ({ string, regex }) =>
                    Result.flatMap(Result.all([expandOrFail(string), expandOrFail(regex)]), ([searched, pattern]) =>
                        compile(pattern).pipe(
                            Result.fromOption(() => pattern),
                            Result.map((compiled) => compiled.test(searched)),
                        ),
                    ),
                notMatches: ({ string, regex }) => Result.map(decide({ type: 'matches', string, regex }), Boolean.not),
                anyOf: ({ conditions }) => shortCircuit(true, conditions.values().map(decide)),
                allOf: ({ conditions }) => shortCircuit(false, conditions.values().map(decide)),
                not: ({ condition: inverted }) => Result.map(decide(inverted), Boolean.not),
            }),
        );
    return decide;
};

const step = (steps: Presets['workflowPresets'][number]['steps'], kind: string) => steps.find((each) => each.type === kind)?.name;

const isRooted = (at: string) => isAbsolute(at) || at.search(MACRO) === 0;

const isContained = (at: string) => at.search(MACRO) === -1 && !isAbsolute(at) && inside('.')(at);

const graph = <N>(nodes: readonly N[], key: (node: N) => string, successors: (node: N) => readonly string[]) => {
    const indexes = new Map(nodes.map((node, index) => [key(node), index] as const));
    return Graph.fromSnapshot({
        type: 'directed',
        nodes: nodes.map((data, index) => ({ index, data })),
        edges: nodes.flatMap((node, source) => successors(node).flatMap((at) => Array.fromNullishOr(indexes.get(at)).map((target) => ({ source, target })))).map((edge, index) => ({ ...edge, index, data: undefined })),
    });
};

const readHashed = ({ name, args }: ReturnType<typeof parse>[number]) =>
    Match.value({ name, first: args[0]?.value, second: args[1]?.value }).pipe(
        Match.when({ name: 'set', first: HASHED }, () => args.slice(1)),
        Match.when({ name: 'list', first: 'APPEND', second: HASHED }, () => args.slice(2)),
        Match.orElse(() => []),
    );

const readScript = (file: string) => {
    const expandHere = expand({ CMAKE_CURRENT_LIST_DIR: posix.dirname(file) }, {});
    const resolve = ({ value }: { readonly value: string }) => {
        const at = expandHere(value).replaceAll(ENVIRONMENT, '$$env{$<name>}');
        return REFERENCE.test(at) ? [] : [isRooted(at) ? at : posix.normalize(at)];
    };
    return (text: string) => {
        const commands = parse(text);
        return {
            file,
            calls: commands,
            includes: commands
                .filter(({ name }) => name === 'include')
                .flatMap(({ args }) => Array.take(args, 1))
                .flatMap(resolve),
            hashed: commands.flatMap(readHashed).flatMap(resolve),
        };
    };
};

const followIncludes = (scripts: readonly ReturnType<ReturnType<typeof readScript>>[]) => {
    const indexes = new Map(scripts.map(({ file }, at) => [file, at] as const));
    const including = graph(
        scripts,
        ({ file }) => file,
        ({ includes }) => includes,
    );
    return (files: readonly string[]) => {
        const reached = including.pipe(Graph.dfs({ start: files.flatMap((at) => Array.fromNullishOr(indexes.get(at))) }), Graph.values, Array.fromIterable);
        return Array.dedupe(reached.flatMap(({ file, hashed }) => [file, ...hashed]));
    };
};

const resolveOverlays =
    (file: string) =>
    ({ 'overlay-triplets': stated = [], 'vcpkg-configuration': embedded }: typeof Registry.Type) => ({
        folder: posix.dirname(file),
        folders: [...stated, ...(embedded?.['overlay-triplets'] ?? [])].map((at) => (isRooted(at) ? at : posix.normalize(posix.join(posix.dirname(file), at)))),
    });

const findTriplet = (searched: readonly string[], matched: ReadonlySet<string>) => (triplet: string) => Array.findFirst(searched, (folder) => Option.liftPredicate(posix.join(folder, `${triplet}.cmake`), (at) => matched.has(at)));

const readTree = Effect.fnUntraced(function* (workspaceRoot: string, presets: string, matched: ReadonlySet<string>) {
    const fs = yield* FileSystem.FileSystem;
    const root = posix.dirname(presets);
    const source = join(workspaceRoot, root);
    const { vendor, configurePresets, packagePresets: packages, workflowPresets } = yield* Effect.flatMap(fs.readFileString(join(workspaceRoot, presets)), Schema.decodeEffect(Presets));
    const defineMacros = (at: string, system: typeof HOST = HOST) => ({ sourceDir: at, sourceParentDir: `${at}/..`, sourceDirName: basename(source), fileDir: at, dollar: '$', ...system });
    const locateWith = (macros: (at: string) => (text: string) => string) => (stated: string) => {
        const at = macros('.')(stated);
        return isRooted(at) ? at : posix.join(root, normalizePath(at));
    };
    const vendored = Record.map(vendor?.[VENDOR]?.inputs ?? {}, (stated) => stated.map(locateWith((at) => expand(defineMacros(at), {}))));
    const byName = new Map(configurePresets.map((preset) => [preset.name, preset] as const));
    const orphaned = Array.findFirst(configurePresets, ({ name, inherits = [] }) =>
        Option.map(
            Array.findFirst(Array.ensure(inherits), (parent) => !byName.has(parent)),
            (parent) => ({ name, parent }),
        ),
    );
    yield* Option.match(orphaned, { onNone: () => Effect.void, onSome: ({ name, parent }) => new Cause.UnknownError(parent, `${presets} lists configure preset ${name} inheriting ${parent}, a preset it does not define, which cmake refuses`) });
    const inheriting = graph(
        configurePresets,
        ({ name }) => name,
        ({ inherits = [] }) => Array.ensure(inherits),
    );
    yield* Effect.when(new Cause.UnknownError(inheriting, `${presets} lists configure presets inheriting each other in a cycle, which cmake refuses`), Effect.succeed(!Graph.isAcyclic(inheriting)));
    const chains = new Map(configurePresets.map(({ name }, at) => [name, inheriting.pipe(Graph.dfs({ start: [at] }), Graph.values, Array.fromIterable)] as const));
    const conditionOf = (name: string): Option.Option<Condition> => Option.flatMap(Option.fromUndefinedOr(byName.get(name)), ({ condition, inherits = [] }) => (condition === undefined ? Array.findFirst(Array.ensure(inherits), conditionOf) : Option.fromNullOr(condition)));
    const trees = Array.filter(matched, (file) => posix.basename(file) === PRESETS && file !== presets && inside(root)(file) && matched.has(posix.join(posix.dirname(file), MANIFEST))).map(posix.dirname);
    const inputs = Array.filter(matched, (file) => inside(root)(file) && !trees.some((nested) => inside(nested)(file)));
    const overlays = Map.groupBy(
        yield* Effect.forEach(
            inputs.filter((file) => REGISTRIES.has(posix.basename(file))),
            (file) => fs.readFileString(join(workspaceRoot, file)).pipe(Effect.flatMap(Schema.decodeEffect(Registry)), Effect.mapBoth({ onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not read as vcpkg manifest or configuration`), onSuccess: resolveOverlays(file) })),
            { concurrency: 'unbounded' },
        ),
        ({ folder }) => folder,
    );
    const scripts = yield* Effect.forEach(
        inputs.filter((file) => posix.extname(file) === '.cmake'),
        (file) => Effect.map(fs.readFileString(join(workspaceRoot, file)), readScript(file)),
        { concurrency: 'unbounded' },
    );
    const follow = followIncludes(scripts);
    const workflows = yield* Effect.filterMapEffect(
        workflowPresets,
        Effect.fnUntraced(function* ({ name, steps }) {
            const { name: configure } = yield* Effect.mapError(Effect.fromOption(Option.filter(Array.head(steps), (first) => first.type === 'configure')), () => new Cause.UnknownError(steps, `${presets} lists workflow preset ${name} opening with no configure step, which cmake refuses`));
            const chain = yield* Effect.mapError(Effect.fromNullishOr(chains.get(configure)), () => new Cause.UnknownError(configure, `${presets} lists workflow preset ${name} configuring through ${configure}, a configure preset it does not define, which cmake refuses`));
            const environment = Record.filter(INHERITED.combineAll(chain.map((preset) => preset.environment ?? {})), Predicate.isString);
            const variables = INHERITED.combineAll(chain.map(({ cacheVariables = {} }) => cacheVariables));
            const macros = (at: string, system: typeof HOST = HOST) => expand({ ...defineMacros(at, system), presetName: configure, configurePresetName: configure, ...Record.getSomes({ generator: Array.findFirst(chain, (preset) => Option.fromUndefinedOr(preset.generator)) }) }, environment);
            const locate = locateWith(macros);
            const tree = locate(
                Option.getOrElse(
                    Array.findFirst(chain, ({ binaryDir }) => Option.fromUndefinedOr(binaryDir)),
                    () => '.',
                ),
            );
            const toolchain = Option.map(Option.firstSomeOf([Option.fromNullishOr(variables['VCPKG_CHAINLOAD_TOOLCHAIN_FILE']), Array.findFirst(chain, ({ toolchainFile }) => Option.fromUndefinedOr(toolchainFile)), Option.fromNullishOr(variables['CMAKE_TOOLCHAIN_FILE'])]), locate);
            const searched = [
                ...Array.fromNullishOr(variables['VCPKG_OVERLAY_TRIPLETS'])
                    .flatMap((list) => list.split(';'))
                    .map(locate),
                ...(overlays.get(Option.getOrElse(Option.map(Option.fromNullishOr(variables['VCPKG_MANIFEST_DIR']), locate), () => root)) ?? []).flatMap(Struct.get('folders')),
            ];
            const triplets = Array.getSomes(Array.dedupe([variables['VCPKG_TARGET_TRIPLET'], variables['VCPKG_HOST_TRIPLET']].flatMap(Array.fromNullishOr)).map(findTriplet(searched, matched)));
            const platforms = yield* Effect.mapError(
                Effect.fromResult(Result.all(Record.map(SYSTEMS, (system) => evaluate(macros(source, system))(Option.getOrElse(conditionOf(configure), Function.constTrue))))),
                (undecided) => new Cause.UnknownError(undecided, `${presets} conditions configure preset ${configure} on ${undecided}, which this plugin cannot evaluate alike on every machine of a platform`),
            );
            return Array.match(Record.keys(Record.filter(platforms, Function.identity)), {
                onEmpty: () => Result.failVoid,
                onNonEmpty: (holding) =>
                    Result.succeed({
                        name,
                        configure,
                        build: step(steps, 'build'),
                        test: step(steps, 'test'),
                        after: Option.getOrUndefined(Array.findFirst(steps, (each, at) => (each.type === 'test' ? Option.fromUndefinedOr(step(steps.slice(at + 1), 'build')) : Option.none()))),
                        tree,
                        toolchain: Option.getOrUndefined(toolchain),
                        reads: follow([...Option.toArray(toolchain), ...triplets]),
                        tidy: Record.collect(
                            Record.filterMap(variables, (stated, variable) => (TIDY.test(variable) && stated !== null && stated !== '' ? Result.succeed(stated) : Result.failVoid)),
                            (variable, launcher) => ({ variable, launcher: macros(WORKING)(launcher) }),
                        ),
                        disabled: new Set(Record.toEntries(variables).flatMap(([variable, stated]) => (stated !== null && ON.has(stated.toUpperCase()) ? Array.fromNullishOr(DISABLING.exec(variable)?.groups?.['name']) : []))),
                        confined: holding.length < Record.size(SYSTEMS) ? holding : [],
                    }),
            });
        }),
    );
    const parsed = yield* Effect.forEach(
        inputs.filter((file) => posix.basename(file) === MANIFEST),
        (file) => Effect.map(fs.readFileString(join(workspaceRoot, file)), (text) => ({ file, folder: posix.dirname(file), calls: parse(text) })),
        { concurrency: 'unbounded' },
    );
    const invoked = parsed.flatMap(({ file, folder, calls }) => calls.map((call) => ({ file, folder, ...call })));
    const declared = Array.dedupeWith(
        invoked.flatMap(({ name, folder, args }) => (name === 'project' ? Array.take(args, 1).map(({ value }) => ({ name: value, folder, args })) : [])),
        (one, other) => one.folder === other.folder,
    );
    const placed = declared.filter(({ folder }) => folder === root || !declared.some((outer) => outer.folder !== root && below(outer.folder)(folder)));
    const folders = new Set(placed.map(({ folder }) => folder));
    const owner = (folder: string) =>
        Option.getOrElse(
            Array.findFirst(above(folder), (at) => folders.has(at)),
            () => root,
        );
    const defined = Record.fromEntries(invoked.filter(({ name }) => DEFINING.has(name)).flatMap(({ folder, args }) => Option.toArray(Option.filter(Array.head(args), ({ value }) => !REFERENCE.test(value))).map(({ value }) => [value, owner(folder)] as const)));
    const attributed = invoked.map((call) => ({
        ...call,
        from: Option.getOrElse(
            Option.flatMap(Array.head(call.args), ({ value }) => Record.get(defined, value)),
            () => owner(call.folder),
        ),
    }));
    const linked = Map.groupBy(
        attributed.flatMap(({ file, args, from }) =>
            Array.drop(args, 1)
                .flatMap(({ value }) => Option.toArray(Option.filter(Record.get(defined, value), Predicate.not(Equal.equals(from)))))
                .map((to) => ({ from, root: to, file })),
        ),
        ({ from }) => from,
    );
    const read = Map.groupBy(
        attributed
            .flatMap(({ file, folder, args, from }) => {
                const expandHere = expand({ CMAKE_SOURCE_DIR: root, CMAKE_CURRENT_SOURCE_DIR: folder, CMAKE_CURRENT_LIST_DIR: folder, PROJECT_SOURCE_DIR: owner(folder) }, {});
                return args.map(({ value }) => ({ from, file, value, at: expandHere(value) }));
            })
            .filter(({ value, at }) => at !== value && at.search(MACRO) === -1)
            .map(({ from, file, at }) => ({ from, root: owner(posix.normalize(at)), file }))
            .filter(({ from, root: to }) => to !== from && to !== root),
        ({ from }) => from,
    );
    const required = Map.groupBy(
        invoked.filter(({ name, args }) => name === 'find_package' && args.some(({ value }) => value === 'REQUIRED')).flatMap(({ folder, args }) => Array.take(args, 1).map(({ value }) => ({ folder: owner(folder), value }))),
        ({ folder }) => folder,
    );
    const recorded = Map.groupBy(
        [...scripts, ...parsed].flatMap(Struct.get('calls')).flatMap(({ name, within }) => Option.toArray(within).map((command) => ({ command, name }))),
        Struct.get('command'),
    );
    const calling = graph(Array.dedupe(['add_test', ...recorded.keys()]), Function.identity, (command) => (recorded.get(command) ?? []).map(Struct.get('name')));
    const registering = new Set(calling.pipe(Graph.dfs({ start: [0], direction: 'incoming' }), Graph.values));
    const registered = new Set(invoked.filter(({ name, within }) => Option.isNone(within) && registering.has(name)).map(({ folder }) => owner(folder)));
    const registries = Map.groupBy(
        inputs.filter((file) => posix.basename(file) === REGISTRY.manifest).map((manifest) => ({ folder: posix.dirname(manifest), inputs: [manifest, posix.join(posix.dirname(manifest), REGISTRY.configuration)].filter((at) => matched.has(at)) })),
        ({ folder }) => owner(folder),
    );
    const linking = graph(
        placed,
        ({ folder }) => folder,
        ({ folder }) => (linked.get(folder) ?? []).map(({ root: to }) => to),
    );
    const members = placed.map(({ name, folder, args }, index) => {
        const requires = new Set(
            linking
                .pipe(Graph.dfs({ start: [index] }), Graph.values, Array.fromIterable)
                .flatMap((reached) => required.get(reached.folder) ?? [])
                .map(({ value }) => value),
        );
        return {
            name,
            root: folder,
            build: posix.relative(root, folder),
            compiled: folder !== root && !args.some(({ value }) => value === 'NONE'),
            packaged: args.some(({ value }) => value === 'VERSION'),
            tested: registered.has(folder),
            links: Array.dedupe([...(linked.get(folder) ?? []), ...(read.get(folder) ?? [])].map(({ root: to, file }) => ({ root: to, file }))),
            requires,
            inputs: Array.dedupe(requires.values().flatMap((held) => vendored[held] ?? [])),
            registries: registries.get(folder) ?? [],
        };
    });
    return { root, workflows, packages, members, inputs };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { findVersion, isContained, isRooted, MACRO, MANIFEST, PRESETS, readTree, REGISTRY, type Tree, WORKING, type Workflow, writeVersion };
