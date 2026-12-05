import { hash } from 'node:crypto';
import { ZipFile } from 'node:zlib';
import { Declaration } from '@rasm/object-model/declaration';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, FileSystem, Filter, Function, Option, Path, PlatformError, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CORE = {
    image: 'https://raw.githubusercontent.com/Adobe-CEP/CEP-Resources/b748e7cc41f9e682da4cb4eb8b37b2eca2281486/ExtendScript-Toolkit/AdobeExtendScriptToolkit_4_LS22.dmg',
    members: {
        'Assets2/xplat/CommonOMV/javascript.xml': 'fe1dbf4641b8caafe332915cdebf454e165c030d7529692629138a807596cab7',
        'Assets2/xplat/CommonOMV/scriptui.xml': '468e4dbbf9a5ef84ea0695d607d8771ea3706a64f1d9d42b46f25102cd0f85ec',
    },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const elementsAt = (node: Xml.Element, ...path: readonly string[]) => path.reduce<IteratorObject<Xml.Element>>((nodes, name) => nodes.flatMap((current) => current.children.values().filter((child): child is Xml.Element => !Predicate.isString(child) && child.name === name)), [node].values());
const textOf = (node: Xml.Element): string => node.children.map((child) => (Predicate.isString(child) ? child : textOf(child))).join('');
const textAt = (node: Xml.Element, ...path: readonly string[]) =>
    Option.fromUndefinedOr(
        elementsAt(node, ...path)
            .map((child) => textOf(child).trim())
            .find(String.isNonEmpty),
    );
const readTyped = (node: Xml.Element) => ({
    name: node.attributes['name'] ?? '',
    description: textAt(node, 'shortdesc'),
    type: Option.liftPredicate(Array.getSomes(elementsAt(node, 'datatype').map((datatype) => Option.map(textAt(datatype, 'type'), (base) => (elementsAt(datatype, 'array').some(Function.constTrue) ? `${base}[]` : base)))).join(' | '), String.isNonEmpty),
    minimum: Option.flatMap(textAt(node, 'datatype', 'min'), Schema.decodeOption(Schema.FiniteFromString)),
    maximum: Option.flatMap(textAt(node, 'datatype', 'max'), Schema.decodeOption(Schema.FiniteFromString)),
});
const toDefinition = (hasConstructors: boolean, node: Xml.Element) => {
    const name = node.attributes['name'] ?? '';
    const description = textAt(node, 'shortdesc');
    if (node.attributes['enumeration'] === 'true') {
        const members = elementsAt(node, 'elements', 'property')
            .map((property) => ({ name: property.attributes['name'] ?? '', description: textAt(property, 'shortdesc'), value: textAt(property, 'datatype', 'value') }))
            .toArray();
        return [name, Declaration.cases.Enumeration.make({ name, description, members })] as const;
    }
    const groups = elementsAt(node, 'elements').toArray();
    const fields = groups
        .values()
        .flatMap((group) => elementsAt(group, 'property').map((property) => Declaration.Field.make({ ...readTyped(property), static: hasConstructors && group.attributes['type'] === 'class', readonly: property.attributes['rwaccess'] === 'readonly' })))
        .toArray();
    const methods = groups
        .values()
        .filter((group) => group.attributes['type'] !== 'constructor')
        .flatMap((group) =>
            elementsAt(group, 'method').map((method) =>
                Declaration.Method.make({
                    ...readTyped(method),
                    static: hasConstructors && group.attributes['type'] === 'class',
                    parameters: elementsAt(method, 'parameters', 'parameter')
                        .map((parameter) => Declaration.Parameter.make({ ...readTyped(parameter), optional: parameter.attributes['optional'] === 'true' }))
                        .toArray(),
                }),
            ),
        )
        .toArray();
    return [
        name,
        Declaration.cases.Class.make({
            name,
            description,
            parents: Option.toArray(textAt(node, 'superclass')),
            constructible: hasConstructors ? groups.some((group) => group.attributes['type'] === 'constructor') : !groups.some((group) => group.attributes['type'] === 'instance'),
            fields,
            methods,
        }),
    ] as const;
};
const fetchCore = Effect.fnUntraced(function* (folder: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const { name } = path.parse(CORE.image);
    const mount = path.join(yield* fs.makeTempDirectoryScoped(), name);
    yield* Effect.acquireRelease(run(['diskutil', 'image', 'attach', '--nobrowse', '--mountPoint', mount, CORE.image]), () => Effect.orDie(run(['diskutil', 'eject', mount])));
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
            if (received !== sha256) {
                return yield* new Cause.UnknownError(received, `${member} hashes to sha256 ${received} in place of ${sha256}`);
            }
            const text = yield* Effect.try({ try: () => decoder.decode(bytes), catch: (cause) => PlatformError.systemError({ _tag: 'InvalidData', module: 'TextDecoder', method: 'decode', pathOrDescriptor: source, cause }) });
            const base = path.basename(member);
            const file = path.join(staged, base);
            yield* fs.writeFile(file, bytes);
            return { file, target: path.join(folder, base), text };
        }),
    );
    yield* Effect.forEach(entries, ({ file, target }) => fs.rename(file, target), { concurrency: 'unbounded', discard: true });
    return Array.map(entries, Struct.get('text'));
}, Effect.scoped);
const readDeclarations = Effect.fn('readDeclarations')(function* (installed: string, folder: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const cores = yield* Effect.forEach(Record.keys(CORE.members), (member) => fs.readFileString(path.join(folder, path.basename(member))), { concurrency: 'unbounded' }).pipe(Effect.catchReason('PlatformError', 'NotFound', () => fetchCore(folder)));
    const dictionaries = yield* Effect.forEach(
        Array.append(cores, installed),
        Effect.fnUntraced(function* (xml) {
            const definitions = yield* Stream.make(xml).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements(['dictionary', 'package', 'classdef'])), Stream.runCollect);
            const hasConstructors = definitions
                .values()
                .flatMap((definition) => elementsAt(definition, 'elements'))
                .some((group) => group.attributes['type'] === 'constructor');
            return definitions.map((definition) => toDefinition(hasConstructors, definition));
        }),
        { concurrency: 'unbounded' },
    );
    const [enumerations, classes] = Record.partition(Record.fromEntries(Array.flatten(dictionaries)), Filter.tagged('Enumeration'));
    return Declaration.catalog(classes, enumerations);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readDeclarations };
