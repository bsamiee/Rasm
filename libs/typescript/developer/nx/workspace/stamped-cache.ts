import { join } from 'node:path';
import { getDaemonClientEnvGeneration, hashObject, PluginCache } from '@nx/devkit/internal';
import { Effect, Option, Schema } from 'effect';
import { paths } from '#/workspace/paths';

// --- [COMPOSITION] ---------------------------------------------------------------------

const stampedCache = <A, Encoded>({ workspaceRoot, name, schema }: { readonly workspaceRoot: string; readonly name: string; readonly schema: Schema.Codec<A, Encoded> }) => {
    const envGeneration = getDaemonClientEnvGeneration();
    const cache = new PluginCache<{ readonly stamp: string; readonly encoded: Encoded }>(join(paths.dataDirectory(workspaceRoot), `${name}.hash`));
    const find = (key: object, stamp: string) =>
        Option.fromUndefinedOr(cache.get(hashObject({ ...key, workspaceRoot }))).pipe(
            Option.filter((entry) => entry.stamp === stamp),
            Option.flatMap(({ encoded }) => Option.map(Schema.decodeUnknownOption(schema)(encoded), (decoded) => ({ encoded, decoded }))),
        );
    return {
        find,
        read: Effect.fnUntraced(function* <E, R>(key: object, stamp: string, compute: Effect.Effect<Encoded, E, R>) {
            const held = find(key, stamp);
            if (Option.isSome(held)) {
                return held.value.decoded;
            }
            const encoded = yield* compute;
            const decoded = yield* Schema.decodeEffect(schema)(encoded);
            if (getDaemonClientEnvGeneration() === envGeneration) {
                cache.set(hashObject({ ...key, workspaceRoot }), { stamp, encoded });
                cache.writeToDisk();
            }
            return decoded;
        }),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { stampedCache };
