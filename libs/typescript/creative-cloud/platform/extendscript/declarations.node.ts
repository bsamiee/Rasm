import { ZipFile } from 'node:zlib';
import { Declaration } from '@rasm/object-model/declaration';
import { run } from '@rasm/process';
import { Array, Cause, Effect, FileSystem, Option, Path, PlatformError, Predicate, Record, Schema, SchemaTransformation, String, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { XMLParser } from 'fast-xml-parser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CORE = {
    image: 'https://raw.githubusercontent.com/Adobe-CEP/CEP-Resources/b748e7cc41f9e682da4cb4eb8b37b2eca2281486/ExtendScript-Toolkit/AdobeExtendScriptToolkit_4_LS22.dmg',
    payload: 'payloads/AdobeExtendScriptToolkit_4_LS22/AdobeExtendScriptToolkit_4_LS22.zip',
    members: {
        javascript: { path: 'Assets2/xplat/CommonOMV/javascript.xml', sha256: 'fe1dbf4641b8caafe332915cdebf454e165c030d7529692629138a807596cab7' },
        scriptui: { path: 'Assets2/xplat/CommonOMV/scriptui.xml', sha256: '468e4dbbf9a5ef84ea0695d607d8771ea3706a64f1d9d42b46f25102cd0f85ec' },
    },
} as const;
const ARRAY_TAGS = new Set(['classdef', 'elements', 'property', 'method', 'parameter', 'datatype']);
const PARSER = new XMLParser({ ignoreAttributes: false, attributeNamePrefix: '', textNodeName: 'text', parseTagValue: false, parseAttributeValue: false, isArray: (name) => ARRAY_TAGS.has(name) });

// --- [MODELS] --------------------------------------------------------------------------

const Text = Schema.Union([Schema.String, Schema.Struct({ text: Schema.String }).pipe(Schema.decodeTo(Schema.String, SchemaTransformation.transform({ decode: Struct.get('text'), encode: (text) => ({ text }) })))]);
const Datatype = Schema.Struct({ type: Text, array: Schema.optionalKey(Schema.Union([Schema.String, Schema.Struct({ size: Schema.String })])), value: Schema.optionalKey(Text), ...Struct.Record(['min', 'max'], Schema.optionalKey(Schema.FiniteFromString)) });
const DescriptionFields = { name: Schema.String, shortdesc: Schema.optionalKey(Text), datatype: Schema.optionalKey(Schema.NonEmptyArray(Datatype).annotate({ description: 'Alternatives where a value takes more than one type' })) };
class Argument extends Schema.Opaque<Argument, { readonly brand: unique symbol }>()(Schema.Struct({ ...DescriptionFields, optional: Schema.optionalKey(Schema.Literal('true').transform(true)) })) {}
const Property = Schema.Struct({ ...DescriptionFields, rwaccess: Schema.optionalKey(Schema.Literal('readonly').transform(true)) });
const MethodElement = Schema.Struct({ ...DescriptionFields, parameters: Schema.optionalKey(Schema.Struct({ parameter: Schema.Array(Argument) })) });
const Elements = Schema.Struct({ type: Schema.Literals(['instance', 'class', 'constructor', 'event']), property: Property.pipe(Schema.Array, Schema.optionalKey), method: MethodElement.pipe(Schema.Array, Schema.optionalKey) });
class Classdef extends Schema.Opaque<Classdef, { readonly brand: unique symbol }>()(
    Schema.Struct({ ...DescriptionFields, enumeration: Schema.optionalKey(Schema.Literal('true').transform(true)), superclass: Schema.optionalKey(Text), elements: Schema.Array(Elements).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }),
) {}
class Omv extends Schema.Opaque<Omv, { readonly brand: unique symbol }>()(Schema.Struct({ dictionary: Schema.Struct({ package: Schema.Struct({ classdef: Schema.Array(Classdef) }) }) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readCoreOmv = Effect.fn('readCoreOmv')(function* (folder: string) {
    const [fs, path, digest] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Digest.Digest]);
    const files = Record.map(CORE.members, (member) => path.join(folder, path.basename(member.path)));
    const verify = Effect.fnUntraced(function* <E, R>(member: (typeof CORE.members)[keyof typeof CORE.members], read: Effect.Effect<Uint8Array, E, R>) {
        const bytes = yield* read;
        const received = yield* digest.digestHex(Digest.sha256, bytes);
        return received === member.sha256 ? bytes : yield* new Cause.UnknownError(received, `${member.path} hashes to sha256 ${received} in place of ${member.sha256}`);
    });
    const fetched = Effect.gen(function* () {
        const mount = path.join(yield* fs.makeTempDirectoryScoped(), path.basename(CORE.image, path.extname(CORE.image)));
        yield* Effect.acquireRelease(run(['diskutil', 'image', 'attach', '--nobrowse', '--mountPoint', mount, CORE.image]), () => Effect.orDie(run(['diskutil', 'eject', mount])));
        const archive = path.join(mount, CORE.payload);
        const failed = (method: string) => (cause: unknown) => PlatformError.systemError({ _tag: 'Unknown', module: 'ZipFile', method, pathOrDescriptor: archive, cause });
        const payload = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => ZipFile.open(archive), catch: failed('open') }), (opened) => Effect.orDie(Effect.tryPromise({ try: () => opened.close(), catch: failed('close') })));
        const bytes = yield* Effect.all(Record.map(CORE.members, (member) => verify(member, Effect.tryPromise({ try: () => payload.getSync(member.path).content(), catch: failed(`content of ${member.path}`) }))));
        yield* fs.makeDirectory(folder, { recursive: true });
        yield* Effect.forEach(Record.toEntries(bytes), ([key, each]) => fs.writeFile(files[key], each), { discard: true });
        return bytes;
    }).pipe(Effect.scoped);
    const bytes = yield* Effect.catch(Effect.all(Record.map(CORE.members, (member, key) => verify(member, fs.readFile(files[key])))), () => fetched);
    return Record.map(bytes, (each) => new TextDecoder().decode(each));
});
const nonEmpty = (text: string | undefined) => Option.filter(Option.map(Option.fromUndefinedOr(text), String.trim), String.isNonEmpty);
const readDatatype = (datatypes: Classdef['datatype']) => ({
    type: Option.map(Option.fromUndefinedOr(datatypes), (alternatives) => Array.map(alternatives, ({ type, array }) => (array === undefined ? type : `${type}[]`)).join(' | ')),
    minimum: Array.findFirst(datatypes ?? [], ({ min }) => Option.fromUndefinedOr(min)),
    maximum: Array.findFirst(datatypes ?? [], ({ max }) => Option.fromUndefinedOr(max)),
});
const parameter = (each: Argument) => Declaration.Parameter.make({ name: each.name, description: nonEmpty(each.shortdesc), ...readDatatype(each.datatype), optional: each.optional ?? false });
const hasGroup =
    (type: Classdef['elements'][number]['type']) =>
    ({ elements }: Classdef) =>
        elements.some((group) => group.type === type);
