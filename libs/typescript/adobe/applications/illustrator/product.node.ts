import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import type { AdobeProduct } from '@rasm/adobe-installation/product';
import { ExtendScriptDeclarations } from '@rasm/extendscript/declarations';
import type { ExtendScriptHost } from '@rasm/extendscript/host.es5';
import { ExtendScript } from '@rasm/extendscript/script';
import { Shortcut } from '@rasm/macos-automation/interface/shortcut';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { SearchError } from '@rasm/search/errors';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Array, Effect, FileSystem, Match, Number, Option, Path, Record, Schema, SchemaGetter, Struct } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { Dictionary } from '#/dictionary.node';
import { readPreferences } from '#/preferences.node';

// --- [VALUES] --------------------------------------------------------------------------

const MODIFIERS = { shift: 32, command: 64, option: 128 } as const;
const KEYS = { tab: 9, functions: 13 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Code = Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Int));
const Binding = Schema.Struct({ Modifiers: Code.check(Schema.makeFilter((bits) => (bits & ~Number.sumAll(Record.values(MODIFIERS))) === 0, { expected: 'Shift, Command, and Option modifier bits' })), Key: Code }).pipe(
    Schema.decodeTo(Schema.Struct({ shortcut: Schema.optionalKey(Shortcut) }), {
        decode: SchemaGetter.transform(({ Modifiers: bits, Key: code }) => (code === 0 ? {} : { shortcut: { key: nameKey(code), modifiers: Struct.keys(MODIFIERS).filter((name) => (bits & MODIFIERS[name]) !== 0) } })),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const nameKey = Match.type<number>().pipe(
    Match.when(Match.is(KEYS.tab), () => 'tab'),
    Match.when(Number.between({ minimum: 0x20, maximum: 0x7e }), (code) => String.fromCodePoint(code).toLowerCase()),
    Match.orElse((code) => `f${code - KEYS.functions}`),
);
const decodeShortcuts = Schema.decodeEffect(Dictionary.pipe(Schema.decodeTo(Schema.Struct({ Tools: Schema.Record(Schema.String, Binding) }))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const IllustratorProduct = {
    code: UxpManifest.hosts.AI.product,
    declarations: Effect.fnUntraced(function* () {
        const [{ dictionary }, { load }] = yield* Effect.all([AdobeInstallation, TypeScriptDeclarations]);
        return yield* ExtendScriptDeclarations.read(yield* dictionary('Illustrator'), yield* load(ExtendScriptDeclarations.core));
    }),
    tools: Effect.fnUntraced(function* (application: Pick<typeof AdobeInstallation.Application.Type, 'url' | 'urlSchemes' | 'version' | 'build' | 'channel'>) {
        const [path, files, { tools }, held] = yield* Effect.all([Path.Path, FileSystem.FileSystem, AdobeInstallation, readPreferences(application)]);
        const presets = path.join(path.dirname(yield* path.fromFileUrl(application.url)), 'Presets.localized');
        const chosen = Array.flatMap(held, ({ folder, plugin }) => Array.map(Array.fromNullishOr(plugin.KBSCShortcutFile), ({ IsPreset, FileName }) => path.join(IsPreset ? path.join(presets, path.basename(folder), 'Keyboard Shortcuts') : folder, `${FileName}.kys`)));
        const sets = yield* Effect.filter(chosen, (file) => files.exists(file));
        const decoded = yield* Effect.forEach(sets, (file) => Effect.flatMap(files.readFileString(file), decodeShortcuts));
        return yield* tools(application, { stated: Array.flatMap(decoded, ({ Tools }) => Record.toEntries(Tools)) });
    }),
    script: { engine: new ExtendScript({ around: ({ app, UserInteractionLevel }: { readonly app: object; readonly UserInteractionLevel: { readonly DONTDISPLAYALERTS: unknown } }, body, host: typeof ExtendScriptHost) => host.preserve(app, { userInteractionLevel: UserInteractionLevel.DONTDISPLAYALERTS }, body) }) },
    server: {
        hosts: Array.map(Array.range(18_412, 18_422), (port) => Host.hostPortUnsafe(NetAddress.ipv4Loopback, port)),
        path: 'v1/mcp',
        headers: (application: Pick<typeof AdobeInstallation.Application.Type, 'url' | 'name' | 'channel' | 'version'>) =>
            readPreferences(application).pipe(
                Effect.flatMap((held) =>
                    Effect.fromOption(
                        Array.findFirst(held, ({ plugin }) => Option.fromUndefinedOr(plugin.AIMCPServer?.AuthToken)),
                        SearchError.from({ _tag: 'Missing' }, `MCP server token in the preferences of ${application.name}`),
                    ),
                ),
                Effect.map((token) => ({ authorization: `Bearer ${token}` })),
            ),
    },
} as const satisfies AdobeProduct;

// --- [EXPORTS] -------------------------------------------------------------------------

export { IllustratorProduct };
