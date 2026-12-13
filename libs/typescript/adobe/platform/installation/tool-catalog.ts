import type { Installation } from '@rasm/macos-automation/application/installation';
import { Array, Effect, FileSystem, Option, Path, PathFilter, Result, Schema, String } from 'effect';
import { Url } from 'effect/http';

// --- [MODELS] --------------------------------------------------------------------------

const decodeToolCatalog = Schema.decodeEffect(
    Schema.fromJsonString(
        Schema.Struct({
            meta: Schema.Struct({ host: Schema.String }),
            items: Schema.Array(
                Schema.Struct({
                    name: Schema.String,
                    itemId: Schema.String,
                    context: Schema.optionalKey(Schema.Struct({ trigger: Schema.optionalKey(Schema.String) })),
                    cmHelpXDetail: Schema.Struct({ id: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
                }),
            ),
        }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readToolCatalog = Effect.fnUntraced(function* (product: Pick<Installation, 'url' | 'urlSchemes'>) {
    const schemes = new Set(Option.getOrElse(product.urlSchemes, Array.empty).values().map(String.toLowerCase));
    const [path, files] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const root = path.join(yield* path.fromFileUrl(product.url), 'Contents', 'Required', 'UXP');
    const listed = yield* schemes.size === 0 ? Effect.succeed(Array.empty<string>()) : files.glob(PathFilter.select('**/com.adobe.unifiedpanel/locale/en/*/curatedContent.json', { dot: true }), { root });
    const decoded = yield* Effect.forEach(listed, (file) => files.readFileString(path.join(root, file)).pipe(Effect.flatMap(decodeToolCatalog)), { concurrency: 'unbounded' });
    return decoded
        .values()
        .filter(({ meta: { host } }) => schemes.has(String.toLowerCase(`adobe+${host}`)))
        .flatMap(({ items }) => items)
        .filter(({ context, itemId }) => context?.trigger === 'tool_technique' && itemId !== '')
        .map(
            ({ name, itemId, cmHelpXDetail: [detail] = [] }) =>
                [
                    itemId,
                    {
                        label: name,
                        ...Option.fromUndefinedOr(detail?.id).pipe(
                            Option.filter(String.isNonEmpty),
                            Option.flatMap((id) => Result.getSuccess(Url.fromString(`${id}.html`, 'https://helpx.adobe.com/'))),
                            Option.match({ onNone: () => ({}), onSome: (url) => ({ help: url.href }) }),
                        ),
                    },
                ] as const,
        )
        .toArray();
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readToolCatalog };