const classdef = (constructible: Predicate.Predicate<Classdef>) => (definition: Classdef) => {
    const { name, shortdesc, enumeration, superclass, elements } = definition;
    const description = nonEmpty(shortdesc);
    const properties = Array.flatMap(elements, (group) => group.property ?? []);
    const methods = Array.flatMap(elements, (group) => (group.type === 'constructor' ? [] : (group.method ?? [])));
    const declared =
        enumeration === true
            ? Declaration.cases.Enumeration.make({ name, description, members: Array.map(properties, (each) => ({ name: each.name, description: nonEmpty(each.shortdesc), value: Array.findFirst(each.datatype ?? [], ({ value }) => Option.fromUndefinedOr(value)) })) })
            : Declaration.cases.Class.make({
                  name,
                  description,
                  parents: Array.fromNullishOr(superclass),
                  constructible: constructible(definition),
                  fields: Array.map(properties, (each) => Declaration.Field.make({ name: each.name, description: nonEmpty(each.shortdesc), ...readDatatype(each.datatype), readonly: each.rwaccess ?? false })),
                  methods: Array.map(methods, (each) => Declaration.Method.make({ name: each.name, description: nonEmpty(each.shortdesc), ...readDatatype(each.datatype), parameters: Array.map(each.parameters?.parameter ?? [], parameter) })),
              });
    return [name, declared] as const;
};
const classdefs = ({ dictionary }: Omv) => Array.map(dictionary.package.classdef, classdef(dictionary.package.classdef.some(hasGroup('constructor')) ? hasGroup('constructor') : Predicate.not(hasGroup('instance'))));
const readOmv = (texts: Array.NonEmptyReadonlyArray<string>) => Effect.forEach(texts, (text) => Schema.decodeUnknownEffect(Omv)(PARSER.parse(text))).pipe(Effect.map((dictionaries) => Declaration.catalogOf(Record.fromEntries(Array.flatMap(dictionaries, classdefs)))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { readCoreOmv, readOmv };
