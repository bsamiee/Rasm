import { ZipFile } from 'node:zlib';
import { Declaration } from '@rasm/object-model/declaration';
import { run } from '@rasm/process';
import { Array, Cause, Effect, FileSystem, Option, Path, PlatformError, Record, Schema, SchemaGetter, SchemaIssue, SchemaTransformation, Struct } from 'effect';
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
const ARRAY_TAGS = new Set(['classdef', 'elements', 'property', 'method', 'parameter', 'datatype']);
const PARSER = new XMLParser({ ignoreAttributes: false, attributeNamePrefix: '', textNodeName: 'text', parseTagValue: false, parseAttributeValue: false, isArray: (name) => ARRAY_TAGS.has(name) });

// --- [MODELS] --------------------------------------------------------------------------

const Listed = <S extends Schema.Top>(item: S) => Schema.Array(item).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const Text = Schema.Union([Schema.String, Schema.Struct({ text: Schema.String }).pipe(Schema.decodeTo(Schema.String, SchemaTransformation.transform({ decode: Struct.get('text'), encode: (text) => ({ text }) })))]);
const Described = Schema.Struct({
    name: Schema.String,
    shortdesc: Schema.optionalKey(Text),
    datatype: Listed(Schema.Struct({ type: Text, array: Schema.optionalKey(Schema.Union([Schema.String, Schema.Struct({ size: Schema.String })])), value: Schema.OptionFromOptionalKey(Text), ...Struct.Record(['min', 'max'], Schema.OptionFromOptionalKey(Schema.FiniteFromString)) })),
});
const Omv = Schema.Union([Schema.String, Schema.Uint8Array]).pipe(
    Schema.decodeTo(Schema.Unknown, { decode: SchemaGetter.transformEffect((xml, options) => Effect.try({ try: (): unknown => PARSER.parse(xml), catch: () => new SchemaIssue.InvalidValue({ expected: 'an XML document' }, undefined, options) })), encode: SchemaGetter.forbiddenEncoding }),
    Schema.decodeTo(
        Schema.Struct({
            dictionary: Schema.Struct({
                package: Schema.Struct({
                    classdef: Schema.Array(
                        Described.pipe(
                            Schema.fieldsAssign({
                                enumeration: Schema.optionalKey(Schema.Literal('true').transform(true)),
                                superclass: Schema.optionalKey(Text),
                                elements: Listed(
                                    Schema.Struct({
                                        type: Schema.Literals(['instance', 'class', 'constructor', 'event']),
                                        property: Listed(Described.pipe(Schema.fieldsAssign({ rwaccess: Schema.optionalKey(Schema.Literal('readonly').transform(true)) }))),
                                        method: Listed(Described.pipe(Schema.fieldsAssign({ parameters: Schema.optionalKey(Schema.Struct({ parameter: Schema.Array(Described.pipe(Schema.fieldsAssign({ optional: Schema.optionalKey(Schema.Literal('true').transform(true)) }))) })) }))),
                                    }),
                                ),
                            }),
                        ),
                    ),
                }),
            }),
        }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const describe = ({ name, shortdesc, datatype }: typeof Described.Type) => ({
    name,
    description: Declaration.trim(shortdesc),
    type: Declaration.trim(Array.map(datatype, ({ type, array }) => (array === undefined ? type : `${type}[]`)).join(' | ')),
    minimum: Array.findFirst(datatype, ({ min }) => min),
    maximum: Array.findFirst(datatype, ({ max }) => max),
});
const define = ({ dictionary }: typeof Omv.Type) => {
    const stated = dictionary.package.classdef.some(({ elements }) => elements.some(({ type }) => type === 'constructor'));
    return Array.map(dictionary.package.classdef, ({ name, shortdesc, enumeration, superclass, elements }) => {
        const groups = new Set(Array.map(elements, ({ type }) => type));
        const properties = Array.flatMap(elements, ({ property }) => property);
        const methods = Array.flatMap(elements, ({ type, method }) => (type === 'constructor' ? [] : method));
        const description = Declaration.trim(shortdesc);
        const declared =
            enumeration === true
                ? Declaration.cases.Enumeration.make({ name, description, members: Array.map(properties, (each) => ({ name: each.name, description: Declaration.trim(each.shortdesc), value: Array.findFirst(each.datatype, ({ value }) => value) })) })
                : Declaration.cases.Class.make({
                      name,
                      description,
                      parents: Array.fromNullishOr(superclass),
                      constructible: stated ? groups.has('constructor') : !groups.has('instance'),
                      fields: Array.map(properties, (each) => Declaration.Field.make({ ...describe(each), readonly: each.rwaccess ?? false })),
                      methods: Array.map(methods, (each) => Declaration.Method.make({ ...describe(each), parameters: Array.map(each.parameters?.parameter ?? [], (argument) => Declaration.Parameter.make({ ...describe(argument), optional: argument.optional ?? false })) })),
                  });
        return [name, declared] as const;
    });
};
const readOmv = Effect.fn('readOmv')(function* (texts: Array.NonEmptyReadonlyArray<string>, core: Option.Option<string>) {
    const [fs, path, digest] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Digest.Digest]);
    const verified = <E, R>(read: (member: string) => Effect.Effect<Uint8Array, E, R>) =>
        Effect.all(
            Record.map(
                CORE.members,
                Effect.fnUntraced(function* (sha256, member) {
                    const bytes = yield* read(member);
                    const received = yield* digest.digestHex(Digest.sha256, bytes);
                    return received === sha256 ? bytes : yield* new Cause.UnknownError(received, `${member} hashes to sha256 ${received} in place of ${sha256}`);
                }),
            ),
        );
    const cores = yield* Option.match(core, {
        onNone: () => Effect.succeed(Array.empty<Uint8Array>()),
        onSome: (folder) => {
            const cached = (member: string) => path.join(folder, path.basename(member));
            const fetched = Effect.gen(function* () {
                const name = path.basename(CORE.image, path.extname(CORE.image));
                const mount = path.join(yield* fs.makeTempDirectoryScoped(), name);
                yield* Effect.acquireRelease(run(['diskutil', 'image', 'attach', '--nobrowse', '--mountPoint', mount, CORE.image]), () => Effect.orDie(run(['diskutil', 'eject', mount])));
                const archive = path.join(mount, 'payloads', name, path.format({ name, ext: '.zip' }));
                const failed =
                    (method: string, pathOrDescriptor = archive) =>
                    (cause: unknown) =>
                        PlatformError.systemError({ _tag: 'Unknown', module: 'ZipFile', method, pathOrDescriptor, cause });
                const payload = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => ZipFile.open(archive), catch: failed('open') }), (opened) => Effect.orDie(Effect.tryPromise({ try: () => opened.close(), catch: failed('close') })));
                const bytes = yield* verified((member) => Effect.tryPromise({ try: () => payload.getSync(member).content(), catch: failed('content', path.join(archive, member)) }));
                yield* fs.makeDirectory(folder, { recursive: true });
                yield* Effect.forEach(Record.toEntries(bytes), ([member, each]) => fs.writeFile(cached(member), each), { discard: true });
                return bytes;
            }).pipe(Effect.scoped);
            return Effect.map(
                Effect.catch(
                    verified((member) => fs.readFile(cached(member))),
                    () => fetched,
                ),
                Record.values,
            );
        },
    });
    const dictionaries = yield* Effect.forEach([...cores, ...texts], (text) => Schema.decodeEffect(Omv)(text));
    return Declaration.catalogOf(Record.fromEntries(Array.flatMap(dictionaries, define)));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readOmv };
