import { ObjectModelError } from '@rasm/object-model/errors';
import type { Specifier } from '@rasm/object-model/specifier';
import type { File } from 'adobe:uxp';
import { Cause, Clock, Context, Effect, Exit, FileSystem, Layer, MutableRef, Option, Path, Random, Scheduler, Schema, type Scope, Stream, TxReentrantLock } from 'effect';
import { UxpHost } from '#/host';
import type { UxpPeer } from '#/peer';

// --- [VALUES] --------------------------------------------------------------------------

// --- [TYPES] ---------------------------------------------------------------------------

type Failure = typeof UxpPeer.Failure.Type;
type Platform = UxpHost | FileSystem.FileSystem | Path.Path;

interface Operations<R> {
    readonly bundle?: Effect.Effect<URL | string, Error, R>;
    readonly execute?: (code: string, label: string) => Effect.Effect<Option.Option<Schema.Json>, Error, R>;
    readonly render?: (target: Specifier, file: File) => Effect.Effect<void, Error, R>;
    readonly events?: Stream.Stream<typeof UxpPeer.Event.Type, Error, R>;
    readonly suppressDialogs?: Effect.Effect<unknown, Error, R | Scope.Scope>;
}
type Required<Stated> = {
    [K in keyof Stated]: Stated[K] extends (...args: never[]) => Effect.Effect<unknown, unknown, infer R> ? R : Stated[K] extends Effect.Effect<unknown, unknown, infer R> ? R : Stated[K] extends Stream.Stream<unknown, unknown, infer R> ? R : never;
}[keyof Stated];

class UxpApplication extends Context.Service<
    UxpApplication,
    {
        readonly bundle: Effect.Effect<URL | string, Failure>;
        readonly execute: Option.Option<(code: string, label: string) => Effect.Effect<Option.Option<Schema.Json>, Failure>>;
        readonly render: Option.Option<(target: Specifier) => Effect.Effect<typeof UxpPeer.RenderResult.Type, Failure>>;
        readonly events: Stream.Stream<typeof UxpPeer.Event.Type, Failure>;
        readonly exclusive: Effect.Effect<void, Failure, Scope.Scope>;
    }
>()('@rasm/uxp/application/UxpApplication') {
    static readonly capture = Effect.fn('UxpApplication.capture')(function* <E, R>(write: (file: File) => Effect.Effect<void, E, R>) {
        const [{ uxp }, files, name] = yield* Effect.all([UxpHost, FileSystem.FileSystem, Effect.zipWith(Clock.currentTimeMillis, Random.nextIntBetween(0, Number.MAX_SAFE_INTEGER), (now, salt) => `${now}-${salt}.png`)]);
        const at = `plugin-temp:/${name}`;
        const refused = ObjectModelError.refused(at);
        const folder = yield* Effect.tryPromise({ try: () => uxp.storage.localFileSystem.getTemporaryFolder(), catch: refused });
        const file = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => folder.createFile(name, { overwrite: true }), catch: refused }), () => Effect.orDie(files.remove(at, { force: true })));
        yield* write(file);
        const image = yield* files.readFile(at);
        const header = new DataView(image.buffer, image.byteOffset);
        return yield* header.byteLength >= 24 && header.getBigUint64(0) === 0x89_50_4e_47_0d_0a_1a_0an ? Effect.succeed({ image, width: header.getUint32(16), height: header.getUint32(20) }) : ObjectModelError.refused(`PNG header of ${name}`)();
    }, Effect.scoped);

    static readonly commit = <A, E, R>(label: string, step: (run: () => void) => void, body: Effect.Effect<A, E, R>): Effect.Effect<A, E | ObjectModelError, R> =>
        Effect.gen(function* () {
            const services = yield* Effect.context<R>();
            const ended = MutableRef.make(Option.none<Exit.Exit<A, E | ObjectModelError>>());
            const stepped = yield* Effect.try({
                try: () => {
                    step(() => {
                        const fiber = Effect.runForkWith(services)(body, { scheduler: new Scheduler.MixedScheduler('sync') });
                        fiber.currentDispatcher.flush();
                        const exit: Exit.Exit<A, E | ObjectModelError> = fiber.pollUnsafe() ?? Exit.fail(ObjectModelError.invalid(label)(new Cause.IllegalArgumentError('body awaits inside a synchronous undo step')));
                        fiber.interruptUnsafe();
                        fiber.currentDispatcher.flush();
                        MutableRef.set(ended, Option.some(exit));
                        Option.map(Exit.getCause(exit), (cause) => {
                            throw Cause.squash(cause);
                        });
                    });
                },
                catch: ObjectModelError.refused(label),
            }).pipe(Effect.exit);
            return yield* Option.match(MutableRef.get(ended), { onNone: () => Effect.andThen(stepped, ObjectModelError.refused(label)()), onSome: (exit) => Effect.flatMap(exit, (value) => Effect.as(stepped, value)) });
        });

    static layer<const Stated extends Operations<unknown>>(stated: Stated & Readonly<Record<Exclude<keyof Stated, keyof Operations<unknown>>, never>>): Layer.Layer<UxpApplication, never, Exclude<Required<Stated>, Scope.Scope> | Platform>;
    static layer<R>({ bundle, execute, render, events = Stream.empty, suppressDialogs = Effect.void }: Operations<R>): Layer.Layer<UxpApplication, never, R | Platform> {
        return Effect.gen(function* () {
            const [services, lock] = yield* Effect.all([Effect.context<R | Platform>(), TxReentrantLock.make()]);
            const located: Effect.Effect<URL | string, Failure, R | Platform> = bundle ?? bundleOfHost;
            const held: Effect.Effect<void, Error, R | Scope.Scope> = TxReentrantLock.writeLock(lock).pipe(Effect.andThen(suppressDialogs), Effect.asVoid);
            return UxpApplication.of({
                bundle: Effect.provideContext(located, services),
                execute: Option.map(Option.fromUndefinedOr(execute), (run) => (code, label) => Effect.provideContext(run(code, label), services)),
                render: Option.map(Option.fromUndefinedOr(render), (write) => (target) => Effect.provideContext(UxpApplication.capture((file) => write(target, file)), services)),
                events: Stream.provideContext(events, services),
                exclusive: Effect.updateContext(held, (scope: Context.Context<Scope.Scope>): Context.Context<R | Scope.Scope | Platform> => Context.merge(services, scope)),
            });
        }).pipe(Layer.effect(UxpApplication));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeHost = Schema.decodeUnknownEffect(Schema.Struct({ applicationPath: Schema.NonEmptyString }));
const bundleOfHost = Effect.gen(function* () {
    const [{ uxp }, path] = yield* Effect.all([UxpHost, Path.Path]);
    const { applicationPath } = yield* decodeHost(uxp.host);
    return yield* path.toFileUrl(`${applicationPath}/`);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpApplication };
