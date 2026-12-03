import { deliver } from '@rasm/nx/deliver';
import { Dry, Folder, Words } from '@rasm/nx/runtime';
import { Array, Cause, Config, Effect, Option, Schema, Struct } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { built } from '#/host-packages';

// --- [MODELS] --------------------------------------------------------------------------

const Publish = Dry.mapFields(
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
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = deliver(Publish, function* ({ credential, dryRun, nativeSdks = [], __unparsed__: words }, context) {
    const [token, { packages }] = yield* Effect.all([Config.option(Config.String(credential)), built(context, nativeSdks)]);
    const stored = packages.flatMap((found) => Array.fromNullishOr(found.host.publish).map((store) => ({ found, ...store })));
    const pushed = Effect.fnUntraced(function* ({ found, store, command, held: listed, push }: (typeof stored)[number]) {
        const kept = Option.isSome(token) && (yield* listed(found, store, token.value));
        const skipped = yield* Option.match(
            Option.filter(token, () => !kept),
            {
                onNone: () => Effect.succeedSome(kept ? 'the store holds that version' : `${credential} is not set`),
                onSome: (held) => push(found, store, held, words),
            },
        );
        return yield* Option.match(skipped, { onNone: () => Effect.logInfo(`Published ${found.at} to ${store} with ${command}`), onSome: (reason) => Effect.logWarning(`Skipped ${found.at} for ${store}: ${reason}`) });
    }, Effect.provide(FetchHttpClient.layer));
    yield* Array.match(stored, {
        onEmpty: () => new Cause.NoSuchElementError(`${context.project.name}: its dependency tasks wrote no host package a store takes`),
        onNonEmpty: Effect.forEach((row) => (dryRun ? Effect.logInfo(`Would publish ${row.found.at} to ${row.store} through ${row.command}`) : pushed(row)), { discard: true }),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Publish };
