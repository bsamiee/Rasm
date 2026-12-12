import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { joinPathFragments } from '@nx/devkit';
import { Array, Effect, Filter, Predicate, Result, Schema, Stream, Struct } from 'effect';
import { Toml, Xml } from 'effect/encoding';
import { createAncestorAwareIgnoreChecker, createIgnoreChainResolver } from 'nx/src/utils/ignore';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MSBUILD = /\.(?:[a-z]*proj|props|targets)$/u;
const BENCHMARK_TOML = new Map([
    ['Cargo.toml', 'lib'],
    ['pyproject.toml', 'build-system'],
]);
const CMAKE = /(?:^CMakeLists\.txt$|\.cmake$)/u;
const CMAKE_NON_COMMAND = /#?\[(?<equals>=*)\[[\s\S]*?\]\k<equals>\]|"(?:\\[\s\S]|[^"\\])*"|#[^\r\n]*/gu;
const CMAKE_LIBRARY = /^\s*add_library\s*\(/imu;
const BENCHMARK_FILE = /(?:\.bench\..+$|^bench_.*\.py$)/u;
const BENCHMARK_PACKAGE = /(?:^|;)\s*BenchmarkDotNet(?:\.[^;\s]+)?\s*(?:;|$)/iu;
const TRIVIAL_CONDITIONS = new Set(['', 'true']);

// --- [MODELS] --------------------------------------------------------------------------

const hasModuleRoot = Schema.is(Schema.Struct({ tool: Schema.Struct({ uv: Schema.Struct({ 'build-backend': Schema.Struct({ 'module-root': Schema.Literal('') }) }) }) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const containsElement = (element: Xml.Element, matches: (element: Xml.Element, ancestors: readonly Xml.Element[]) => boolean, ancestors: readonly Xml.Element[] = []): boolean =>
    matches(element, ancestors) || element.children.some((child) => !Predicate.isString(child) && containsElement(child, matches, [...ancestors, element]));

const tomlViolations = (file: string, text: string, checks: readonly { readonly valid: Predicate.Predicate<Record<string, unknown>>; readonly message: string }[]): ConformanceViolation[] =>
    Toml.parse(text).pipe(
        Result.match({
            onFailure: (cause) => [{ file, message: `does not parse as TOML, ${cause.message}` }],
            onSuccess: (manifest) => checks.filter(({ valid }) => !valid(manifest)).map(({ message }) => ({ file, message })),
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule<{
    readonly support: { readonly folder: string; readonly roots: readonly string[] };
    readonly benchmarks: { readonly folder: string; readonly roots: readonly string[] };
    readonly suites: readonly string[];
    readonly python: { readonly folder: string; readonly namespace: string };
}>({
    name: 'tests-layout',
    category: 'consistency',
    description: 'Enforces test support and benchmark roots, benchmark isolation, and Python namespace packaging.',
    implementation: ({ tree, ruleOptions: { support, benchmarks, suites, python } }) =>
        Effect.gen(function* () {
            const ignored = createAncestorAwareIgnoreChecker(createIgnoreChainResolver((file) => tree.read(file, 'utf-8'), ['.gitignore'], true));
            const children = (folder: string) =>
                tree.children(folder).flatMap((name) => {
                    const file = joinPathFragments(folder, name);
                    const directory = !tree.isFile(file);
                    return (directory ? ignored.isIgnoredDirectory(file) : ignored.isIgnoredFile(file)) ? [] : [{ name, file, directory }];
                });
            const walk = (folder: string): readonly ReturnType<typeof children>[number][] => children(folder).flatMap((entry) => [entry, ...(entry.directory ? walk(entry.file) : [])]);
            const [benchmarkDirectories, benchmarkFiles] = Array.partition(walk(benchmarks.folder), Filter.fromPredicate(Struct.get('directory')));
            const tests = suites.flatMap(walk).filter(({ directory }) => !directory);
            const [pythonDirectories, pythonFiles] = Array.partition(walk(python.folder), Filter.fromPredicate(Struct.get('directory')));
            const namespaceInit = new RegExp(`^${RegExp.escape(python.folder)}/[^/]+/${RegExp.escape(python.namespace)}/__init__\\.py$`, 'u');
            const hasNamespace = Schema.is(Schema.Struct({ project: Schema.Struct({ 'import-namespaces': Schema.Tuple([Schema.Literal(python.namespace)]) }) }));
            const xml = yield* Effect.forEach(
                [
                    {
                        entries: benchmarkFiles,
                        matches: (element: Xml.Element, ancestors: readonly Xml.Element[]) =>
                            element.localName === 'OutputType' && element.children.filter(Predicate.isString).join('').trim().toLowerCase() === 'library' && [...ancestors, element].every((node) => TRIVIAL_CONDITIONS.has((node.attributes['Condition'] ?? '').trim().toLowerCase())),
                        message: 'benchmark manifests must not declare OutputType Library',
                    },
                    {
                        entries: tests,
                        matches: (element: Xml.Element) => element.localName === 'PackageReference' && [element.attributes['Include'], element.attributes['Update']].some((name) => name !== undefined && BENCHMARK_PACKAGE.test(name)),
                        message: `BenchmarkDotNet package references belong under ${benchmarks.folder} or ${support.folder}`,
                    },
                ].flatMap(({ entries, matches, message }) => entries.filter(({ name }) => MSBUILD.test(name)).map(({ file }) => ({ file, matches, message }))),
                ({ file, matches, message }) =>
                    Stream.make(tree.read(file, 'utf-8') ?? '').pipe(
                        Stream.pipeThroughChannel(Xml.decodeString({ namespaces: 'strict' })),
                        Stream.pipeThroughChannel(Xml.elements(['*'])),
                        Stream.runCollect,
                        Effect.match({
                            onFailure: (cause) => [{ file, message: `does not parse as MSBuild XML, ${cause.message}` }],
                            onSuccess: (elements) => (elements.some((element) => containsElement(element, matches)) ? [{ file, message }] : []),
                        }),
                    ),
            );
            const violations: ConformanceViolation[] = [
                ...[support, benchmarks].flatMap(({ folder, roots }) =>
                    children(folder)
                        .filter(({ name, directory }) => !directory || !roots.includes(name))
                        .map(({ file }) => ({ file, message: `${folder} must contain only ${roots.join(', ')}` })),
                ),
                ...benchmarkDirectories.filter(({ name }) => /^(?:support|harness)$/iu.test(name)).map(({ file }) => ({ file, message: `benchmark support and harness folders belong under ${support.folder}` })),
                ...benchmarkFiles.filter(({ file, name }) => CMAKE.test(name) && CMAKE_LIBRARY.test((tree.read(file, 'utf-8') ?? '').replaceAll(CMAKE_NON_COMMAND, ' '))).map(({ file }) => ({ file, message: 'benchmark manifests must not call add_library' })),
                ...benchmarkFiles.flatMap(({ file, name }) => Array.fromNullishOr(BENCHMARK_TOML.get(name)).flatMap((section) => tomlViolations(file, tree.read(file, 'utf-8') ?? '', [{ valid: (manifest) => !(section in manifest), message: `benchmark manifests must not declare [${section}]` }]))),
                ...Array.flatten(xml),
                ...tests.filter(({ name }) => BENCHMARK_FILE.test(name)).map(({ file }) => ({ file, message: `benchmark files belong under ${benchmarks.folder}` })),
                ...pythonDirectories.filter(({ name }) => name.startsWith(`${python.namespace}_`)).map(({ file }) => ({ file, message: `Python support packages must use the ${python.namespace} namespace instead of flat ${python.namespace}_* folders` })),
                ...pythonFiles.filter(({ file }) => namespaceInit.test(file)).map(({ file }) => ({ file, message: `Python support ${python.namespace} namespaces must be implicit (PEP 420)` })),
                ...pythonFiles
                    .filter(({ name }) => name === 'pyproject.toml')
                    .flatMap(({ file }) =>
                        tomlViolations(file, tree.read(file, 'utf-8') ?? '', [
                            { valid: hasNamespace, message: `Python support manifests must declare project.import-namespaces = ["${python.namespace}"]` },
                            { valid: hasModuleRoot, message: 'Python support manifests must declare tool.uv.build-backend.module-root = ""' },
                        ]),
                    ),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
