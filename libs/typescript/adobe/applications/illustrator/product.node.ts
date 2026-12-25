import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import type { AdobeProduct } from '@rasm/adobe-installation/product';
import { extendScriptDeclarations } from '@rasm/extendscript/declarations';
import { ExtendScript } from '@rasm/extendscript/script';
import type { ScriptRuntime } from '@rasm/extendscript/script-runtime.es5';
import { Shortcut } from '@rasm/macos-automation/interface/shortcut';
import { SearchError } from '@rasm/search/errors';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Array, Effect, FileSystem, Match, Number, Option, Path, Record, Schema, SchemaGetter, Struct } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { Dictionary } from '#/dictionary.node';
import { readIllustratorPreferences } from '#/preferences.node';

// --- [VALUES] --------------------------------------------------------------------------

const MODIFIERS = { shift: 32, command: 64, option: 128 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const ServerToken = Schema.Struct({ plugin: Schema.Struct({ AIMCPServer: Schema.optionalKey(Schema.Struct({ AuthToken: Schema.StringFromHex })) }) });
const ShortcutChoice = Schema.Struct({ plugin: Schema.Struct({ KBSCShortcutFile: Schema.Struct({ IsPreset: Schema.Literals(['1', '0']).transform([true, false]), FileName: Schema.StringFromHex }).pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed({ IsPreset: true, FileName: 'Illustrator Defaults' }))) }) });
const CodeUnit = Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Natural.check(Schema.isLessThanOrEqualTo(0xff_ff))));
const ShortcutEntry = Schema.Struct({ Modifiers: CodeUnit, Key: CodeUnit }).pipe(
    Schema.decodeTo(Schema.Struct({ shortcut: Schema.optionalKey(Shortcut) }), {
        decode: SchemaGetter.transform(({ Modifiers: bits, Key: code }) => {
            const modifiers = Struct.keys(MODIFIERS).filter((name) => (bits & MODIFIERS[name]) !== 0);
            const key = Number.sumAll(Array.map(modifiers, (name) => MODIFIERS[name])) === bits ? nameKey(code) : Option.none();
            return Record.getSomes({ shortcut: Option.map(key, (name) => ({ key: name, modifiers })) });
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const nameKey = Match.type<number>().pipe(
    Match.when(9, () => 'tab'),
    Match.when(Number.between({ minimum: 14, maximum: 25 }), (code) => `f${code - 13}`),
    Match.when(Number.between({ minimum: 0xf7_04, maximum: 0xf7_17 }), (code) => `f${code - 0xf7_03}`),
    Match.when(
        (code) => /\P{C}/v.test(String.fromCodePoint(code)),
        (code) => String.fromCodePoint(code).toLowerCase(),
    ),
    Match.option,
);
const decodeShortcuts = Schema.decodeEffect(Dictionary.pipe(Schema.decodeTo(Schema.Struct({ Tools: Schema.Record(Schema.String, ShortcutEntry) }))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const IllustratorProduct = {
    code: UxpManifest.hosts.AI.product,
    declarations: () => AdobeInstallation.use(({ dictionary }) => Effect.flatMap(dictionary('Illustrator'), (omv) => extendScriptDeclarations(omv))),
    tools: Effect.fnUntraced(function* (application: Pick<typeof AdobeInstallation.Application.Type, 'url' | 'urlSchemes' | 'version' | 'build' | 'channel'>) {
        const [path, files, { tools }, choices] = yield* Effect.all([Path.Path, FileSystem.FileSystem, AdobeInstallation, readIllustratorPreferences(application, ShortcutChoice)]);
        const presets = path.join(path.dirname(yield* path.fromFileUrl(application.url)), 'Presets.localized');
        const setFiles = choices.map(({ folder, preferences: { plugin } }) => path.join(plugin.KBSCShortcutFile.IsPreset ? path.join(presets, path.basename(folder), 'Keyboard Shortcuts') : folder, `${plugin.KBSCShortcutFile.FileName}.kys`));
        const sets = yield* Effect.filter(setFiles, (file) => files.exists(file));
        const shortcutSets = yield* Effect.forEach(sets, (file) => Effect.flatMap(files.readFileString(file), decodeShortcuts));
        return yield* tools(application, { overrides: Array.flatMap(shortcutSets, ({ Tools }) => Record.toEntries(Tools)) });
    }),
    script: {
        compiler: new ExtendScript({ runBody: ({ app, UserInteractionLevel }: { readonly app: object; readonly UserInteractionLevel: { readonly DONTDISPLAYALERTS: unknown } }, body, runtime: typeof ScriptRuntime) => runtime.preserve(app, { userInteractionLevel: UserInteractionLevel.DONTDISPLAYALERTS }, body) }),
    },
    server: {
        hosts: Array.map(Array.range(18_412, 18_422), (port) => Host.hostPortUnsafe(NetAddress.ipv4Loopback, port)),
        path: 'v1/mcp',
        headers: (application: Pick<typeof AdobeInstallation.Application.Type, 'url' | 'name' | 'channel' | 'version'>) =>
            readIllustratorPreferences(application, ServerToken).pipe(
                Effect.flatMap((folders) =>
                    Effect.fromOption(
                        Array.findFirst(folders, ({ preferences: { plugin } }) => Option.fromUndefinedOr(plugin.AIMCPServer?.AuthToken)),
                        SearchError.from({ _tag: 'Missing' }, `MCP server token in the preferences of ${application.name}`),
                    ),
                ),
                Effect.map((token) => ({ authorization: `Bearer ${token}` })),
            ),
    },
} as const satisfies AdobeProduct;

// --- [EXPORTS] -------------------------------------------------------------------------

export { IllustratorProduct };
