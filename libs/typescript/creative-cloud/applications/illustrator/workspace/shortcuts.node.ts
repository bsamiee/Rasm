import type { InstalledProduct } from '@rasm/creative-cloud-installation/registry.node';
import { Element } from '@rasm/macos-automation/element';
import type { ToolDeclaration } from '@rasm/macos-automation/interface/description';
import { Array, Effect, FileSystem, type HashMap, Match, Option, Path, Record, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { Dictionary, readPreferences } from '#/preferences/preferences.node';

// --- [TYPES] ---------------------------------------------------------------------------

type Row = readonly [key: string, tool: HashMap.HashMap.Value<ToolDeclaration['tools']>];

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEYS = { modifiers: { shift: 32, command: 64, option: 128 }, tab: 9, functions: 13 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const decodeKey = Schema.decodeOption(Element.Shortcut.fields.key);
const Key = Schema.Struct({ Modifiers: Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Int)), Key: Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Int)) }).pipe(
    Schema.decodeTo(Schema.Struct({ shortcut: Schema.optionalKey(Element.Shortcut) }), {
        decode: SchemaGetter.transformEffect(({ Modifiers, Key: code }: { readonly Modifiers: number; readonly Key: number }) => {
            const held = Record.keys(Record.filter(KEYS.modifiers, (bit) => (Modifiers & bit) !== 0));
            const unread = Modifiers & ~Array.reduce(Record.values(KEYS.modifiers), 0, (mask, bit) => mask | bit);
            const stated = Match.value(code).pipe(
                Match.when(KEYS.tab, () => 'tab'),
                Match.when(
                    (each) => each >= 0x20 && each < 0x7f,
                    (each) => String.fromCodePoint(each).toLowerCase(),
                ),
                Match.orElse((each) => `f${each - KEYS.functions}`),
                decodeKey,
            );
            return Match.value({ code, unread }).pipe(
                Match.when({ unread: (bits) => bits !== 0 }, () => Effect.fail(new SchemaIssue.InvalidValue({ expected: 'Shift, Command, and Option modifier bits' }, Modifiers))),
                Match.when({ code: 0 }, () => Effect.succeed({})),
                Match.orElse(() => Effect.mapError(Effect.fromOption(Option.map(stated, (step) => ({ shortcut: { key: step, modifiers: held } }))), () => new SchemaIssue.InvalidValue({ expected: 'Tab, a function key, or a printable character code' }, code))),
            );
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const ShortcutSet = Dictionary.pipe(Schema.decodeTo(Schema.Struct({ Tools: Schema.Record(Schema.String, Key) })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readShortcuts = Effect.fnUntraced(function* (product: Pick<InstalledProduct, 'url' | 'channel' | 'version'>) {
    const [path, files] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const install = path.dirname(yield* path.fromFileUrl(product.url));
    const chosen = Array.flatMap(yield* readPreferences(product), ({ folder, plugin }) =>
        Option.toArray(Option.map(Option.fromUndefinedOr(plugin.KBSCShortcutFile), ({ IsPreset, FileName }) => path.join(IsPreset ? path.join(install, 'Presets.localized', path.basename(folder), 'Keyboard Shortcuts') : folder, `${FileName}.kys`))),
    );
    const sets = yield* Effect.filter(chosen, (file) => files.exists(file));
    const decoded = yield* Effect.forEach(sets, (file) => Effect.flatMap(files.readFileString(file), Schema.decodeEffect(ShortcutSet)));
    return { rows: Array.flatMap(decoded, ({ Tools }): readonly Row[] => Record.toEntries(Tools)), toolbar: Array.empty<readonly string[]>() };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readShortcuts };
