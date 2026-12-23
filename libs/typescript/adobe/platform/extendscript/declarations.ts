import { hash } from 'node:crypto';
import { ZipFile } from 'node:zlib';
import { Declaration } from '@rasm/object-model/declaration';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Filter, Function, flow, Option, Path, PlatformError, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const CORE = {
    image: 'https://raw.githubusercontent.com/Adobe-CEP/CEP-Resources/b748e7cc41f9e682da4cb4eb8b37b2eca2281486/ExtendScript-Toolkit/AdobeExtendScriptToolkit_4_LS22.dmg',
    members: { 'Assets2/xplat/CommonOMV/javascript.xml': 'fe1dbf4641b8caafe332915cdebf454e165c030d7529692629138a807596cab7', 'Assets2/xplat/CommonOMV/scriptui.xml': '468e4dbbf9a5ef84ea0695d607d8771ea3706a64f1d9d42b46f25102cd0f85ec' },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface NodeEncoded {
    readonly name: string;
    readonly attributes: typeof Attributes.Encoded;
    readonly children: readonly (string | NodeEncoded)[];
}

const Flag = Schema.Literals(['true', 'false'])
    .transform([true, false])
    .pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(false)));
const Attributes = Schema.Struct({
    name: Schema.optionalKey(Schema.String),
    type: Schema.optionalKey(Schema.Literals(['class', 'instance', 'constructor', 'event'])),
    enumeration: Flag,
    optional: Flag,
    rwaccess: Schema.Literals(['readonly', 'readwrite'])
        .transform([true, false])
        .pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(false))),
});
class Node extends Schema.Opaque<Node>()(Schema.Struct({ name: Schema.String, attributes: Attributes, children: Schema.Array(Schema.Union([Schema.String, Schema.suspend((): Schema.Codec<Node, NodeEncoded> => Node)])) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeDictionary = Schema.decodeUnknownEffect(Schema.Array(Node));

const elementsAt = (node: Node, ...path: readonly string[]) => path.reduce<IteratorObject<Node>>((nodes, name) => nodes.flatMap((current) => current.children.values().filter((child): child is Node => !Predicate.isString(child) && child.name === name)), [node].values());
const textOf = (node: Node): string => node.children.map((child) => (Predicate.isString(child) ? child : textOf(child))).join('');
const textAt = (node: Node, ...path: readonly string[]) =>
    Option.fromUndefinedOr(
        elementsAt(node, ...path)
            .map((child) => textOf(child).trim())
            .find(String.isNonEmpty),
    );
const decodeFinite = Schema.decodeOption(Schema.FiniteFromString);
const readTyped = (node: Node) => ({
    name: node.attributes.name ?? '',
    description: textAt(node, 'shortdesc'),
    type: Option.liftPredicate(
        Array.filterMap(
            elementsAt(node, 'datatype'),
            Filter.fromPredicateOption((datatype: Node) => Option.map(textAt(datatype, 'type'), (base) => (elementsAt(datatype, 'array').some(Function.constTrue) ? `${base}[]` : base))),
        ).join(' | '),
        String.isNonEmpty,
    ),
    minimum: Option.flatMap(textAt(node, 'datatype', 'min'), decodeFinite),
    maximum: Option.flatMap(textAt(node, 'datatype', 'max'), decodeFinite),
    optional: node.attributes.optional,
});
const readDeclarations = Effect.fn('readDeclarations')(function* (installed: string, folder: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const cores = yield* Effect.forEach(Record.keys(CORE.members), (member) => fs.readFileString(path.join(folder, path.basename(member))), { concurrency: 'unbounded' }).pipe(
        Effect.catchReason('PlatformError', 'NotFound', () =>
            Effect.gen(function* () {
                const { name } = path.parse(CORE.image);
                const mount = path.join(yield* fs.makeTempDirectoryScoped(), name);
                yield* Effect.acquireRelease(
                    Effect.catchTag(run(['diskutil', 'image', 'attach', '--nobrowse', '--mountPoint', mount, CORE.image]), 'ExitError', (cause) => PlatformError.systemError({ _tag: 'Unknown', module: 'diskutil', method: 'attach', pathOrDescriptor: CORE.image, description: cause.message, cause })),
                    () => Effect.orDie(run(['diskutil', 'eject', mount])),
                );
                const archivePath = path.join(mount, 'payloads', name, path.format({ name, ext: '.zip' }));
                const archive = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => ZipFile.open(archivePath), catch: (cause) => PlatformError.systemError({ _tag: 'Unknown', module: 'ZipFile', method: 'open', pathOrDescriptor: archivePath, cause }) }));
                yield* fs.makeDirectory(folder, { recursive: true });
                const staged = yield* fs.makeTempDirectoryScoped({ directory: folder });
                const decoder = new TextDecoder('utf-8', { fatal: true });
                const entries = yield* Effect.forEach(
                    Record.toEntries(CORE.members),
                    Effect.fnUntraced(function* ([member, sha256]) {
                        const source = path.join(archivePath, member);
                        const entry = yield* Effect.try({ try: () => archive.getSync(member), catch: (cause) => PlatformError.systemError({ _tag: 'NotFound', module: 'ZipFile', method: 'getSync', pathOrDescriptor: source, cause }) });
                        const bytes = yield* Effect.tryPromise({ try: () => entry.content(), catch: (cause) => PlatformError.systemError({ _tag: 'Unknown', module: 'ZipFile', method: 'content', pathOrDescriptor: source, cause }) });
                        const received = hash('sha256', bytes);
                        yield* received === sha256 ? Effect.void : PlatformError.systemError({ _tag: 'InvalidData', module: 'ZipFile', method: 'content', pathOrDescriptor: source, description: `${member} hashes to sha256 ${received} in place of ${sha256}` });
                        const text = yield* Effect.try({ try: () => decoder.decode(bytes), catch: (cause) => PlatformError.systemError({ _tag: 'InvalidData', module: 'TextDecoder', method: 'decode', pathOrDescriptor: source, cause }) });
                        const file = path.join(staged, path.basename(member));
                        yield* fs.writeFile(file, bytes);
                        return { file, target: path.join(folder, path.basename(member)), text };
                    }),
                );
                yield* Effect.forEach(entries, ({ file, target }) => fs.rename(file, target), { concurrency: 'unbounded', discard: true });
                return Array.map(entries, Struct.get('text'));
            }).pipe(Effect.scoped),
        ),
    );
    const dictionaries = yield* Effect.forEach(Array.append(cores, installed), (xml) => Stream.make(xml).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements(['dictionary', 'package', 'classdef'])), Stream.runCollect, Effect.flatMap(decodeDictionary)), {
        concurrency: 'unbounded',
    });
    const definitions = dictionaries.flatMap((nodes) => {
        const constructors = nodes
            .values()
            .flatMap((node) => elementsAt(node, 'elements'))
            .some((group) => group.attributes.type === 'constructor');
        return nodes.map((node) => ({ node, constructors }));
    });
    const [enumerations, classes] = Record.partition(
        Record.fromIterableWith(definitions, ({ node, constructors }) => {
            const name = node.attributes.name ?? '';
            const description = textAt(node, 'shortdesc');
            const groups = elementsAt(node, 'elements').toArray();
            return [
                name,
                node.attributes.enumeration
                    ? Declaration.cases.Enumeration.make({
                          name,
                          description,
                          members: elementsAt(node, 'elements', 'property')
                              .map((property) => ({ name: property.attributes.name ?? '', description: textAt(property, 'shortdesc'), value: textAt(property, 'datatype', 'value') }))
                              .toArray(),
                      })
                    : Declaration.cases.Class.make({
                          name,
                          description,
                          parents: Option.toArray(textAt(node, 'superclass')),
                          constructible: constructors ? groups.some((group) => group.attributes.type === 'constructor') : !groups.some((group) => group.attributes.type === 'instance'),
                          fields: groups
                              .values()
                              .flatMap((group) => elementsAt(group, 'property').map((property) => Declaration.Field.make({ ...readTyped(property), static: constructors && group.attributes.type === 'class', readonly: property.attributes.rwaccess })))
                              .toArray(),
                          methods: groups
                              .values()
                              .filter((group) => group.attributes.type !== 'constructor')
                              .flatMap((group) =>
                                  elementsAt(group, 'method').map((method) => Declaration.Method.make({ ...readTyped(method), static: constructors && group.attributes.type === 'class', parameters: elementsAt(method, 'parameters', 'parameter').map(flow(readTyped, Declaration.Parameter.make)).toArray() })),
                              )
                              .toArray(),
                      }),
            ];
        }),
        Filter.tagged('Enumeration'),
    );
    return Declaration.catalog(classes, enumerations);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readDeclarations };
