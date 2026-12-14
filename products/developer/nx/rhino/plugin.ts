import { join, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cache, Duration, Effect, Match, Option, Predicate, Record, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Xml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECTS: readonly string[] = ['.csproj', '.fsproj', '.vbproj'];
const YAK_EXTENSIONS: ReadonlySet<string> = new Set(['.rhp', '.gha']);
const PLATFORMS: Record.ReadonlyRecord<string, NodeJS.Platform> = { windows: 'win32', macos: 'darwin', maccatalyst: 'darwin', ios: 'darwin', tvos: 'darwin', linux: 'linux' };
const YAK_PLATFORMS: Record.ReadonlyRecord<string, 'mac' | 'win'> = { darwin: 'mac', win32: 'win' };
const DEFAULT_PLATFORMS: readonly string[] = ['Linux', 'Windows', 'macOS'];
const RHINO_PLATFORMS: readonly string[] = ['Windows', 'macOS'];

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        outputPath: Plugin.outputPath,
        ...Struct.Record(['source', 'yakSource'], Schema.optionalKey(Schema.NonEmptyString)),
        yakCredential: Schema.NonEmptyString.check(Schema.isPattern(/^[A-Za-z_]\w*$/u)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('YAK_TOKEN'))),
    }),
) {}

type ProjectState = {
    readonly targetExt?: string;
    readonly publishable?: boolean;
    readonly version?: string;
    readonly rhinoHost?: boolean;
    readonly importsRhinoHost: boolean;
    readonly isTestProject: boolean;
    readonly hasBenchmarkDotNet: boolean;
    readonly testHost?: string;
    readonly benchHost?: string;
    readonly supportedEdits: readonly { readonly op: 'include' | 'remove'; readonly values: readonly string[] }[];
};

const EMPTY_STATE: ProjectState = { importsRhinoHost: false, isTestProject: false, hasBenchmarkDotNet: false, supportedEdits: [] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const splitValues = (raw: string | undefined): readonly string[] => (raw ?? '').split(';').map(String.trim).filter(String.isNonEmpty);
const elementChildren = (element: Xml.Element): readonly Xml.Element[] => element.children.filter((child): child is Xml.Element => !Predicate.isString(child));

const foldXml = (state: ProjectState, roots: readonly Xml.Element[], isLeaf: boolean): ProjectState => {
    const groups = roots.flatMap(elementChildren);
    const properties = groups.filter(({ localName }) => localName === 'PropertyGroup').flatMap(elementChildren);
    const items = groups.filter(({ localName }) => localName === 'ItemGroup').flatMap(elementChildren);
    const imports = groups.filter(({ localName }) => localName === 'Import');
    const prop = (name: string) =>
        Array.findLast(properties, ({ localName }) => localName === name).pipe(
            Option.map((element) => element.children.filter(Predicate.isString).join('').trim()),
            Option.filter(String.isNonEmpty),
            Option.getOrUndefined,
        );
    const targetExt = prop('TargetExt')?.toLowerCase() ?? state.targetExt;
    const publishable = UndefinedOr.match(prop('IsPublishable'), { onUndefined: () => state.publishable, onDefined: (v) => v.toLowerCase() === 'true' });
    const rhinoHost = UndefinedOr.match(prop('RhinoHost'), { onUndefined: () => state.rhinoHost, onDefined: (v) => v.toLowerCase() === 'true' });
    const importsRhinoHost = state.importsRhinoHost || imports.some(({ attributes }) => /(?:^|[/\\])RhinoHost\.(?:props|targets)$/iu.test(attributes['Project'] ?? ''));
    const isTestProject = state.isTestProject || prop('IsTestProject')?.toLowerCase() === 'true' || prop('IsTestingPlatformApplication')?.toLowerCase() === 'true';
    const hasBenchmarkDotNet = state.hasBenchmarkDotNet || items.some(({ localName, attributes }) => localName === 'PackageReference' && (attributes['Include'] ?? '').toLowerCase() === 'benchmarkdotnet');
    const supportedEdits = items
        .filter(({ localName }) => localName === 'SupportedPlatform')
        .flatMap(({ attributes }) => [...(attributes['Remove'] === undefined ? [] : [{ op: 'remove' as const, values: splitValues(attributes['Remove']) }]), ...(attributes['Include'] === undefined ? [] : [{ op: 'include' as const, values: splitValues(attributes['Include']) }])]);
    const version = (isLeaf ? prop('Version') : undefined) ?? state.version;
    const testHost = prop('TestHost') ?? state.testHost;
    const benchHost = prop('BenchHost') ?? state.benchHost;
    return {
        ...(targetExt !== undefined && { targetExt }),
        ...(publishable !== undefined && { publishable }),
        ...(version !== undefined && { version }),
        ...(rhinoHost !== undefined && { rhinoHost }),
        importsRhinoHost,
        isTestProject,
        hasBenchmarkDotNet,
        ...(testHost !== undefined && { testHost }),
        ...(benchHost !== undefined && { benchHost }),
        supportedEdits: [...state.supportedEdits, ...supportedEdits],
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/*{${PROJECTS.join(',')}}`,
    options: Options,
    technology: 'rhino',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { options, workspaceRoot } = context;
        const xmlCache = yield* Cache.make({
            capacity: 256,
            timeToLive: Duration.infinity,
            lookup: (rel: string) =>
                NxWorkspace.read(join(workspaceRoot, rel)).pipe(
                    Effect.flatMap(
                        Option.match({
                            onNone: () => Effect.succeed(Array.empty<Xml.Element>()),
                            onSome: (text) =>
                                Stream.make(text).pipe(
                                    Stream.pipeThroughChannel(Xml.decodeString({ namespaces: 'strict' })),
                                    Stream.pipeThroughChannel(Xml.elements(['*'])),
                                    Stream.runCollect,
                                    Effect.orElseSucceed(() => Array.empty<Xml.Element>()),
                                ),
                        }),
                    ),
                ),
        });
        const buildName = context.targetName('build');
        const packName = context.targetName('pack');
        const entries = yield* Effect.forEach(
            missed,
            Effect.fnUntraced(function* (file) {
                const root = posix.dirname(file);
                const propsPaths = NxWorkspace.ancestorsOrSelf(root)
                    .toReversed()
                    .map((at) => posix.join(at, 'Directory.Build.props'));
                const [propDocs, leafDoc] = yield* Effect.all([Effect.forEach(propsPaths, (rel) => Cache.get(xmlCache, rel), { concurrency: 'unbounded' }), Cache.get(xmlCache, file)], { concurrency: 'unbounded' });
                const state = foldXml(
                    Array.reduce(propDocs, EMPTY_STATE, (held, doc) => foldXml(held, doc, false)),
                    leafDoc,
                    true,
                );
                const { version } = state;
                const sources = Array.dedupe([escapeGlob(file), ...propsPaths.map(escapeGlob)]);
                const isYak = state.targetExt !== undefined && YAK_EXTENSIONS.has(state.targetExt) && state.publishable !== false;
                const stem = posix.parse(file).name;
                const isRhinoTest = state.testHost?.toLowerCase() === 'rhino' || (state.importsRhinoHost && (state.isTestProject || stem.endsWith('.Tests')));
                const isRhinoBench = state.benchHost?.toLowerCase() === 'rhino' || (state.importsRhinoHost && (state.hasBenchmarkDotNet || stem.endsWith('.Benchmarks')));
                const name = context.readProjectName(root, stem);
                const rawPlatforms = Array.reduce(state.supportedEdits, state.rhinoHost === true ? RHINO_PLATFORMS : DEFAULT_PLATFORMS, (current, edit) =>
                    Match.value(edit).pipe(
                        Match.when({ op: 'include' }, ({ values }) => Array.dedupe([...current, ...values])),
                        Match.when({ op: 'remove', values: (values) => values.some((value) => value.includes('@(SupportedPlatform)')) }, () => Array.empty<string>()),
                        Match.orElse(({ values }) => current.filter((item) => !values.some((value) => value.toLowerCase() === item.toLowerCase()))),
                    ),
                );
                const platforms = Option.all(rawPlatforms.map((identifier) => Record.get(PLATFORMS, identifier.toLowerCase()))).pipe(Option.map(Array.dedupe), Option.filter(Array.isReadonlyArrayNonEmpty<NodeJS.Platform>));
                const released = isYak && version !== undefined;
                const outputPath = context.resolveOutput(options.outputPath, root, name).replaceAll('{version}', version ?? '');
                const yakPlatform = platforms.pipe(
                    Option.map(Array.flatMapNullishOr((os) => YAK_PLATFORMS[os])),
                    Option.filter(Predicate.isTupleOf(1)),
                    Option.map(Array.headNonEmpty),
                    Option.getOrElse(() => 'any' as const),
                );
                const resolvedSource = UndefinedOr.map(options.source, (template) => context.resolveOutput(template, root, name));
                const pushCommand =
                    options.yakCredential === 'YAK_TOKEN'
                        ? (['yak', 'push', '{args.file}', ...(options.yakSource === undefined ? [] : ['--source', options.yakSource])] as const)
                        : `YAK_TOKEN="$${options.yakCredential}" yak push {args.file}${options.yakSource === undefined ? '' : ` --source ${quoteShellArg(options.yakSource)}`}`;
                return [
                    file,
                    !isYak && !isRhinoTest && !isRhinoBench
                        ? { sources }
                        : {
                              projects: {
                                  [root]: {
                                      name,
                                      metadata: {
                                          technologies: isYak ? ['rhino', 'yak'] : ['rhino'],
                                          ...((isRhinoTest || isRhinoBench) && { host: 'rhino' }),
                                      },
                                      ...(released && {
                                          release: {
                                              version: {
                                                  versionActionsOptions: {
                                                      manifests: [posix.basename(file)],
                                                      ...(options.yakSource !== undefined && { source: options.yakSource }),
                                                  },
                                              },
                                          },
                                      }),
                                      targets: [
                                          ...(isYak
                                              ? [
                                                    {
                                                        verb: 'pack',
                                                        technology: 'yak',
                                                        release: released,
                                                        target: {
                                                            executor: context.executor('pack'),
                                                            cache: true,
                                                            dependsOn: [buildName],
                                                            inputs: ['default', { dependentTasksOutputFiles: '**/*', transitive: true }, context.platformInput, { runtime: 'yak version' }],
                                                            options: {
                                                                ...(resolvedSource !== undefined && { source: resolvedSource }),
                                                                outputPath,
                                                                platform: yakPlatform,
                                                                outputs: [posix.join(escapeGlob(outputPath), '*.yak')],
                                                            },
                                                            metadata: { description: `Packs ${name} into a Rhino Yak archive` },
                                                        },
                                                    },
                                                    {
                                                        verb: 'install',
                                                        technology: 'yak',
                                                        target: {
                                                            executor: context.executor('install'),
                                                            options: { name },
                                                            dependsOn: [packName],
                                                            inputs: [{ dependentTasksOutputFiles: '**/[!.]*.yak' }],
                                                            parallelism: false,
                                                            metadata: { description: `Installs ${name} into Rhino through yak install` },
                                                        },
                                                    },
                                                    ...(released
                                                        ? [
                                                              context.publish({
                                                                  technology: 'yak',
                                                                  dependsOn: [packName],
                                                                  files: ['**/[!.]*.yak'],
                                                                  options: { commands: [pushCommand], credentials: [options.yakCredential] },
                                                                  description: `Publishes ${name} .yak archives to the Rhino Yak server`,
                                                              }),
                                                          ]
                                                        : []),
                                                ]
                                              : []),
                                          ...(isRhinoTest
                                              ? [
                                                    {
                                                        verb: 'test-host',
                                                        merge: true,
                                                        technology: 'rhino',
                                                        target: {
                                                            cache: false,
                                                            parallelism: false,
                                                            metadata: { description: `Runs Rhino host tests of ${name}` },
                                                        },
                                                    },
                                                ]
                                              : []),
                                          ...(isRhinoBench
                                              ? [
                                                    {
                                                        verb: 'bench',
                                                        merge: true,
                                                        technology: 'rhino',
                                                        target: {
                                                            parallelism: false,
                                                            options: { benchHost: 'rhino' },
                                                            metadata: { description: `Runs Rhino host benchmarks of ${name}` },
                                                        },
                                                    },
                                                ]
                                              : []),
                                      ],
                                  },
                              },
                              sources,
                          },
                ] as const;
            }),
            { concurrency: 'unbounded' },
        );
        const table = Record.fromEntries(entries);
        return (file: string) => table[file];
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
