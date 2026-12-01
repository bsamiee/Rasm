import { join } from 'node:path';
import { globAsync, readJson, type Tree, updateJson } from '@nx/devkit';
import type { SyncGeneratorResult } from '@nx/devkit/internal';
import { NxError, run } from '@rasm/nx/runtime';
import { Array, Cache, Effect, Equal, Option, Predicate, Record, Schema, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { Declared, MANIFEST, Tests } from '#/swift-package';

// --- [TYPES] ---------------------------------------------------------------------------

interface Package {
    readonly folder: string;
    readonly container: string;
    readonly group: Array.NonEmptyReadonlyArray<{ readonly entry: Xml.Element; readonly name: string }>;
    readonly declaring: Declared['targets'];
}

interface Listed {
    readonly entry: unknown;
    readonly target: Option.Option<{ readonly folder: string; readonly name: string }>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCHEMES = '**/*.{xcodeproj,xcworkspace}/xcshareddata/xcschemes/*.xcscheme';
const ENTRIES = ['BuildAction', 'BuildActionEntries'] as const;
const REFERENCE = 'BuildableReference';
const PLANS = ['TestAction', 'TestPlans', 'TestPlanReference'] as const;
const BREAK: Xml.Text = { _tag: 'Text', text: '\n' };

// --- [MODELS] --------------------------------------------------------------------------

const Located = Schema.TemplateLiteralParser(['container:', Schema.String]).annotate({ description: 'A container: reference of a scheme or test plan, the path after it relative to the folder holding the scheme container' });
const Buildable = Schema.Struct({ BlueprintIdentifier: Schema.String, ReferencedContainer: Schema.String });
const Planned = Schema.Struct({ reference: Schema.String });
const Primary = Schema.Struct({ default: Schema.Literal('YES') }).annotate({ description: 'The attributes of the TestPlanReference xcodebuild test runs with no -testPlan' });
const Plan = Schema.Struct({ testTargets: Schema.Array(Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) });
const Tested = Schema.Struct({ target: Schema.Struct({ containerPath: Schema.String, name: Schema.String }) });
const Module = Schema.Literals(['regular', 'executable']).annotate({ description: 'The dump-package types of the targets a package builds as modules of its own, macro and plugin targets building as host tools of the modules using them' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const select = (element: Xml.Element, name: string) => element.children.filter((child): child is Xml.Element => !Predicate.isString(child) && child.name === name);

const descend = (element: Xml.Element, path: readonly string[]) => path.reduce<readonly Xml.Element[]>((held, name) => held.flatMap((parent) => select(parent, name)), [element]);

const update = (element: Xml.Element, [name, ...rest]: readonly string[], change: (held: Xml.Element) => Xml.Element): Xml.Element =>
    name === undefined ? change(element) : { ...element, children: element.children.map((child) => (Predicate.isString(child) || child.name !== name ? child : update(child, rest, change))) };

const locate = (base: string, reference: string) => Option.map(Schema.decodeUnknownOption(Located)(reference), ([, path]) => join(base, path));

const resolveEntry = (base: string) => (entry: Xml.Element) =>
    Array.head(select(entry, REFERENCE)).pipe(
        Option.flatMap(({ attributes }) => Schema.decodeUnknownOption(Buildable)(attributes)),
        Option.flatMap(({ BlueprintIdentifier: name, ReferencedContainer: container }) => Option.map(locate(base, container), (folder) => ({ entry, name, container, folder }))),
    );

const resolveTarget =
    (base: string) =>
    (entry: unknown): Listed => ({
        entry,
        target: Option.flatMap(Schema.decodeUnknownOption(Tested)(entry), ({ target: { containerPath, name } }) => Option.map(locate(base, containerPath), (folder) => ({ folder, name }))),
    });

const owns =
    (folder: string, name: string) =>
    ({ target }: Listed) =>
        Option.exists(target, (held) => held.folder === folder && held.name === name);

const isForeign =
    (packages: readonly Package[]) =>
    ({ target }: Listed) =>
        !Option.exists(target, (held) => packages.some(({ folder }) => folder === held.folder));

const buildEntries = ({ group, declaring }: Package) =>
    declaring
        .filter(({ type }) => Schema.is(Module)(type))
        .map(({ name }) =>
            Array.findFirst(group, (member) => member.name === name).pipe(
                Option.match({
                    onNone: () => update(Array.headNonEmpty(group).entry, [REFERENCE], (reference) => ({ ...reference, attributes: { ...reference.attributes, BlueprintIdentifier: name, BuildableName: name, BlueprintName: name } })),
                    onSome: Struct.get('entry'),
                }),
            ),
        );

const testEntries =
    (held: readonly Listed[], claimed: readonly Listed[]) =>
    ({ folder, container, declaring }: Package) =>
        declaring.filter(({ type, name }) => Schema.is(Tests)(type) && !claimed.some(owns(folder, name))).map(({ name }) => Array.findFirst(held, owns(folder, name)).pipe(Option.match({ onNone: () => ({ target: { containerPath: container, identifier: name, name } }), onSome: Struct.get('entry') })));

const respace = (listed: readonly Xml.Element[]) => (held: Xml.Element) => {
    const lead = Option.filter(Array.head(held.children), Predicate.isString);
    const trail = Option.filter(Array.last(held.children), Predicate.isString);
    return { ...held, children: [...Option.toArray(lead), ...Option.match(lead, { onNone: () => listed, onSome: (space) => Array.intersperse(listed, space) }), ...Option.toArray(trail)] };
};

const readTargets = (workspaceRoot: string) => (folder: string) => Effect.map(Declared.read(workspaceRoot, folder), Struct.get('targets'));

const readPlan = Effect.fnUntraced(function* (tree: Tree, base: string, file: string) {
    const { testTargets } = yield* Effect.try({ try: (): unknown => readJson(tree, file), catch: NxError.of({ _tag: 'Failed', step: 'read' }, file) }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Plan)));
    return testTargets.map(resolveTarget(base));
});

const writePlan = Effect.fnUntraced(function* (tree: Tree, base: string, file: string, packages: readonly Package[], claimed: readonly Listed[]) {
    const held = yield* readPlan(tree, base, file);
    const next = [...packages.flatMap(testEntries(held, claimed)), ...held.filter(isForeign(packages)).map(Struct.get('entry'))];
    return yield* Effect.when(
        Effect.sync(() => {
            updateJson(tree, file, (raw: object) => ({ ...raw, testTargets: next }));
            return file;
        }),
        Effect.succeed(!Equal.equals(next, held.map(Struct.get('entry')))),
    );
});

const sync = Effect.fnUntraced(function* (tree: Tree, targets: ReturnType<typeof readTargets>, file: string) {
    const events = yield* Effect.flatMap(Effect.fromNullishOr(tree.read(file, 'utf-8')), (text) => Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.runCollect));
    const root = yield* Stream.fromIterable(events).pipe(Stream.pipeThroughChannel(Xml.elements(['*'])), Stream.runHead, Effect.flatMap(Effect.fromOption));
    const base = join(file, '..', '..', '..', '..');
    const entries = descend(root, [...ENTRIES, 'BuildActionEntry']);
    const members = Option.all(entries.map(resolveEntry(base))).pipe(
        Option.filter((held) => held.every(({ folder }) => tree.exists(join(folder, MANIFEST)))),
        Option.getOrElse(Array.empty),
    );
    const packages = yield* Effect.forEach(Record.values(Array.groupBy(members, Struct.get('folder'))), (group) => Effect.map(targets(Array.headNonEmpty(group).folder), (declaring): Package => ({ ...Struct.pick(Array.headNonEmpty(group), ['folder', 'container']), group, declaring })));
    const listed = packages.flatMap(buildEntries);
    const testPlans = Array.match(packages, { onEmpty: Array.empty, onNonEmpty: () => descend(root, PLANS) });
    const plans = Array.getSomes(
        testPlans.map(({ attributes }) =>
            Schema.decodeUnknownOption(Planned)(attributes).pipe(
                Option.flatMap(({ reference }) => locate(base, reference)),
                Option.map((plan) => ({ plan, primary: Schema.is(Primary)(attributes) })),
            ),
        ),
    );
    const claimed = (yield* Effect.forEach(
        plans.filter(({ primary }) => !primary),
        ({ plan }) => readPlan(tree, base, plan),
    )).flat();
    const schemed = yield* Stream.fromIterable([...events.filter(Predicate.isTagged('Declaration')).flatMap((declaration) => [declaration, BREAK]), ...Xml.toEvents(update(root, ENTRIES, respace(listed))), BREAK]).pipe(
        Stream.pipeThroughChannel(Xml.encodeString()),
        Stream.mkString,
        Effect.flatMap((text) =>
            Effect.sync(() => {
                tree.write(file, text);
                return file;
            }),
        ),
        Effect.when(Effect.succeed(Array.isReadonlyArrayNonEmpty(packages) && !Equal.equals(listed, entries))),
    );
    const planned = yield* Effect.forEach(plans.filter(Struct.get('primary')), ({ plan }) => writePlan(tree, base, plan, packages, claimed));
    return [...Option.toArray(schemed), ...Array.getSomes(planned)];
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const generate = Effect.fnUntraced(function* (tree: Tree) {
    const [files, cache] = yield* Effect.all([Effect.promise(() => globAsync(tree, [SCHEMES])), Cache.make({ capacity: Number.POSITIVE_INFINITY, lookup: readTargets(tree.root) })]);
    const written = yield* Effect.forEach(files.toSorted(), (file) => sync(tree, (folder) => Cache.get(cache, folder), file));
    return { outOfSyncMessage: 'Shared schemes building SwiftPM package targets alone, or their default test plans, list other targets than swift package dump-package declares', outOfSyncDetails: written.flat() } satisfies SyncGeneratorResult;
}, run);

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
