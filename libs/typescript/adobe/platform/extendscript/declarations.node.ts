import { hash } from 'node:crypto';
import { ZipFile } from 'node:zlib';
import { EntityDecoder } from '@nodable/entities';
import { Declaration } from '@rasm/object-model/declaration';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, FileSystem, Filter, Function, Option, Path, PlatformError, Record, Schema, SchemaGetter, SchemaIssue, String, Struct } from 'effect';
import { XMLParser } from 'fast-xml-parser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CORE = {
    image: 'https://raw.githubusercontent.com/Adobe-CEP/CEP-Resources/b748e7cc41f9e682da4cb4eb8b37b2eca2281486/ExtendScript-Toolkit/AdobeExtendScriptToolkit_4_LS22.dmg',
    members: {
        'Assets2/xplat/CommonOMV/javascript.xml': 'fe1dbf4641b8caafe332915cdebf454e165c030d7529692629138a807596cab7',
        'Assets2/xplat/CommonOMV/scriptui.xml': '468e4dbbf9a5ef84ea0695d607d8771ea3706a64f1d9d42b46f25102cd0f85ec',
    },
} as const;
const ENTITIES = new EntityDecoder();
const PARSER = new XMLParser({ ignoreAttributes: ['href', 'size'], attributeNamePrefix: '', parseTagValue: false, stopNodes: ['*.shortdesc'], entityDecoder: ENTITIES });

// --- [MODELS] --------------------------------------------------------------------------

const Datatype = Schema.Struct({ type: Schema.String, array: Schema.optionalKey(Schema.String), value: Schema.OptionFromOptionalKey(Schema.String), ...Struct.Record(['min', 'max'], Schema.OptionFromOptionalKey(Schema.FiniteFromString)) }).pipe(
    Schema.ArrayEnsure,
    Schema.decodeTo(Schema.Struct({ ...Struct.Record(['type', 'value'], Schema.Option(Schema.String)), ...Struct.Record(['minimum', 'maximum'], Schema.Option(Schema.Finite)) }), {
        decode: SchemaGetter.transform((datatypes) => ({
            type: Option.liftPredicate(
                Array.map(datatypes, ({ type, array }) => (array === undefined ? type : `${type}[]`))
                    .join(' | ')
                    .trim(),
                String.isNonEmpty,
            ),
            value: Array.findFirst(datatypes, Struct.get('value')),
            minimum: Array.findFirst(datatypes, Struct.get('min')),
            maximum: Array.findFirst(datatypes, Struct.get('max')),
        })),
        encode: SchemaGetter.forbiddenEncoding,
    }),
    Schema.withDecodingDefaultKey(Effect.succeed([])),
);
const Named = {
    name: Schema.String,
    description: Schema.optionalKey(Schema.String).pipe(
        Schema.decodeTo(Schema.Option(Schema.String), {
            decode: SchemaGetter.transformOptional(
                Function.flow(
                    Option.map((raw) => ENTITIES.decode(raw.replaceAll(/<[^>]+>/gu, '')).trim()),
                    Option.filter(String.isNonEmpty),
                    Option.some,
                ),
            ),
            encode: SchemaGetter.forbiddenEncoding,
        }),
    ),
};
const flag = <const S extends string>(value: S) => Schema.Literal(value).pipe(Schema.decodeTo(Schema.Boolean, { decode: SchemaGetter.transform(Function.constTrue), encode: SchemaGetter.forbiddenEncoding }), Schema.withDecodingDefaultTypeKey(Effect.succeed(false)));
const Parameter = Schema.Struct({ ...Named, datatype: Datatype, optional: flag('true') }).pipe(
    Schema.encodeKeys({ description: 'shortdesc' }),
    Schema.decodeTo(Schema.toType(Declaration.Parameter), {
        decode: SchemaGetter.transform(({ datatype: { type, minimum, maximum }, optional, ...each }) => Declaration.Parameter.make({ ...each, type, minimum, maximum, optional })),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const Classdef = Schema.Struct({
    ...Named,
    enumeration: flag('true'),
    superclass: Schema.optionalKey(Schema.String),
    elements: Schema.ArrayEnsure(
        Schema.Struct({
            type: Schema.Literals(['instance', 'class', 'constructor', 'event']),
            property: Schema.ArrayEnsure(Schema.Struct({ ...Named, datatype: Datatype, readonly: flag('readonly') }).pipe(Schema.encodeKeys({ description: 'shortdesc', readonly: 'rwaccess' }))).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            method: Schema.ArrayEnsure(
                Schema.Struct({
                    ...Named,
                    datatype: Datatype,
                    parameters: Schema.Struct({ parameter: Schema.ArrayEnsure(Parameter) }).pipe(Schema.decodeTo(Parameter.pipe(Schema.toType, Schema.Array), { decode: SchemaGetter.transform(Struct.get('parameter')), encode: SchemaGetter.forbiddenEncoding }), Schema.withDecodingDefaultTypeKey(Effect.succeed([]))),
                }).pipe(Schema.encodeKeys({ description: 'shortdesc' })),
            ).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        }),
    ).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
}).pipe(Schema.encodeKeys({ description: 'shortdesc' }));
const Dictionary = Schema.String.pipe(
    Schema.decodeTo(Schema.Unknown, { decode: SchemaGetter.transformEffect((xml, options) => Effect.try({ try: (): unknown => PARSER.parse(xml), catch: () => new SchemaIssue.InvalidValue({ expected: 'an XML document' }, undefined, options) })), encode: SchemaGetter.forbiddenEncoding }),
    Schema.decodeTo(Schema.Struct({ dictionary: Schema.Struct({ package: Schema.Struct({ classdef: Schema.ArrayEnsure(Classdef) }) }) })),
    Schema.decodeTo(Classdef.pipe(Schema.toType, Schema.Array), { decode: SchemaGetter.transform(({ dictionary }) => dictionary.package.classdef), encode: SchemaGetter.forbiddenEncoding }),
);

const Dictionaries = Schema.NonEmptyArray(Dictionary);

// --- [OPERATIONS] ----------------------------------------------------------------------

const toDefinition = (stated: boolean, { name, description, enumeration, superclass, elements }: typeof Classdef.Type) => {
    if (enumeration) {
        const members = Array.flatMap(elements, Struct.get('property')).map(({ name: member, description: summary, datatype: { value } }) => ({ name: member, description: summary, value }));
        return [name, Declaration.cases.Enumeration.make({ name, description, members })] as const;
    }
    const groups = new Set(Array.map(elements, Struct.get('type')));
    const fields = Array.flatMap(elements, ({ type, property }) => property.map(({ name: field, description: summary, datatype: { type: kind, minimum, maximum }, readonly }) => Declaration.Field.make({ name: field, description: summary, type: kind, minimum, maximum, static: stated && type === 'class', readonly })));
    const methods = Array.flatMap(elements, ({ type, method }) =>
        type === 'constructor' ? [] : method.map(({ name: fn, description: summary, datatype: { type: kind, minimum, maximum }, parameters }) => Declaration.Method.make({ name: fn, description: summary, type: kind, minimum, maximum, static: stated && type === 'class', parameters })),
    );
    return [name, Declaration.cases.Class.make({ name, description, parents: Array.fromNullishOr(superclass), constructible: stated ? groups.has('constructor') : !groups.has('instance'), fields, methods })] as const;
};
const toEntries = (defs: readonly (typeof Classdef.Type)[]) => {
    const stated = Array.flatMap(defs, Struct.get('elements')).some(({ type }) => type === 'constructor');
    return Array.map(defs, (def) => toDefinition(stated, def));
};
const stageMember = (archive: string, payload: ZipFile, staged: string, folder: string, decoder: TextDecoder) =>
    Effect.fnUntraced(function* ([member, sha256]: readonly [string, string]) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const source = path.join(archive, member);
        const entry = yield* Effect.try({ try: () => payload.getSync(member), catch: (cause) => PlatformError.systemError({ _tag: 'NotFound', module: 'ZipFile', method: 'get', pathOrDescriptor: source, cause }) });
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
    });
const fetchCore = Effect.fnUntraced(function* (folder: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const name = path.basename(CORE.image, path.extname(CORE.image));
    const mount = path.join(yield* fs.makeTempDirectoryScoped(), name);
    yield* Effect.acquireRelease(run(['diskutil', 'image', 'attach', '--nobrowse', '--mountPoint', mount, CORE.image]), () => Effect.orDie(run(['diskutil', 'eject', mount])));
    const archive = path.join(mount, 'payloads', name, path.format({ name, ext: '.zip' }));
    const payload = yield* Effect.acquireDisposable(Effect.tryPromise({ try: () => ZipFile.open(archive), catch: (cause) => PlatformError.systemError({ _tag: 'Unknown', module: 'ZipFile', method: 'open', pathOrDescriptor: archive, cause }) }));
    yield* fs.makeDirectory(folder, { recursive: true });
    const staged = yield* fs.makeTempDirectoryScoped({ directory: folder });
    const entries = yield* Effect.forEach(Record.toEntries(CORE.members), stageMember(archive, payload, staged, folder, new TextDecoder('utf-8', { fatal: true })));
    yield* Effect.forEach(entries, ({ file, target }) => fs.rename(file, target), { discard: true });
    return Array.map(entries, Struct.get('text'));
}, Effect.scoped);
const readOmv = Effect.fn('readOmv')(function* (installed: string, folder: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const files = Array.map(Record.keys(CORE.members), (member) => path.join(folder, path.basename(member)));
    const cores = yield* Effect.forEach(files, (file) => fs.readFileString(file), { concurrency: 'unbounded' }).pipe(Effect.catchReason('PlatformError', 'NotFound', () => fetchCore(folder)));
    const dictionaries = yield* Schema.decodeEffect(Dictionaries)(Array.append(cores, installed));
    const [enumerations, classes] = Record.partition(Record.fromEntries(Array.flatMap(dictionaries, toEntries)), Filter.tagged('Enumeration'));
    return Declaration.catalog(classes, enumerations);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readOmv };
