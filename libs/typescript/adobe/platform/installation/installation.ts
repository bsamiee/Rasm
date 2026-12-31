import { homedir } from 'node:os';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Installation } from '@rasm/macos-automation/application/installation';
import type { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Array, Cache, Cause, Context, Duration, Effect, Exit, FileSystem, Glob, HashMap, Layer, Option, Order, Path, PathFilter, pipe, Record, Result, Schema, String, Struct } from 'effect';
import { Url } from 'effect/http';
import { SqlClient, SqlSchema } from 'effect/sql';

// --- [VALUES] --------------------------------------------------------------------------

const BETA = /\bBeta\b/v;

const VersionOrder = Order.mapInput(Order.Array(Order.Number), (version: string) => {
    const parts = version.split('.').map(Number);
    return parts.slice(0, parts.findLastIndex((part) => part !== 0) + 1);
});

// --- [TYPES] ---------------------------------------------------------------------------

type Tools = Parameters<typeof InterfaceDescription.applyTools>[1]['tools'];

const Channel = Schema.Literals(['beta', 'release']);
const Application = Schema.Struct({ ...Installation.fields, product: Schema.String, channel: Schema.OptionFromOptionalKey(Channel) });

class AdobeInstallation extends Context.Service<AdobeInstallation>()('@rasm/adobe-installation/installation/AdobeInstallation', {
    make: Effect.fnUntraced(function* ({
        registry = '/Library/Application Support/Adobe/caps/hdpim.db',
        library = `${homedir()}/Library`,
        dictionaries = '/Library/Application Support/Adobe/Scripting Dictionaries CC',
    }: { readonly registry?: string | undefined; readonly library?: string | undefined; readonly dictionaries?: string | undefined } = {}) {
        const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const shippedTools = yield* Cache.makeWith(
            Effect.fnUntraced(function* ({ href, urlSchemes, locale }: { readonly href: string; readonly release: Option.Option<string>; readonly urlSchemes: Installation['urlSchemes']; readonly locale: string }) {
                const schemes = new Set(Option.getOrElse(urlSchemes, Array.empty).map(String.toLowerCase));
                const root = path.join(yield* path.fromFileUrl(new URL(href)), 'Contents', 'Required', 'UXP');
                const catalogFiles = yield* schemes.size === 0 ? Effect.succeed([]) : files.glob(PathFilter.select(`**/com.adobe.unifiedpanel/locale/${Glob.escape(locale)}/*/curatedContent.json`, { dot: true }), { root });
                const catalogs = yield* Effect.forEach(catalogFiles, (file) => files.readFileString(path.join(root, file)).pipe(Effect.flatMap(decodeCatalog)), { concurrency: 'unbounded' });
                const tools: Tools = HashMap.fromIterable(
                    catalogs
                        .values()
                        .filter(({ meta: { host } }) => schemes.has(String.toLowerCase(`adobe+${host}`)))
                        .flatMap(({ items }) => items)
                        .filter(({ context, itemId }) => context?.trigger === 'tool_technique' && itemId !== '')
                        .map(({ name, itemId, cmHelpXDetail: [detail] = [] }) => {
                            const page = Option.fromUndefinedOr(detail?.id).pipe(
                                Option.filter(String.isNonEmpty),
                                Option.flatMap((id) => Result.getSuccess(Url.fromString(`${id}.html`, 'https://helpx.adobe.com/'))),
                            );
                            return [itemId, { label: name, ...Record.getSomes({ help: Option.map(page, Struct.get('href')) }) }] as const;
                        }),
                );
                return tools;
            }),
            { capacity: Number.POSITIVE_INFINITY, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) },
        );
        return {
            identify: Effect.fn('AdobeInstallation.identify')(function* (installations: readonly Installation[]) {
                const rows = yield* findProducts().pipe(Effect.provide(SqliteNode.layer({ filename: registry, readonly: true })), Effect.when(files.exists(registry)));
                const registered = Record.fromIterableBy(Option.getOrElse(rows, Array.empty), Struct.get('executable'));
                const products = yield* Effect.forEach(
                    installations,
                    Effect.fnUntraced(function* (installation) {
                        const executable = yield* installation.executable.pipe(Option.map(path.fromFileUrl), Effect.transposeOption);
                        const row = Option.flatMap(executable, (key) => Record.get(registered, key));
                        return { ...installation, product: Option.match(row, { onNone: () => installation.identifier, onSome: Struct.get('product') }), channel: Option.map(row, Struct.get('channel')), build: Option.flatMap(row, Struct.get('build')).pipe(Option.orElse(() => installation.build)) };
                    }),
                );
                return pipe(
                    products,
                    Array.sort(Order.flip(Order.Struct({ channel: Order.mapInput(Order.Boolean, Option.contains('beta')), version: Option.makeOrder(VersionOrder), build: Option.makeOrder(VersionOrder) }))),
                    Array.groupBy(Struct.get('product')),
                    Record.values,
                    Array.sortWith((releases) => Array.headNonEmpty(releases).name, Order.String),
                    Array.flatten,
                );
            }),

            settings: Effect.fn('AdobeInstallation.settings')(function* (application: Pick<typeof Application.Type, 'url' | 'channel'>, pattern: string) {
                const name = path.basename(yield* path.fromFileUrl(application.url), '.app');
                const isBeta = Option.match(application.channel, { onNone: () => BETA.test(name), onSome: (channel) => channel === 'beta' });
                const root = path.join(library, 'Preferences');
                const entries = yield* files.glob(PathFilter.select([PathFilter.include(`${Glob.escape(name)} *Settings/${pattern}`, { dot: true }), PathFilter.exclude({ match: (entry) => !entry.includes('/') && BETA.test(entry) !== isBeta }, { directoryOnly: true })]), { root });
                return entries.map((entry) => path.join(root, entry));
            }),

            tools: Effect.fn('AdobeInstallation.tools')(function* (
                { url: { href }, urlSchemes, version, build }: Pick<Installation, 'url' | 'urlSchemes' | 'version' | 'build'>,
                { locale = 'en', overrides = [] }: { readonly locale?: string | undefined; readonly overrides?: readonly (readonly [id: string, tool: HashMap.HashMap.Value<Tools>])[] | undefined } = {},
            ) {
                const shipped = yield* Cache.get(shippedTools, { href, release: Option.firstSomeOf([build, version]), urlSchemes, locale });
                return { tools: Array.reduceRight(overrides, shipped, (tools, [id, tool]) => HashMap.modifyAt(tools, id, (current) => Option.some({ ...Option.getOrUndefined(current), ...tool }))) };
            }),

            dictionary: Effect.fn('AdobeInstallation.dictionary')(function* (application: string) {
                const releases = Array.filter(yield* files.readDirectory(dictionaries), String.startsWith(application));
                const newest = yield* Effect.fromOption(Option.map(Option.liftPredicate(releases, Array.isArrayNonEmpty), Array.max(Order.String)), () => new Cause.NoSuchElementError(`No scripting dictionary of ${application} under ${dictionaries}: a release installs one, a beta does not`));
                return yield* files.readFileString(path.join(dictionaries, newest, 'omv.xml'));
            }),

            logs: Effect.fn('AdobeInstallation.logs')(function* ({ name, version }: Pick<Installation, 'name' | 'version'>) {
                const root = path.join(library, 'Logs', 'Adobe');
                const entries = yield* files.readDirectory(root).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
                const nameWords = wordsOf(name);
                const matches = entries.filter((entry) => {
                    const words = wordsOf(entry);
                    return words.size > 0 && words.isSubsetOf(nameWords);
                });
                const releaseFolders = [...Array.map(Option.toArray(version), (release) => release.split('.', 2).join('.')), ''];
                const candidates = Array.match(matches, {
                    onEmpty: Array.empty<string>,
                    onNonEmpty: (folders) => {
                        const folder = Array.max(folders, Order.mapInput(Order.Number, String.length));
                        return releaseFolders.map((release) => path.join(root, folder, release));
                    },
                });
                const folder = yield* Effect.findFirst(candidates, files.exists);
                return yield* folder.pipe(Option.map(path.toFileUrl), Effect.transposeOption, Effect.map(Option.map((url) => ({ url, glob: 'UXPLogs_*.log' }))));
            }),
        };
    }),
}) {
    static readonly Application = Application;
    static readonly VersionOrder = VersionOrder;

    static readonly layer = (options?: Parameters<typeof AdobeInstallation.make>[0]) => Layer.effect(AdobeInstallation, AdobeInstallation.make(options));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCatalog = Schema.decodeEffect(
    Schema.fromJsonString(
        Schema.Struct({
            meta: Schema.Struct({ host: Schema.String }),
            items: Schema.Array(Schema.Struct({ name: Schema.String, itemId: Schema.String, context: Schema.optionalKey(Schema.Struct({ trigger: Schema.optionalKey(Schema.String) })), cmHelpXDetail: Schema.Struct({ id: Schema.String }).pipe(Schema.Array, Schema.optionalKey) })),
        }),
    ),
);

const findProducts = SqlSchema.findAll({
    Request: Schema.Void,
    Result: Schema.Struct({ product: Schema.String, channel: Channel, executable: Schema.String, build: Schema.OptionFromNullOr(Schema.String) }),
    execute: () =>
        SqlClient.SqlClient.use(
            (sql) => sql`SELECT
                substr(SAPCode, 1, length(SAPCode) - length(suffix)) AS product,
                CASE WHEN suffix = '' THEN 'release' ELSE 'beta' END AS channel,
                build,
                rtrim(directory, '/') || substr(launch, instr(launch, '/')) AS executable
            FROM (SELECT SAPCode, CASE WHEN SAPCode GLOB '?*BETA' THEN 'BETA' ELSE '' END AS suffix,
            MAX(Value) FILTER (WHERE Key = 'InstallDir') AS directory,
            MAX(Value) FILTER (WHERE Key = 'AppLaunch') AS launch,
            NULLIF(MAX(Value) FILTER (WHERE Key = 'BuildVersion'), '') AS build
            FROM product_installation_info JOIN product_installation_meta_info USING (SAPCode, ProductVersion, ProcessorFamily)
            GROUP BY SAPCode, ProductVersion, ProcessorFamily)
            WHERE length(SAPCode) > 0 AND length(directory) > 0 AND instr(launch, '/') > 0`,
        ),
});

const wordsOf = (text: string) => new Set(text.match(/[\p{L}\p{N}]+/gv));

// --- [EXPORTS] -------------------------------------------------------------------------

export { AdobeInstallation };
