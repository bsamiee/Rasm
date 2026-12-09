import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Array, Context, Effect, FileSystem, Option, Order, Path, pipe, Record, Schema, Struct } from 'effect';
import { SqlClient, SqlSchema } from 'effect/sql';

// --- [SERVICES] ------------------------------------------------------------------------

class ProductRegistry extends Context.Service<ProductRegistry, string>()('@rasm/adobe-installation/product-registry/ProductRegistry') {
    static readonly Channel = Schema.Literals(['beta', 'release']);
    static readonly VersionOrder = Order.make<string>(
        (left, right) =>
            Iterator.zip([left.split('.').values().map(Number), right.split('.').values().map(Number)], { mode: 'longest', padding: [0, 0] })
                .map(([a, b]) => Order.Number(a, b))
                .find((ordering) => ordering !== 0) ?? 0,
    );
    static readonly fromInstallations = Effect.fnUntraced(function* (offered: readonly Installation[]) {
        const [files, path, registry] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ProductRegistry]);
        const rows = yield* findProducts().pipe(Effect.provide(SqliteNode.layer({ filename: registry, readonly: true })), Effect.when(files.exists(registry)));
        const registered = rows.pipe(Option.toArray, Array.flatten, Record.fromIterableBy(Struct.get('executable')));
        const listed = yield* Effect.forEach(
            offered.filter(({ version }) => Option.isSome(version)),
            Effect.fnUntraced(function* (installation) {
                const executable = yield* installation.executable.pipe(Option.map(path.fromFileUrl), Effect.transposeOption);
                const row = Option.flatMap(executable, (key) => Record.get(registered, key));
                return {
                    ...installation,
                    product: Option.match(row, { onNone: () => installation.identifier, onSome: Struct.get('product') }),
                    channel: Option.map(row, Struct.get('channel')),
                    build: Option.flatMap(row, Struct.get('build')).pipe(Option.orElse(() => installation.build)),
                };
            }),
        );
        return pipe(
            listed,
            Array.sort(
                Order.flip(
                    Order.Struct({
                        channel: Order.mapInput(Order.Boolean, Option.contains('beta')),
                        version: Option.makeOrder(ProductRegistry.VersionOrder),
                        build: Option.makeOrder(ProductRegistry.VersionOrder),
                    }),
                ),
            ),
            Array.groupBy(Struct.get('product')),
            Record.values,
            Array.sortWith((forms) => Array.headNonEmpty(forms).name, Order.String),
            Array.flatten,
        );
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const findProducts = SqlSchema.findAll({
    Request: Schema.Void,
    Result: Schema.Struct({ product: Schema.String, channel: ProductRegistry.Channel, executable: Schema.String, build: Schema.OptionFromNullOr(Schema.String) }),
    execute: () =>
        SqlClient.SqlClient.use(
            (sql) => sql`SELECT
                CASE WHEN SAPCode GLOB '?*BETA' THEN substr(SAPCode, 1, length(SAPCode) - 4) ELSE SAPCode END AS product,
                CASE WHEN SAPCode GLOB '?*BETA' THEN 'beta' ELSE 'release' END AS channel,
                build,
                rtrim(directory, '/') || substr(launch, instr(launch, '/')) AS executable
            FROM (SELECT SAPCode,
            MAX(Value) FILTER (WHERE Key = 'InstallDir') AS directory,
            MAX(Value) FILTER (WHERE Key = 'AppLaunch') AS launch,
            NULLIF(MAX(Value) FILTER (WHERE Key = 'BuildVersion'), '') AS build
            FROM product_installation_info JOIN product_installation_meta_info USING (SAPCode, ProductVersion, ProcessorFamily)
            GROUP BY SAPCode, ProductVersion, ProcessorFamily)
            WHERE length(SAPCode) > 0 AND length(directory) > 0 AND instr(launch, '/') > 0`,
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProductRegistry };
