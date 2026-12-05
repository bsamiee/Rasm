import 'core-js/modules/web.url.can-parse.js';
import type { Containment } from '@rasm/object-model/containment';
import { encode } from '@rasm/object-model/encoding.es5';
import { HostError } from '@rasm/object-model/host-error';
import { HostObject } from '@rasm/object-model/host-object';
import { Specifier } from '@rasm/object-model/specifier';
import type fs from 'adobe:fs';
import type uxp from 'adobe:uxp';
import type { File } from 'adobe:uxp';
import { Cause, Clock, Context, Duration, Effect, Function, flow, Inspectable, Layer, Logger, Option, Path, Predicate, Queue, Random, Record, Schema, SchemaGetter, Stream, Struct } from 'effect';
import { Url } from 'effect/http';
import { Socket } from 'effect/socket';
import { imageSize } from 'image-size';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUNDLE = /(?<=\.app)(?:\/.*)?$|(?<=[^/])$/u;

// --- [MODELS] --------------------------------------------------------------------------

const ImageSize = Schema.Struct({ width: Schema.Int, height: Schema.Int });
const GlobalRequire = Schema.Struct({ require: HostObject.Callable });
const HostInfo = Schema.Struct({ applicationPath: Schema.NonEmptyString });
const isMissing = Schema.is(Schema.Literal(-2));

// --- [SERVICES] ------------------------------------------------------------------------

class UxpHost extends Context.Service<UxpHost, { readonly uxp: typeof uxp; readonly fs: typeof fs }>()('@rasm/uxp/host/UxpHost') {
    // --- [SCHEMAS]

    static readonly Entry = Schema.Struct({ isEntry: Schema.Literal(true), url: Schema.Union([Schema.String, Schema.URL]) });
    static readonly Collection = Schema.Struct({ length: Schema.Int });
    static readonly Application = UxpHost.Entry.mapFields(
        Struct.assign({
            url: Schema.Union([Schema.URLFromString, Schema.URL]).pipe(Schema.decode({ decode: SchemaGetter.transform((url: URL) => Url.setPathname(url, url.pathname.replace(BUNDLE, '/'))), encode: SchemaGetter.passthrough() })),
        }),
    );

    // --- [LAYER]

    static readonly layer = (modules: UxpHost['Service']) =>
        Layer.mergeAll(
            Layer.effect(
                Clock.Clock,
                Effect.map(Clock.Clock, (base) => {
                    const nanos = {
                        currentTimeNanosUnsafe: (): bigint => Duration.toNanosUnsafe(base.currentTimeMillisUnsafe()),
                        monotonicTimeNanosUnsafe: (): bigint => Duration.toNanosUnsafe(performance.now()),
                    };
                    return {
                        ...nanos,
                        currentTimeMillisUnsafe: base.currentTimeMillisUnsafe.bind(base),
                        currentTimeMillis: base.currentTimeMillis,
                        sleep: base.sleep.bind(base),
                        currentTimeNanos: Effect.sync(nanos.currentTimeNanosUnsafe),
                        monotonicTimeNanos: Effect.sync(nanos.monotonicTimeNanosUnsafe),
                    };
                }),
            ),
            Layer.succeed(UxpHost)(modules),
            Layer.succeed(Logger.LogToStderr)(true),
            Path.layer,
            Socket.layerWebSocketConstructorGlobal,
        );

    // --- [OPERATIONS]

    static readonly require = Effect.fnUntraced(function* <S extends Schema.Top>(module: string, schema: S) {
        const refusal = HostError.refused(`require('${module}')`);
        const { require: loader } = yield* Schema.decodeUnknownEffect(GlobalRequire)(globalThis).pipe(Effect.mapError(refusal));
        const loaded = yield* Effect.try({ try: (): unknown => loader(module), catch: refusal });
        return yield* Schema.decodeUnknownEffect(schema)(loaded);
    });
    static readonly listen = <Args extends readonly unknown[]>(subject: string, { add, remove }: Record.ReadonlyRecord<'add' | 'remove', (listener: (...args: Args) => void) => unknown>) =>
        Stream.callback<Args, HostError>(
            Effect.fnUntraced(function* (queue) {
                const refusal = HostError.refused(subject);
                const listener = (...args: Args): void => {
                    Queue.offerUnsafe(queue, args);
                };
                const invoke = (action: typeof add) => Effect.tryPromise({ try: () => Promise.resolve(action(listener)), catch: refusal });
                yield* Effect.acquireRelease(invoke(add), () => Effect.orDie(invoke(remove)));
            }),
        );
    static readonly application = Effect.gen(function* () {
        const [{ uxp: modules }, path] = yield* Effect.all([UxpHost, Path.Path]);
        const { applicationPath } = yield* Schema.decodeUnknownEffect(HostInfo)(modules.host);
        return yield* path.toFileUrl(`${applicationPath}/`);
    });
    static readonly exists = Effect.fnUntraced(function* (path: string) {
        const { fs: files } = yield* UxpHost;
        return yield* Effect.try({ try: () => files.lstatSync(path), catch: HostError.refused(`stat of ${path}`) }).pipe(
            Effect.as(true),
            Effect.catchIf(
                ({ cause }) => isMissing(cause),
                () => Effect.succeed(false),
            ),
        );
    });
    static readonly evaluate = Effect.fnUntraced(function* (scope: Record.ReadonlyRecord<string, unknown>, code: string) {
        const url = `body-${yield* Clock.currentTimeNanos}-${yield* Random.nextIntBetween(0, Number.MAX_SAFE_INTEGER)}.js`;
        const lines = new WeakMap<object, number | undefined>();
        const previous: unknown = Reflect.get(Error, 'prepareStackTrace');
        const prepare = (error: Error, frames: readonly (NodeJS.CallSite & { readonly toString: () => string })[]) => {
            lines.set(error, frames.find((frame) => frame.getScriptNameOrSourceURL() === url)?.getLineNumber() ?? undefined);
            return Schema.is(HostObject.Callable)(previous) ? previous(error, frames) : [String(error), ...frames.map((frame) => `    at ${frame.toString()}`)].join('\n');
        };
        yield* Effect.acquireRelease(
            Effect.sync(() => Reflect.set(Error, 'prepareStackTrace', prepare)),
            Function.constant(Effect.sync(() => Reflect.set(Error, 'prepareStackTrace', previous))),
        );
        const toHostError = (cause: unknown): HostError => {
            const line = Predicate.hasProperty(cause, 'stack') && Predicate.isString(cause.stack) ? Option.fromUndefinedOr(lines.get(cause)) : Option.none();
            return HostError.thrown(Inspectable.toStringUnknown(Predicate.hasProperty(cause, 'message') ? cause.message : cause, 0), line)(cause);
        };
        const body = yield* Effect.try({
            try: (): unknown => new globalThis.Function(`{ ${Record.keys(scope).join(', ')} }`, 'return eval(arguments[1])')(scope, `${code}\n//# sourceURL=${url}`),
            catch: toHostError,
        }).pipe(Effect.filterOrFail(Predicate.isFunction, (value) => new Cause.IllegalArgumentError(`code evaluates to ${typeof value}, not a body function`)));
        return {
            run: Effect.try({ try: (): unknown => body(), catch: toHostError }),
            settle: (value: unknown) => Effect.tryPromise({ try: (): Promise<unknown> => Promise.resolve(value), catch: toHostError }),
        };
    });
    static readonly execute = Effect.fnUntraced(function* <E = never, R = never>(containment: Containment, code: string, step: (call: Effect.Effect<unknown, HostError>) => Effect.Effect<unknown, HostError | E, R> = Function.identity) {
        const resolve = flow(
            Schema.decodeEffect(Specifier.FromString),
            Effect.flatMap((specifier) => containment.resolve(specifier)),
            Effect.runSync,
        );
        const describe = (object: object) => Option.getOrUndefined(Option.flatMap(containment.reference(object), Schema.encodeOption(Specifier.Reference)));
        const { run, settle } = yield* UxpHost.evaluate({ resolve }, code);
        const result = yield* settle(yield* step(run));
        return Option.fromUndefinedOr(yield* Effect.try({ try: () => encode(result, { describe }), catch: HostError.refused('result') }));
    }, Effect.scoped);
    static readonly renderFile = Effect.fnUntraced(function* <E, R>(write: (file: File) => Effect.Effect<void, E, R>) {
        const { uxp: host, fs: files } = yield* UxpHost;
        const folder = yield* Effect.tryPromise({ try: () => host.storage.localFileSystem.getTemporaryFolder(), catch: HostError.refused('temporary folder') });
        const name = `render-${yield* Clock.currentTimeNanos}-${yield* Random.nextIntBetween(0, Number.MAX_SAFE_INTEGER)}.png`;
        const file = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => folder.createFile(name, { overwrite: true }), catch: HostError.refused(`${name} in ${folder.nativePath}`) }), (entry) =>
            Effect.when(Effect.tryPromise({ try: entry.delete.bind(entry), catch: HostError.refused(`delete of ${entry.nativePath}`) }), UxpHost.exists(entry.nativePath)).pipe(Effect.orDie),
        );
        yield* write(file);
        const image = yield* Effect.try({ try: () => new Uint8Array(files.readFileSync(file.nativePath)), catch: HostError.refused(`read of ${file.nativePath}`) });
        const size = yield* Effect.try({ try: () => imageSize(image), catch: HostError.refused(`image size of ${file.nativePath}`) });
        return { image, ...(yield* Schema.decodeEffect(ImageSize)(size)) };
    }, Effect.scoped);
    static readonly restore = (target: object, snapshot: Record.ReadonlyRecord<string, unknown>) => Effect.validate(Record.toEntries(snapshot), ([key, value]) => Effect.try({ try: () => Object.assign(target, { [key]: value }), catch: HostError.refused(`restore of ${key}`) }), { discard: true }).pipe(Effect.orDie);
    static readonly preserve = Effect.fnUntraced(function* <T extends object>(target: T, replacements: Partial<T>, keys: readonly string[] = Struct.keys(replacements)) {
        const refusal = HostError.refused(`properties ${keys.join(', ')}`);
        const snapshot = yield* Effect.acquireRelease(Effect.try({ try: () => Record.fromIterableWith(keys, (key): readonly [string, unknown] => [key, Reflect.get(target, key)]), catch: refusal }), (saved) => UxpHost.restore(target, saved));
        yield* Effect.try({ try: () => Object.assign(target, replacements), catch: refusal });
        return snapshot;
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpHost };
