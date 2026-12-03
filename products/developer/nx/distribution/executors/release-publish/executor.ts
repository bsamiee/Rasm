import { deliver } from '@rasm/nx/deliver';
import { DryRun, UnparsedArguments } from '@rasm/nx/runtime';
import { Config, Console, Effect, Option, Schema, Struct } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { find } from '#/host-packages';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = deliver(
    DryRun.mapFields(
        Struct.assign({
            credential: Schema.String.annotate({ description: "Environment variable holding the store's credential, where it is unset or empty the run publishes nothing, names the variable, and succeeds" }),
            __unparsed__: UnparsedArguments,
        }),
    ).annotate({
        title: 'Release publish',
        hidden: true,
        description:
            "Publishes each host package the target's dependency targets wrote to its host's store through the store's own upload, where the credential variable is set, the store lacks that version, and the checked-out commit holds the project's tag nx release made from release.releaseTag.pattern, and names the missing variable, tag, or the first upload a store takes by hand alone, where it is not; runs through nx release publish, a dry run previewing every project",
    }),
    function* ({ credential, dryRun, __unparsed__: words }, context) {
        const [token, archives] = yield* Effect.all([Config.option(Config.String(credential)), find(context, ({ host, packed }) => (packed ? host.publish : undefined))]);
        yield* Effect.forEach(
            archives,
            Effect.fnUntraced(function* ([found, { store, command, open }]) {
                const skipped = Option.match(token, {
                    onNone: () => Effect.succeedSome(`${credential} is not set`),
                    onSome: (key) => Effect.flatMap(open(found, store, key, words), ({ exists, push }) => (exists ? Effect.succeedSome('the store holds that version') : push)),
                });
                yield* Console.log(dryRun ? `Would publish ${found.at} to ${store} through ${command}` : Option.match(yield* skipped, { onNone: () => `Published ${found.at} to ${store} with ${command}`, onSome: (reason) => `Skipped ${found.at} for ${store}: ${reason}` }));
            }, Effect.provide(FetchHttpClient.layer)),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
