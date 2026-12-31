import { ObjectModelError } from '@rasm/object-model/errors';
import type { Specifier } from '@rasm/object-model/specifier';
import type { File } from 'adobe:uxp';
import { Cause, Context, Effect, Exit, FileSystem, Layer, MutableRef, Option, Path, Scheduler, Schema, type Scope, Stream, TxReentrantLock } from 'effect';
import { UxpHost } from '#/host';
import type { UxpPeer } from '#/peer';

// --- [TYPES] ---------------------------------------------------------------------------

type Failure = typeof UxpPeer.Failure.Type;
type Platform = UxpHost | FileSystem.FileSystem | Path.Path;
type Services<Operation> = Operation extends (...args: never[]) => infer Work ? Effect.Services<Work> : Effect.Services<Operation> | Stream.Services<Operation>;

interface Operations<R> {
    readonly bundle?: Effect.Effect<URL | string, Error, R>;
    readonly execute?: (code: string, label: string) => Effect.Effect<Option.Option<Schema.Json>, Error, R>;
    readonly render?: (target: Specifier, file: File) => Effect.Effect<void, Error, R>;
    readonly events?: Stream.Stream<typeof UxpPeer.Event.Type, Error, R>;
    readonly suppressDialogs?: Effect.Effect<unknown, Error, R | Scope.Scope>;
}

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
    static layer<const Implementation extends Operations<unknown>>(operations: Implementation): Layer.Layer<UxpApplication, never, Exclude<Services<Implementation[keyof Implementation & keyof Operations<unknown>]>, Scope.Scope> | Platform>;
    static layer<R>({ bundle, execute, render, events = Stream.empty, suppressDialogs = Effect.void }: Operations<R>): Layer.Layer<UxpApplication, never, R | Platform> {
        return Effect.gen(function* () {
            const [services, lock] = yield* Effect.all([Effect.context<R | Platform>(), TxReentrantLock.make()]);
            const bundleUrl: Effect.Effect<URL | string, Failure, R | Platform> = bundle ?? readBundle;
            const acquireExclusive: Effect.Effect<void, Error, R | Scope.Scope> = TxReentrantLock.writeLock(lock).pipe(Effect.andThen(suppressDialogs), Effect.asVoid);
            return UxpApplication.of({
                bundle: Effect.provideContext(bundleUrl, services),
                execute: Option.map(Option.fromUndefinedOr(execute), (run) => (code, label) => Effect.provideContext(run(code, label), services)),
                render: Option.map(
                    Option.fromUndefinedOr(render),
                    (write) => (target) =>
                        Effect.provideContext(
                            UxpApplication.capture((file) => write(target, file)),
                            services,
                        ),
                ),
                events: Stream.provideContext(events, services),
                exclusive: Effect.updateContext(acquireExclusive, (scope: Context.Context<Scope.Scope>): Context.Context<R | Scope.Scope | Platform> => Context.merge(services, scope)),
            });
        }).pipe(Layer.effect(UxpApplication));
    }

    static host<I, S, E, R, const Implementation extends Operations<unknown>>(application: Implementation & Context.Key<I, S> & { readonly make: Effect.Effect<S, E, R> }) {
        return UxpApplication.layer<Implementation>(application).pipe(Layer.provideMerge(Layer.effect(application, application.make)));
    }

    static readonly capture = Effect.fn('UxpApplication.capture')(function* <E, R>(write: (file: File) => Effect.Effect<void, E, R>) {
        const [{ uxp }, files, { basename }] = yield* Effect.all([UxpHost, FileSystem.FileSystem, Path.Path]);
        const path = yield* files.makeTempFileScoped({ suffix: '.png' });
        const refusal = ObjectModelError.refused(path);
        const folder = yield* Effect.tryPromise({ try: () => uxp.storage.localFileSystem.getTemporaryFolder(), catch: refusal });
        const file = yield* Effect.tryPromise({ try: () => folder.createFile(basename(path), { overwrite: true }), catch: refusal });
        yield* write(file);
        const image = yield* files.readFile(path);
        const header = new DataView(image.buffer, image.byteOffset, image.byteLength);
        return yield* image.byteLength >= 24 && header.getBigUint64(0) === 0x89_50_4e_47_0d_0a_1a_0an ? Effect.succeed({ image, width: header.getUint32(16), height: header.getUint32(20) }) : ObjectModelError.refused(`PNG header of ${path}`)();
    }, Effect.scoped);

    static readonly commit = <A, E, R>(label: string, step: (run: () => void) => void, body: Effect.Effect<A, E, R>): Effect.Effect<A, E | ObjectModelError, R> =>
        Effect.gen(function* () {
            const services = yield* Effect.context<R>();
            const outcome = MutableRef.make(Option.none<Exit.Exit<A, E | ObjectModelError>>());
            const stepExit = yield* Effect.try({
                try: () => {
                    step(() => {
                        const fiber = Effect.runForkWith(services)(body, { scheduler: new Scheduler.MixedScheduler('sync') });
                        fiber.currentDispatcher.flush();
                        const exit: Exit.Exit<A, E | ObjectModelError> = fiber.pollUnsafe() ?? Exit.fail(ObjectModelError.invalid(label)(new Cause.IllegalArgumentError('body awaits inside a synchronous undo step')));
                        fiber.interruptUnsafe();
                        fiber.currentDispatcher.flush();
                        MutableRef.set(outcome, Option.some(exit));
                        Option.map(Exit.getCause(exit), (cause) => {
                            throw Cause.squash(cause);
                        });
                    });
                },
                catch: ObjectModelError.refused(label),
            }).pipe(Effect.exit);
            return yield* Option.match(MutableRef.get(outcome), { onNone: () => Effect.andThen(stepExit, ObjectModelError.refused(label)()), onSome: (exit) => Effect.flatMap(exit, (value) => Effect.as(stepExit, value)) });
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeHost = Schema.decodeUnknownEffect(Schema.Struct({ applicationPath: Schema.NonEmptyString }));

const readBundle = Effect.gen(function* () {
    const [{ uxp }, path] = yield* Effect.all([UxpHost, Path.Path]);
    const { applicationPath } = yield* decodeHost(uxp.host);
    return yield* path.toFileUrl(`${applicationPath}/`);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpApplication };
