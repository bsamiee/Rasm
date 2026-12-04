import { ZipFile } from 'node:zlib';
import { Declaration } from '@rasm/object-model/declaration';
import { run } from '@rasm/process';
import { Array, Cause, Effect, FileSystem, Function, Option, Path, PlatformError, Record, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { XMLParser } from 'fast-xml-parser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CORE = {
    image: 'https://raw.githubusercontent.com/Adobe-CEP/CEP-Resources/b748e7cc41f9e682da4cb4eb8b37b2eca2281486/ExtendScript-Toolkit/AdobeExtendScriptToolkit_4_LS22.dmg',
    members: {
        'Assets2/xplat/CommonOMV/javascript.xml': 'fe1dbf4641b8caafe332915cdebf454e165c030d7529692629138a807596cab7',
        'Assets2/xplat/CommonOMV/scriptui.xml': '468e4dbbf9a5ef84ea0695d607d8771ea3706a64f1d9d42b46f25102cd0f85ec',
    },
} as const;
const PARSER = new XMLParser({ ignoreAttributes: ['href', 'size'], attributeNamePrefix: '', parseTagValue: false });

// --- [MODELS] --------------------------------------------------------------------------

const Typed = {
    name: Schema.String,
    description: Schema.optionalKey(Schema.Union([Schema.String, Schema.Struct({ '#text': Schema.String }).pipe(Schema.decodeTo(Schema.String, { decode: SchemaGetter.transform(Struct.get('#text')), encode: SchemaGetter.forbiddenEncoding }))])).pipe(
        Schema.decodeTo(Schema.Option(Schema.String), { decode: SchemaGetter.transformOptional(Function.flow(Option.getOrUndefined, Declaration.trim, Option.some)), encode: SchemaGetter.forbiddenEncoding }),
    ),
    datatype: Schema.Struct({ type: Schema.String, array: Schema.optionalKey(Schema.String), value: Schema.OptionFromOptionalKey(Schema.String), ...Struct.Record(['min', 'max'], Schema.OptionFromOptionalKey(Schema.FiniteFromString)) }).pipe(
        Schema.ArrayEnsure,
        Schema.decodeTo(Schema.Struct({ ...Struct.Record(['type', 'value'], Schema.Option(Schema.String)), ...Struct.Record(['minimum', 'maximum'], Schema.Option(Schema.Finite)) }), {
            decode: SchemaGetter.transform((datatypes) => ({
                type: Declaration.trim(Array.map(datatypes, ({ type, array }) => (array === undefined ? type : `${type}[]`)).join(' | ')),
                value: Array.findFirst(datatypes, Struct.get('value')),
                minimum: Array.findFirst(datatypes, Struct.get('min')),
                maximum: Array.findFirst(datatypes, Struct.get('max')),
            })),
            encode: SchemaGetter.forbiddenEncoding,
        }),
        Schema.withDecodingDefaultKey(Effect.succeed([])),
    ),
};
const Parameter = Schema.Struct({ ...Typed, optional: Schema.optionalKey(Schema.Literal('true').transform(true)) }).pipe(
    Schema.encodeKeys({ description: 'shortdesc' }),
    Schema.decodeTo(Schema.toType(Declaration.Parameter), { decode: SchemaGetter.transform(({ datatype, optional, ...each }) => ({ ...each, ...datatype, optional: optional ?? false })), encode: SchemaGetter.forbiddenEncoding }),
);
const Member = Schema.Struct({
    ...Typed,
    rwaccess: Schema.optionalKey(Schema.Literal('readonly').transform(true)),
    parameters: Schema.Struct({ parameter: Schema.ArrayEnsure(Parameter) }).pipe(Schema.decodeTo(Parameter.pipe(Schema.toType, Schema.Array), { decode: SchemaGetter.transform(Struct.get('parameter')), encode: SchemaGetter.forbiddenEncoding }), Schema.withDecodingDefaultTypeKey(Effect.succeed([]))),
}).pipe(Schema.encodeKeys({ description: 'shortdesc' }));
const Classdef = Schema.Struct({
    ...Typed,
    enumeration: Schema.optionalKey(Schema.Literal('true').transform(true)),
    superclass: Schema.optionalKey(Schema.String),
    elements: Schema.ArrayEnsure(Schema.Struct({ type: Schema.Literals(['instance', 'class', 'constructor', 'event']), ...Struct.Record(['property', 'method'], Schema.ArrayEnsure(Member).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])))) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
}).pipe(Schema.encodeKeys({ description: 'shortdesc' }));
const Definitions = Schema.Record(Schema.String, Schema.toType(Declaration.Definition));
const Dictionary = Schema.Union([Schema.String, Schema.Uint8Array]).pipe(
    Schema.decodeTo(Schema.Unknown, { decode: SchemaGetter.transformEffect((xml, options) => Effect.try({ try: (): unknown => PARSER.parse(xml), catch: () => new SchemaIssue.InvalidValue({ expected: 'an XML document' }, undefined, options) })), encode: SchemaGetter.forbiddenEncoding }),
    Schema.decodeTo(Schema.Struct({ dictionary: Schema.Struct({ package: Schema.Struct({ classdef: Schema.ArrayEnsure(Classdef) }) }) })),
    Schema.decodeTo(Definitions, {
        decode: SchemaGetter.transform(({ dictionary }) => {
            const stated = dictionary.package.classdef.some(({ elements }) => elements.some(({ type }) => type === 'constructor'));
            return Record.fromIterableWith(dictionary.package.classdef, ({ name, description, enumeration, superclass, elements }) => {
                const groups = new Set(Array.map(elements, Struct.get('type')));
                const { fields, methods } = Record.map(
                    { fields: Array.flatMap(elements, Struct.get('property')), methods: Array.flatMap(elements, ({ type, method }) => (type === 'constructor' ? [] : method)) },
                    Array.map(({ datatype, rwaccess, ...each }) => ({ ...each, ...datatype, readonly: rwaccess ?? false })),
                );
                return [
                    name,
                    enumeration === true ? Declaration.cases.Enumeration.make({ name, description, members: fields }) : Declaration.cases.Class.make({ name, description, parents: Array.fromNullishOr(superclass), constructible: stated ? groups.has('constructor') : !groups.has('instance'), fields, methods }),
                ] as const;
            });
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const Omv = Schema.NonEmptyArray(Dictionary).pipe(Schema.decodeTo(Definitions, { decode: SchemaGetter.transform((tables) => Record.fromEntries(Array.flatMap(tables, Record.toEntries))), encode: SchemaGetter.forbiddenEncoding }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readOmv = (texts: Array.NonEmptyReadonlyArray<string>) => ({
    catalog: Effect.map(Schema.decodeEffect(Omv)(texts), Declaration.catalogOf),
    readCore: Effect.fn('readOmv')(function* (folder: string) {
        const [fs, path, digest] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Digest.Digest]);
        const name = path.basename(CORE.image, path.extname(CORE.image));
        const cached = Record.map(CORE.members, (_, member) => path.join(folder, path.basename(member)));
        const read = Effect.forEach(
            Record.toEntries(CORE.members),
            Effect.fnUntraced(function* ([member, sha256]) {
                const bytes = yield* fs.readFile(cached[member]);
                const received = yield* digest.digestHex(Digest.sha256, bytes);
                return received === sha256 ? bytes : yield* new Cause.UnknownError(received, `${member} hashes to sha256 ${received} in place of ${sha256}`);
            }),
        );
        const fetched = Effect.gen(function* () {
            const mount = path.join(yield* fs.makeTempDirectoryScoped(), name);
            yield* Effect.acquireRelease(run(['diskutil', 'image', 'attach', '--nobrowse', '--mountPoint', mount, CORE.image]), () => Effect.orDie(run(['diskutil', 'eject', mount])));
            const archive = path.join(mount, 'payloads', name, path.format({ name, ext: '.zip' }));
            const payload = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => ZipFile.open(archive), catch: (cause) => PlatformError.systemError({ _tag: 'Unknown', module: 'ZipFile', method: 'open', pathOrDescriptor: archive, cause }) }), (opened) =>
                Effect.orDie(Effect.tryPromise({ try: () => opened.close(), catch: (cause) => PlatformError.systemError({ _tag: 'Unknown', module: 'ZipFile', method: 'close', pathOrDescriptor: archive, cause }) })),
            );
            yield* fs.makeDirectory(folder, { recursive: true });
            yield* Effect.forEach(
                Record.toEntries(cached),
                Effect.fnUntraced(function* ([member, file]) {
                    yield* fs.writeFile(file, yield* Effect.tryPromise({ try: () => payload.getSync(member).content(), catch: (cause) => PlatformError.systemError({ _tag: 'Unknown', module: 'ZipFile', method: 'content', pathOrDescriptor: path.join(archive, member), cause }) }));
                }),
                { discard: true },
            );
        }).pipe(Effect.scoped);
        const cores = yield* read.pipe(Effect.catch(() => Effect.andThen(fetched, read)));
        return Declaration.catalogOf(yield* Schema.decodeEffect(Omv)(Array.appendAll(cores, texts)));
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readOmv };
