import type { Installation } from '@rasm/macos-automation/application/installation';
import { Array, Effect, FileSystem, Option, Path, PathFilter, Schema, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CURATED_CONTENT = PathFilter.select('**/com.adobe.unifiedpanel/locale/en/*/curatedContent.json', { dot: true });

// --- [MODELS] --------------------------------------------------------------------------

const Catalog = Schema.fromJsonString(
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
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readToolCatalog = Effect.fnUntraced(function* (product: Pick<Installation, 'url' | 'urlSchemes'>) {
    const schemes = new Set(Option.getOrElse(product.urlSchemes, Array.empty).values().map(String.toLowerCase));
    if (schemes.size === 0) {
        return [];
    }
    const [path, files] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const root = path.join(yield* path.fromFileUrl(product.url), 'Contents', 'Required', 'UXP');
    const listed = yield* files.glob(CURATED_CONTENT, { root });
    const decoded = yield* Effect.forEach(listed, (file) => files.readFileString(path.join(root, file)).pipe(Effect.flatMap(Schema.decodeEffect(Catalog))), { concurrency: 'unbounded' });
    return decoded
        .values()
        .filter(({ meta: { host } }) => schemes.has(String.toLowerCase(`adobe+${host}`)))
        .flatMap(({ items }) => items)
        .filter(({ context, itemId }) => context?.trigger === 'tool_technique' && itemId !== '')
        .map(({ name, itemId, cmHelpXDetail: [detail] = [] }) => [itemId, { label: name, ...(detail === undefined || detail.id === '' ? {} : { help: new URL(`${detail.id}.html`, 'https://helpx.adobe.com/').href }) }] as const)
        .toArray();
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readToolCatalog };
