import { Buffer } from 'node:buffer';
import { Array, ConfigProvider, Context, Effect, Function, Layer, Option, PlatformError, Predicate, Record, Result, Schema, type SchemaAST, SchemaIssue, SchemaTransformation } from 'effect';
import { Ffi } from '#/ffi';
import { PropertyList } from '#/property-list';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type Format = Exclude<keyof typeof sdk.enumerations.CFPropertyListFormat, 'kCFPropertyListOpenStepFormat'>;

class CoreFoundation extends Context.Service<CoreFoundation>()('@rasm/darwin/core-foundation/CoreFoundation', {
    make: Effect.gen(function* () {
        const { ffi, functions, symbols, adopt, createValue, describeError, readCopied, readData, readPropertyList, readString, readValue } = yield* Ffi;
        const { kCFURLPOSIXPathStyle, kCFPropertyListImmutable } = sdk.constants;
        const module: string = CoreFoundation.key;
        const call = Ffi.describeCall(module);
        const convert = <A>(called: ReturnType<typeof call>, value: PropertyList, run: (ref: bigint, error: BigUint64Array) => bigint, read: (converted: bigint) => Option.Option<A>): Effect.Effect<A, PlatformError.PlatformError> =>
            Effect.suspend(() => {
                using stack = new DisposableStack();
                const error = new BigUint64Array(1);
                return createValue(value, stack).pipe(
                    Result.map((ref) => adopt(stack, run(ref, error))),
                    Result.flatMap(Result.fromOption(() => PlatformError.systemError({ _tag: 'InvalidData', ...called, ...Record.getSomes({ description: describeError(error[0] ?? 0n) }) }))),
                    Result.flatMap((converted) => Result.fromOption(read(converted), () => Ffi.invalidError(called, 'property list decoded to no supported value'))),
                    Effect.fromResult,
                );
            });
        const readPreference = (domain: string, key: string) =>
            Effect.sync(() => {
                using stack = new DisposableStack();
                return Result.all([createValue(key, stack), createValue(domain, stack)]).pipe(
                    Result.getSuccess,
                    Option.flatMap(([name, application]) => readCopied(functions.CFPreferencesCopyAppValue(name, application), readPropertyList)),
                );
            });
        const listPreferences = (domain: string) =>
            Effect.sync(() => {
                using stack = new DisposableStack();
                return Result.getSuccess(createValue(domain, stack)).pipe(
                    Option.flatMap((application) => readCopied(functions.CFPreferencesCopyKeyList(application, ffi.getUint64(symbols.kCFPreferencesCurrentUser()), ffi.getUint64(symbols.kCFPreferencesAnyHost())), readPropertyList)),
                    Option.match({ onNone: Array.empty<string>, onSome: (keys) => Array.ensure(keys).filter(Predicate.isString) }),
                );
            });
        return {
            readBundle: (path: string) =>
                Effect.sync(() => {
                    using stack = new DisposableStack();
                    return Option.gen(function* () {
                        const bundle = yield* adopt(stack, functions.CFBundleCreate(null, yield* adopt(stack, functions.CFURLCreateFromFileSystemRepresentation(null, Buffer.from(path), Buffer.byteLength(path), 1))));
                        return {
                            info: yield* readValue(functions.CFBundleGetInfoDictionary(bundle)),
                            executable: adopt(stack, functions.CFBundleCopyExecutableURL(bundle)).pipe(
                                Option.flatMap((url) => adopt(stack, functions.CFURLCopyAbsoluteURL(url))),
                                Option.flatMap((absolute) => readCopied(functions.CFURLCopyFileSystemPath(absolute, kCFURLPOSIXPathStyle), readString)),
                            ),
                        };
                    });
                }),
            decodePropertyList: (data: Uint8Array) => convert(call('decodePropertyList', functions.CFPropertyListCreateWithData), data, (bytes, error) => functions.CFPropertyListCreateWithData(null, bytes, kCFPropertyListImmutable, null, error), readPropertyList),
            encodePropertyList: (value: PropertyList, format: Format = 'kCFPropertyListXMLFormat_v1_0') =>
                convert(
                    call('encodePropertyList', functions.CFPropertyListCreateData, format),
                    value,
                    (list, error) => functions.CFPropertyListCreateData(null, list, sdk.enumerations.CFPropertyListFormat[format], 0n, error),
                    (data) => Option.some(readData(data)),
                ),
            readPreference,
            writePreference: (domain: string, key: string, value: Option.Option<PropertyList>): Effect.Effect<void, PlatformError.PlatformError> =>
                Effect.suspend(() => {
                    using stack = new DisposableStack();
                    return Result.all([createValue(domain, stack), createValue(key, stack), Result.transposeMapOption(value, (entry) => createValue(entry, stack))]).pipe(
                        Result.flatMap(([application, name, entryRef]) => {
                            functions.CFPreferencesSetAppValue(name, Option.getOrNull(entryRef), application);
                            return functions.CFPreferencesAppSynchronize(application) === 0 ? Result.fail(PlatformError.systemError({ _tag: 'Unknown', ...call('writePreference', functions.CFPreferencesAppSynchronize, `${domain} ${key}`) })) : Result.succeed(undefined);
                        }),
                        Effect.fromResult,
                    );
                }),
            preferences: (domain: string) =>
                ConfigProvider.make(
                    Effect.fnUntraced(function* (path) {
                        const [keys, indices] = Array.span(path, Predicate.isString);
                        const foundNode = yield* Effect.findFirstFilter(
                            keys.map((_, index) => Array.splitAt(keys, keys.length - index)),
                            ([name, nested]) =>
                                readPreference(domain, name.join('.')).pipe(
                                    Effect.flatMap((value) => Effect.transposeOption(Option.map(value, (stored) => encodeJson(stored)))),
                                    Effect.mapError((cause) => new ConfigProvider.SourceError({ message: `${domain} ${name.join('.')}: ${cause.message}`, cause })),
                                    Effect.flatMap((value) => ConfigProvider.fromUnknown(Option.getOrUndefined(value)).load([...nested, ...indices])),
                                    Effect.map(Result.fromNullishOr(Function.constVoid)),
                                ),
                        );
                        const node = Option.getOrUndefined(foundNode);
                        const prefix = keys.map((key) => `${key}.`).join('');
                        const nested = (node === undefined && indices.length === 0) || node?._tag === 'Record' ? (yield* listPreferences(domain)).filter((name) => name.startsWith(prefix)) : [];
                        return nested.length === 0 ? node : ConfigProvider.makeRecord(new Set([...(node?._tag === 'Record' ? node.keys : []), ...nested.flatMap((name) => name.slice(prefix.length).split('.', 1))]), node?.value);
                    }),
                ),
        };
    }),
}) {
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide(Ffi.layer));
    static readonly layerPreferences = (domain: string) => ConfigProvider.layer(CoreFoundation.useSync((cf) => cf.preferences(domain))).pipe(Layer.provide(CoreFoundation.layer));

    static readonly fromPropertyList = <S extends Schema.Constraint>(schema: S, format?: Format) =>
        Schema.Uint8Array.pipe(
            Schema.decodeTo(
                PropertyList,
                SchemaTransformation.transformEffect({
                    decode: (bytes: Uint8Array, options) => CoreFoundation.use((cf) => cf.decodePropertyList(bytes)).pipe(refuse(bytes, options)),
                    encode: (value: PropertyList, options) => CoreFoundation.use((cf) => cf.encodePropertyList(value, format)).pipe(refuse(value, options)),
                }),
            ),
            Schema.decodeTo(schema, SchemaTransformation.passthrough({ strict: false })),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeJson = Schema.encodeEffect(Schema.toCodecJson(PropertyList));

const refuse = (input: unknown, options: SchemaAST.ParseOptions) => Effect.mapError(({ message }: PlatformError.PlatformError) => new SchemaIssue.InvalidValue({ message }, input, options));

// --- [EXPORTS] -------------------------------------------------------------------------

export { CoreFoundation };
