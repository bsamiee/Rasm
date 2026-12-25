import 'core-js/es/iterator/index.js';
import 'core-js/es/set/index.js';
import 'core-js/modules/es.promise.try.js';
import 'core-js/modules/es.promise.with-resolvers.js';
import 'core-js/modules/web.url.can-parse.js';
import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import type uxp from 'adobe:uxp';
import { Clock, Context, Duration, Effect, FileSystem, Layer, Logger, Path, Predicate, Schema } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { Socket } from 'effect/socket';
import { UxpFileSystem } from '#/file-system';

// --- [TYPES] ---------------------------------------------------------------------------

const Module = Schema.declare((module): module is typeof uxp => Predicate.hasProperty(module, 'host') && Predicate.hasProperty(module, 'entrypoints'));

class UxpHost extends Context.Service<UxpHost, { readonly uxp: typeof uxp }>()('@rasm/uxp/host/UxpHost') {
    static readonly Entry = Schema.Struct({ isEntry: Schema.Literal(true), url: Schema.Union([Schema.String, Schema.URL]) });
    static readonly require = <S extends Schema.Top>(module: string, schema: S) => {
        const refusal = ObjectModelError.refused(`require('${module}')`);
        return Effect.suspend(() => decodeGlobalRequire(globalThis)).pipe(
            Effect.mapError(refusal),
            Effect.flatMap((host) => Effect.try({ try: (): unknown => host.require(module), catch: refusal })),
            Effect.flatMap(Schema.decodeUnknownEffect(schema)),
        );
    };
    static readonly layer = Layer.mergeAll(
        Effect.map(Clock.Clock, (base) => {
            const nanos = { currentTimeNanosUnsafe: (): bigint => Duration.toNanosUnsafe(base.currentTimeMillisUnsafe()), monotonicTimeNanosUnsafe: (): bigint => Duration.toNanosUnsafe(performance.now()) };
            return { ...nanos, currentTimeMillisUnsafe: base.currentTimeMillisUnsafe.bind(base), currentTimeMillis: base.currentTimeMillis, sleep: base.sleep.bind(base), currentTimeNanos: Effect.sync(nanos.currentTimeNanosUnsafe), monotonicTimeNanos: Effect.sync(nanos.monotonicTimeNanosUnsafe) };
        }).pipe(Layer.effect(Clock.Clock)),
        Layer.effect(
            UxpHost,
            Effect.map(UxpHost.require('uxp', Module), (module) => ({ uxp: module })),
        ),
        Layer.effect(FileSystem.FileSystem, Effect.zipWith(UxpHost.require('fs', UxpFileSystem.Module), Path.Path, UxpFileSystem.make)),
        Layer.succeed(Logger.LogToStderr, true),
        Socket.layerWebSocketConstructorGlobal,
        FetchHttpClient.layer,
    ).pipe(Layer.provideMerge(Path.layer));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeGlobalRequire = Schema.decodeUnknownEffect(Schema.Struct({ require: HostObject.Callable }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpHost };
