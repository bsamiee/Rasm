import 'core-js/modules/web.url.can-parse.js';
import type { Containment } from '@rasm/object-model/containment';
import { encode } from '@rasm/object-model/encode.es5';
import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { Specifier } from '@rasm/object-model/specifier';
import type fs from 'adobe:fs';
import type uxp from 'adobe:uxp';
import type { File } from 'adobe:uxp';
import { Clock, Context, Duration, Effect, Function, flow, Inspectable, Layer, Logger, Option, Path, Predicate, Queue, Random, Record, Schema, SchemaGetter, Stream, Struct } from 'effect';
import { Url } from 'effect/http';
import { Socket } from 'effect/socket';
import { imageSize } from 'image-size';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUNDLE = /(?<=\.app)(?:\/.*)?$|(?<=[^/])$/u;

// --- [MODELS] --------------------------------------------------------------------------

const decodeImageSize = Schema.decodeEffect(Schema.Struct({ width: Schema.Int, height: Schema.Int }));
const decodeGlobalRequire = Schema.decodeUnknownEffect(Schema.Struct({ require: HostObject.Callable }));
const decodeHostApplication = Schema.decodeUnknownEffect(Schema.Struct({ applicationPath: Schema.NonEmptyString }));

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

    // --- [OPERATIONS]

    static readonly require = Effect.fnUntraced(function* <S extends Schema.Top>(module: string, schema: S) {
        const refusal = ObjectModelError.refused(`require('${module}')`);
        const host = yield* decodeGlobalRequire(globalThis).pipe(Effect.mapError(refusal));
        return yield* Effect.try({ try: (): unknown => host.require(module), catch: refusal }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(schema)));
    });
    static readonly listen = <Args extends readonly unknown[]>(subject: string, { add, remove }: Record.ReadonlyRecord<'add' | 'remove', (listener: (...args: Args) => void) => unknown>) =>
        Stream.callback<Args, ObjectModelError>((queue) => {
            const refusal = ObjectModelError.refused(subject);
            const listener = (...args: Args): void => {
                Queue.offerUnsafe(queue, args);
            };
            return Effect.acquireRelease(Effect.tryPromise({ try: () => Promise.resolve(add(listener)), catch: refusal }), () => Effect.orDie(Effect.tryPromise({ try: () => Promise.resolve(remove(listener)), catch: refusal })));
        });
    static readonly application = Effect.gen(function* () {
        const [{ uxp }, path] = yield* Effect.all([UxpHost, Path.Path]);
        const { applicationPath } = yield* decodeHostApplication(uxp.host);
        return yield* path.toFileUrl(`${applicationPath}/`);
    });
    static readonly exists = (path: string) =>
        UxpHost.use(({ fs }) =>
            Effect.try({ try: () => fs.lstatSync(path), catch: ObjectModelError.refused(`stat of ${path}`) }).pipe(
                Effect.as(true),
                Effect.catchIf(({ cause }) => cause === -2, Function.constant(Effect.succeed(false))),
            ),
        );
    static readonly evaluate = Effect.fnUntraced(function* (scope: Record.ReadonlyRecord<string, unknown>, code: string) {
        const url = `body-${yield* Clock.currentTimeNanos}-${yield* Random.nextIntBetween(0, Number.MAX_SAFE_INTEGER)}.js`;
        const lines = new WeakMap<object, number | undefined>();
        const previous: unknown = Reflect.get(Error, 'prepareStackTrace');
        yield* Effect.acquireRelease(
            Effect.sync(() =>
                Reflect.set(Error, 'prepareStackTrace', (error: Error, frames: readonly (NodeJS.CallSite & { readonly toString: () => string })[]) => {
                    lines.set(error, frames.find((frame) => frame.getScriptNameOrSourceURL() === url)?.getLineNumber() ?? undefined);
                    return Schema.is(HostObject.Callable)(previous) ? previous(error, frames) : [String(error), ...frames.map((frame) => `    at ${frame.toString()}`)].join('\n');
                }),
            ),
            Function.constant(Effect.sync(() => Reflect.set(Error, 'prepareStackTrace', previous))),
        );
        const toObjectModelError = (cause: unknown): ObjectModelError => {
            const line = Predicate.hasProperty(cause, 'stack') && Predicate.isString(cause.stack) ? Option.fromUndefinedOr(lines.get(cause)) : Option.none();
            return ObjectModelError.thrown(Inspectable.toStringUnknown(Predicate.hasProperty(cause, 'message') ? cause.message : cause, 0), line)(cause);
        };
        const body = yield* Effect.try({
            try: (): unknown => Reflect.apply(new globalThis.Function(`{ ${Record.keys(scope).join(', ')} }`, 'return eval(arguments[1])'), undefined, [scope, `${code}\n//# sourceURL=${url}`]),
            catch: toObjectModelError,
        }).pipe(Effect.filterOrFail(Predicate.isFunction, (value) => ObjectModelError.invalid(`code evaluates to ${typeof value}, not a body function`)()));
        return {
            run: Effect.try({ try: (): unknown => Reflect.apply(body, undefined, []), catch: toObjectModelError }),
            settle: (value: unknown) => Effect.tryPromise({ try: (): Promise<unknown> => Promise.resolve(value), catch: toObjectModelError }),
        };
    });
    static readonly execute = Effect.fnUntraced(function* <E = never, R = never>(containment: Containment, code: string, step: (call: Effect.Effect<unknown, ObjectModelError>) => Effect.Effect<unknown, ObjectModelError | E, R> = Function.identity) {
        const resolve = flow(
            Schema.decodeEffect(Specifier.FromString),
            Effect.flatMap((specifier) => containment.resolve(specifier)),
            Effect.runSync,
        );
        const { run, settle } = yield* UxpHost.evaluate({ resolve }, code);
        const result = yield* settle(yield* step(run));
        return Option.fromUndefinedOr(yield* Effect.try({ try: () => encode(result, { describe: (object) => containment.reference(object).pipe(Option.flatMap(Schema.encodeOption(Specifier.Reference)), Option.getOrUndefined) }), catch: ObjectModelError.refused('result') }));
    }, Effect.scoped);
    static readonly renderFile = Effect.fnUntraced(function* <E, R>(write: (file: File) => Effect.Effect<void, E, R>) {
        const { uxp, fs } = yield* UxpHost;
        const folder = yield* Effect.tryPromise({ try: () => uxp.storage.localFileSystem.getTemporaryFolder(), catch: ObjectModelError.refused('temporary folder') });
        const name = `render-${yield* Clock.currentTimeNanos}-${yield* Random.nextIntBetween(0, Number.MAX_SAFE_INTEGER)}.png`;
        const file = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => folder.createFile(name, { overwrite: true }), catch: ObjectModelError.refused(`${name} in ${folder.nativePath}`) }), (entry) =>
            Effect.when(Effect.tryPromise({ try: () => entry.delete(), catch: ObjectModelError.refused(`delete of ${entry.nativePath}`) }), UxpHost.exists(entry.nativePath)).pipe(Effect.orDie),
        );
        yield* write(file);
        const image = yield* Effect.try({ try: () => new Uint8Array(fs.readFileSync(file.nativePath)), catch: ObjectModelError.refused(`read of ${file.nativePath}`) });
        const size = yield* Effect.try({ try: () => imageSize(image), catch: ObjectModelError.refused(`image size of ${file.nativePath}`) });
        return { image, ...(yield* decodeImageSize(size)) };
    }, Effect.scoped);
    static readonly restore = (target: object, snapshot: Record.ReadonlyRecord<string, unknown>) =>
        Effect.validate(Record.toEntries(snapshot), ([key, value]) => Effect.try({ try: () => Object.assign(target, { [key]: value }), catch: ObjectModelError.refused(`restore of ${key}`) }), { discard: true }).pipe(Effect.orDie);
    static readonly preserve = <T extends object>(target: T, replacements: Partial<T>, keys: readonly string[] = Struct.keys(replacements)) => {
        const refusal = ObjectModelError.refused(`properties ${keys.join(', ')}`);
        return Effect.acquireRelease(Effect.try({ try: () => Record.fromIterableWith(keys, (key): readonly [string, unknown] => [key, Reflect.get(target, key)]), catch: refusal }), (saved) => UxpHost.restore(target, saved)).pipe(
            Effect.tap(Effect.try({ try: () => Object.assign(target, replacements), catch: refusal })),
        );
    };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const uxpHostLayer = (modules: UxpHost['Service']) =>
    Layer.mergeAll(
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
        }).pipe(Layer.effect(Clock.Clock)),
        Layer.succeed(UxpHost, modules),
        Layer.succeed(Logger.LogToStderr, true),
        Path.layer,
        Socket.layerWebSocketConstructorGlobal,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpHost, uxpHostLayer };
