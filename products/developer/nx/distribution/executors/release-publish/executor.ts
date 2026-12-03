import { deliver } from '@rasm/nx/deliver';
import { Dry, Folder, Words } from '@rasm/nx/runtime';
import { Config, Console, Effect, Option, Schema, Struct } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { find } from '#/host-packages';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = deliver(
    Dry.mapFields(
        Struct.assign({
            credential: Schema.String.annotate({ description: "Environment variable holding the store's credential, where it is unset or empty the run publishes nothing, names the variable, and succeeds" }),
            nativeSdks: Schema.Array(Folder).pipe(Schema.optionalKey).annotate({ description: "Version header of each native SDK the package's native libraries can link, a .yak tagged older than the Rhino release of the SDK it links refused", default: [] }),
            __unparsed__: Words,
        }),
    ).annotate({
        title: 'Release publish',
        hidden: true,
        description:
            "Publishes each host package the target's dependency targets wrote to its host's store through the store's own upload, where the credential variable is set, the store lacks that version, and the checked-out commit holds the project's tag nx release made from release.releaseTag.pattern, and names the missing variable, tag, or the first upload a store takes by hand alone, where it is not; runs through nx release publish, a dry run previewing every project",
    }),
    function* (stated, context) {
        const [token, stored] = yield* Effect.all([Config.option(Config.String(stated.credential)), find(context, ({ host, packed }) => (packed ? host.publish : undefined))]);
        yield* Effect.forEach(
            stored,
            Effect.fnUntraced(function* ([found, { store, command, holds, push }]) {
                const skipped = Option.match(token, {
                    onNone: () => Effect.succeedSome(`${stated.credential} is not set`),
                    onSome: (key) => Effect.flatMap(holds(found, store, key), (kept) => (kept ? Effect.succeedSome('the store holds that version') : push(found, store, key, stated))),
                });
                const line = stated.dryRun ? `Would publish ${found.at} to ${store} through ${command}` : Option.match(yield* skipped, { onNone: () => `Published ${found.at} to ${store} with ${command}`, onSome: (reason) => `Skipped ${found.at} for ${store}: ${reason}` });
                yield* Console.log(line);
            }, Effect.provide(FetchHttpClient.layer)),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
