import type { ApplicationEntry } from '@rasm/macos-automation/application/catalog';
import type { ToolDeclaration } from '@rasm/macos-automation/interface/description';
import { Array, Effect, FileSystem, type HashMap, Option, Path, PathFilter, Record, Result, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Row = readonly [key: string, tool: HashMap.HashMap.Value<ToolDeclaration['tools']>];

// --- [CONSTANTS] -----------------------------------------------------------------------

const CATALOG = { locale: 'en', technique: 'tool_technique', pages: 'https://helpx.adobe.com/' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Catalog = Schema.fromJsonString(
    Schema.Struct({
        meta: Schema.Struct({ host: Schema.String }),
        items: Schema.Array(
            Schema.Struct({
                name: Schema.String,
                itemId: Schema.String,
                context: Schema.Struct({ trigger: Schema.optionalKey(Schema.String) }),
                cmHelpXDetail: Schema.Struct({ id: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
            }),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readCatalogs = Effect.fnUntraced(function* (product: Pick<ApplicationEntry, 'url' | 'urlSchemes'>) {
    const [path, files] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const root = path.join(yield* path.fromFileUrl(product.url), 'Contents', 'Required', 'UXP');
    const listed = yield* files.glob(PathFilter.select(`**/com.adobe.unifiedpanel/locale/${CATALOG.locale}/*/curatedContent.json`, { dot: true }), { root });
    const decoded = yield* Effect.forEach(listed, (file) => Effect.flatMap(files.readFileString(path.join(root, file)), Schema.decodeEffect(Catalog)));
    const served = Array.filter(decoded, ({ meta: { host } }) => Option.exists(product.urlSchemes, (schemes) => schemes.includes(`adobe+${host.toLowerCase()}`)));
    return Array.filterMap(
        Array.flatMap(served, ({ items }) => items),
        ({ name, itemId, context, cmHelpXDetail = [] }) => (context.trigger === CATALOG.technique ? Result.succeed<Row>([itemId, { label: name, ...Record.getSomes({ help: Option.map(Array.head(cmHelpXDetail), ({ id }) => new URL(`${id}.html`, CATALOG.pages).href) }) }]) : Result.failVoid),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readCatalogs };
