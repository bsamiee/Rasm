import { sqliteNodeEngine } from '@rasm/database/sqlite-node';
import type { ApplicationEntry } from '@rasm/macos-automation/application/catalog';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Array, Context, Effect, FileSystem, Option, Order, Path, Record, Result, Schema, Struct } from 'effect';
import { SqlClient, SqlSchema } from 'effect/sql';

// --- [SERVICES] ------------------------------------------------------------------------

class ProductRegistry extends Context.Service<ProductRegistry, string>()('@rasm/adobe-installation/registry.node/ProductRegistry') {
    static readonly VersionOrder: Order.Order<string> = Order.mapInput(Array.makeOrder(Order.Number), (version: string) => version.split('.').map(Number));
    static readonly #forms: Order.Order<Pick<ApplicationEntry, 'channel' | 'version' | 'build'>> = Order.flip(
        Order.Struct({
            channel: Order.mapInput(Order.Boolean, (channel: ApplicationEntry['channel']) => Option.contains(channel, 'beta')),
            version: Option.makeOrder(ProductRegistry.VersionOrder),
            build: Option.makeOrder(ProductRegistry.VersionOrder),
        }),
    );
    static readonly fromInstallations = Effect.fnUntraced(function* (offered: readonly Installation[]) {
        const [files, path, registry] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ProductRegistry]);
        const rows = yield* findProducts(undefined).pipe(Effect.provide(sqliteNodeEngine({ filename: registry, readonly: true })), Effect.when(files.exists(registry)), Effect.map(Option.getOrElse(Array.empty)));
        const registered = Record.fromIterableBy(rows, Struct.get('executable'));
        const listed = yield* Effect.filterMapEffect(
            offered,
            Effect.fnUntraced(function* (installation) {
                const at = yield* Effect.transposeOption(Option.map(installation.executable, path.fromFileUrl));
                const row = Option.flatMap(at, (key) => Record.get(registered, key));
                return Option.isNone(installation.version)
                    ? Result.failVoid
                    : Result.succeed<typeof ApplicationEntry.Offer.Type>({
                          ...installation,
                          product: Option.match(row, { onNone: () => installation.identifier, onSome: ({ code: [product] }) => product }),
                          channel: Option.map(row, ({ code: [, channel] }) => channel),
                          build: Option.orElse(Option.flatMap(row, Struct.get('build')), () => installation.build),
                      });
            }),
        );
        const grouped = Record.values(Array.groupBy(Array.sort(listed, ProductRegistry.#forms), Struct.get('product')));
        return Array.flatten(Array.sortWith(grouped, (forms) => Array.headNonEmpty(forms).name, Order.String));
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const findProducts = SqlSchema.findAll({
    Request: Schema.Void,
    Result: Schema.Struct({
        code: Schema.Union([Schema.TemplateLiteralParser([Schema.String, Schema.Literal('BETA').transform('beta')]), Schema.TemplateLiteralParser([Schema.String, Schema.Literal('').transform('release')])]),
        executable: Schema.String,
        build: Schema.OptionFromNullOr(Schema.String),
    }),
    execute: () =>
        SqlClient.SqlClient.use(
            (sql) => sql`SELECT SAPCode AS code, build, directory || substr(launch, instr(launch, '/')) AS executable
            FROM (SELECT SAPCode,
            MAX(Value) FILTER (WHERE Key = 'InstallDir') AS directory,
            MAX(Value) FILTER (WHERE Key = 'AppLaunch') AS launch,
            MAX(Value) FILTER (WHERE Key = 'BuildVersion') AS build
            FROM product_installation_info JOIN product_installation_meta_info USING (SAPCode, ProductVersion, ProcessorFamily)
            GROUP BY SAPCode, ProductVersion, ProcessorFamily)
            WHERE instr(launch, '/') > 0`,
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProductRegistry };
