import { layer as cloudflareTracer } from '@effect/platform-cloudflare/CloudflareTracer';
import {
    ATTR_FAAS_CRON,
    ATTR_FAAS_INVOCATION_START_TIME,
    ATTR_FAAS_TRIGGER,
    ATTR_MESSAGING_DESTINATION_NAME,
    ATTR_MESSAGING_MESSAGE_ID,
    ATTR_MESSAGING_OPERATION_TYPE,
    FAAS_TRIGGER_VALUE_TIMER,
    MESSAGING_OPERATION_TYPE_VALUE_PROCESS,
} from '@opentelemetry/semantic-conventions/incubating';
import { layer as otlpLayer } from '@rasm/telemetry/otlp';
import { env } from 'cloudflare:workers';
import { ConfigProvider, Context, DateTime, Duration, Effect, Exit, Function, Layer, Predicate, Record, Scheduler, Schema, Scope } from 'effect';
import { FetchHttpClient, HttpEffect, HttpRouter, type HttpServerRequest, type HttpServerResponse } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

type WebFetch = (request: Request, invocation: Context.Context<Execution>) => Promise<Response>;
type Kind<R, A = never, E = never, Err = never> =
    | { readonly event: 'fetch'; readonly layer: Layer.Layer<A, E, R>; readonly run: (request: Request) => Effect.Effect<Response, Err, R | A | Execution | Scope.Scope> }
    | { readonly event: 'scheduled'; readonly layer: Layer.Layer<A, E, R>; readonly run: (controller: ScheduledController) => Effect.Effect<void, Err, R | A | Execution | Scope.Scope> }
    | { readonly event: 'queue'; readonly layer: Layer.Layer<A, E, R>; readonly run: (batch: MessageBatch) => Effect.Effect<void, Err, R | A | Execution | Scope.Scope> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const syncScheduler = new Scheduler.MixedScheduler('sync');

// --- [SERVICES] ------------------------------------------------------------------------

class Execution extends Context.Service<Execution, ExecutionContext>()('@rasm/web-hosting/server/worker/Execution') {}

class Pending extends Context.Service<Pending, Set<Promise<unknown>>>()('@rasm/web-hosting/server/worker/Pending') {}

class FetchHandler extends Context.Service<FetchHandler, WebFetch>()('@rasm/web-hosting/server/worker/FetchHandler') {}

const Invocation = Context.Reference<Layer.Layer<never>>('@rasm/web-hosting/server/worker/Invocation', { defaultValue: () => Layer.empty });

// --- [OPERATIONS] ----------------------------------------------------------------------

const telemetry = (options?: Parameters<typeof otlpLayer>[0]) => Layer.merge(cloudflareTracer, Layer.succeed(Invocation, otlpLayer(options).pipe(Layer.provide(FetchHttpClient.layer))));
const executeInvocation = Effect.fnUntraced(function* <R, A, E>(execution: ExecutionContext, pending: Set<Promise<unknown>>, effect: Effect.Effect<A, E, R | Execution | Scope.Scope>) {
    const scope = yield* Scope.make();
    const base = yield* Effect.context<R | Execution>();
    const invocationExit = yield* Effect.exit(Layer.buildWithScope(yield* Invocation, scope));
    if (Exit.isFailure(invocationExit)) {
        execution.waitUntil(Effect.runPromiseWith(base)(Scope.close(scope, invocationExit)));
        return yield* Exit.failCause(invocationExit.cause);
    }
    const invocation = Context.merge(base, invocationExit.value);
    const exit = yield* effect.pipe(Scope.provide(scope), Effect.provideContext(invocation), Effect.exit);
    const close = Promise.allSettled(pending).then(() => Effect.runPromiseWith(invocation)(Scope.close(scope, exit)));
    execution.waitUntil(close);
    return yield* exit;
});
const runInvocation = <R, A, E>(isolate: Context.Context<R>, execution: ExecutionContext, effect: Effect.Effect<A, E, R | Execution | Scope.Scope>) => {
    const pending = new Set<Promise<unknown>>();
    const context = isolate.pipe(Context.add(Execution, execution), Context.add(Pending, pending));
    return Effect.runPromiseWith(context)(executeInvocation(execution, pending, effect));
};
const runReady = <R, A, E>(ready: () => Promise<Context.Context<R>>, execution: ExecutionContext, effect: Effect.Effect<A, E, R | Execution | Scope.Scope>) => ready().then((isolate) => runInvocation(isolate, execution, effect));
const waitUntil = Effect.fnUntraced(function* <A, E, R>(effect: Effect.Effect<A, E, R | Execution | Scope.Scope>) {
    const services = yield* Effect.context<R | Execution>();
    const execution = Context.get(services, Execution);
    const pending = Context.getOrUndefined(services, Pending);
    const task = effect.pipe(Effect.scoped, Effect.runPromiseWith(services));
    pending?.add(task);
    execution.waitUntil(task);
});
const toWebFetch =
    <E>(http: Effect.Effect<HttpServerResponse.HttpServerResponse, E, HttpServerRequest.HttpServerRequest | Scope.Scope | Execution>): WebFetch =>
    (request, invocation) =>
        HttpEffect.toWebHandlerWith<never, HttpServerRequest.HttpServerRequest | Scope.Scope | Execution>(invocation)(http)(request, invocation);
const invokeFetch = Effect.fnUntraced(function* (request: Request) {
    const handle = yield* FetchHandler;
    const invocation = yield* Effect.context<Execution>();
    const pending = Context.getOrUndefined(invocation, Pending);
    const response = yield* Effect.promise(() => handle(request, invocation));
    if (response.body === null || pending === undefined) {
        return response;
    }
    const { readable, writable } = new TransformStream<Uint8Array, Uint8Array>();
    pending.add(response.body.pipeTo(writable).catch(Function.constVoid));
    return new Response(readable, response);
});
const fetchHandler = <A, E>(
    routes: Layer.Layer<A, E, HttpRouter.HttpRouter | HttpRouter.Request<'Requires', Execution> | HttpRouter.Request<'GlobalRequires', Execution> | HttpRouter.Request<'Error', unknown> | HttpRouter.Request<'GlobalError', unknown>>,
): Kind<never, FetchHandler, HttpRouter.Request.Without<E>> => ({
    event: 'fetch',
    layer: Layer.effect(FetchHandler, Effect.map(HttpRouter.toHttpEffect(routes), toWebFetch)),
    run: invokeFetch,
});
const runScheduled = <E, R>(job: (controller: ScheduledController) => Effect.Effect<unknown, E, R | Execution | Scope.Scope>, controller: ScheduledController) =>
    Effect.suspend(() => job(controller)).pipe(
        Effect.withSpan(`scheduled ${controller.cron}`, {
            attributes: {
                [ATTR_FAAS_TRIGGER]: FAAS_TRIGGER_VALUE_TIMER,
                [ATTR_FAAS_CRON]: controller.cron,
                [ATTR_FAAS_INVOCATION_START_TIME]: DateTime.formatIso(DateTime.makeUnsafe(controller.scheduledTime)),
            },
        }),
        Effect.asVoid,
    );
const scheduledHandler = <E, R>(job: (controller: ScheduledController) => Effect.Effect<unknown, E, R | Execution | Scope.Scope>): Kind<R, never, never, E> => ({
    event: 'scheduled',
    layer: Layer.empty,
    run: (controller) => runScheduled(job, controller),
});
const processMessage = <S extends Schema.Top, E, R>(
    body: S,
    queue: string,
    work: (body: S['Type'], delivery: Pick<Message, 'id' | 'attempts' | 'timestamp'>) => Effect.Effect<unknown, E, R | Execution | Scope.Scope>,
    message: Message,
) =>
    Schema.decodeUnknownEffect(body)(message.body).pipe(
        Effect.flatMap((decoded) => Effect.scoped(work(decoded, message))),
        Effect.tapCause(Effect.logError),
        Effect.withSpan(`process ${queue}`, {
            kind: 'consumer',
            attributes: {
                [ATTR_MESSAGING_OPERATION_TYPE]: MESSAGING_OPERATION_TYPE_VALUE_PROCESS,
                [ATTR_MESSAGING_DESTINATION_NAME]: queue,
                [ATTR_MESSAGING_MESSAGE_ID]: message.id,
                'cloudflare.queue.attempts': message.attempts,
            },
        }),
        Effect.matchCause({ onFailure: () => message.retry(), onSuccess: () => message.ack() }),
    );
const queueHandler = <S extends Schema.Top, E, R>(body: S, work: (body: S['Type'], delivery: Pick<Message, 'id' | 'attempts' | 'timestamp'>) => Effect.Effect<unknown, E, R | Execution | Scope.Scope>): Kind<R | S['DecodingServices']> => ({
    event: 'queue',
    layer: Layer.empty,
    run: (batch) => Effect.forEach(batch.messages, (message) => processMessage(body, batch.queue, work, message), { concurrency: 'unbounded', discard: true }),
});
const attachKind = <R, A, E, Err>(ready: () => Promise<Context.Context<R | A>>, kind: Kind<R, A, E, Err>): ExportedHandler<Cloudflare.Env> => {
    if (kind.event === 'fetch') {
        return { fetch: (request, _, execution) => runReady(ready, execution, kind.run(request)) };
    }
    if (kind.event === 'scheduled') {
        return { scheduled: (controller, _, execution) => runReady(ready, execution, kind.run(controller)) };
    }
    return { queue: (batch, _, execution) => runReady(ready, execution, kind.run(batch)) };
};
const openIsolate = Effect.fnUntraced(function* <R, E>(isolate: Layer.Layer<R, E>) {
    const scope = yield* Scope.make();
    const exit = yield* Effect.exit(Layer.buildWithScope(isolate, scope));
    if (Exit.isFailure(exit)) {
        yield* Scope.close(scope, exit);
    }
    return yield* exit;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const isolateLayer = Layer.merge(
    Layer.succeed(Scheduler.Scheduler, syncScheduler),
    Layer.sync(ConfigProvider.ConfigProvider, () => ConfigProvider.fromUnknown(Record.filter({ ...env }, (variable) => !Predicate.isObject(variable) || Object.getPrototypeOf(variable) === Object.prototype))),
);
const createWorker = <R, E, K, Err, const A extends readonly unknown[]>(provided: Layer.Layer<R, E>, ...kinds: { readonly [I in keyof A]: Kind<R, A[I], K, Err> }) => {
    const isolate = Layer.provideMerge(Layer.mergeAll(Layer.empty, ...kinds.map((kind) => kind.layer)), Layer.provideMerge(provided, isolateLayer));
    const built = Effect.runSync(Effect.cachedWithTTL(openIsolate(isolate), (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)));
    const ready = () => Effect.runPromiseWith(Context.make(Scheduler.Scheduler, syncScheduler))(built);
    return kinds.reduce<ExportedHandler<Cloudflare.Env>>((handlers, kind) => Object.assign(handlers, attachKind(ready, kind)), {});
};

const Worker = Object.assign(createWorker, { Execution, waitUntil, telemetry, fetch: fetchHandler, scheduled: scheduledHandler, queue: queueHandler });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Worker };
