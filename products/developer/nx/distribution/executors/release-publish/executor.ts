import { executor } from '@rasm/nx/runtime';
import { Cause, Config, Console, Effect, Option, Schema } from 'effect';
import { FetchHttpClient } from 'effect/http';
import { find } from '#/host-packages';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: "Previews a project without a tag too and prints each store's state, default from NX_DRY_RUN" }).pipe(Schema.optionalKey),
        credential: Schema.String.annotate({ description: "Environment variable holding the store's credential, unset or empty skipping the publish" }),
        item: Schema.optionalKey(Schema.String).annotate({ description: 'Chrome Web Store item ID, CHROME_WEB_STORE_PUBLISHER naming its publisher' }),
    }).annotate({
        hidden: true,
        description: "Publishes packed host packages to their host's store, and skips a package the store holds and a project without a credential or a tag of it at HEAD",
    }),
    function* ({ credential, dryRun, ...options }, context) {
        const [, token, archives] = yield* Effect.all([context.tag, Config.option(Config.String(credential)), find(context, ({ host, packed }) => (packed ? host.publish : undefined))]);
        yield* Effect.forEach(
            archives,
            Effect.fnUntraced(
                function* ([found, { store, open }]) {
                    const { state, push } = yield* Option.match(token, { onNone: () => Effect.succeed({ state: `${credential} not set`, push: undefined }), onSome: (key) => open(found, store, key, options) });
                    if (push === undefined) {
                        return yield* Console.log(`skipped ${found.at} for ${store}: ${state}`);
                    }
                    return yield* dryRun ? Console.log(`would publish ${found.at} to ${store}: ${state}`) : Effect.flatMap(push, (answer) => Console.log(`${found.at} to ${store}: ${answer.trim()}`));
                },
                Effect.catchReason('HttpClientError', 'StatusCodeError', ({ response }, error) => Effect.flatMap(response.text, (answer) => new Cause.UnknownError(error, answer))),
                Effect.provide(FetchHttpClient.layer),
            ),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
