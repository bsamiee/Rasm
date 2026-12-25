import { ElementShortcut } from '@rasm/macos-automation/interface/element';
import { Array, Effect, FileSystem, Match, Number, Path, Record, Schema, SchemaGetter, Struct } from 'effect';
import { Dictionary } from '#/dictionary.node';
import { readPreferences } from '#/preferences.node';

// --- [VALUES] --------------------------------------------------------------------------

const MODIFIERS = { shift: 32, command: 64, option: 128 } as const;
const KEYS = { tab: 9, functions: 13 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Code = Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Int));
const Binding = Schema.Struct({ Modifiers: Code.check(Schema.makeFilter((bits) => (bits & ~Number.sumAll(Record.values(MODIFIERS))) === 0, { expected: 'Shift, Command, and Option modifier bits' })), Key: Code }).pipe(
    Schema.decodeTo(Schema.Struct({ shortcut: Schema.optionalKey(ElementShortcut) }), {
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

const readIllustratorShortcuts = Effect.fnUntraced(function* (product: Parameters<typeof readPreferences>[0]) {
    const [path, files, held] = yield* Effect.all([Path.Path, FileSystem.FileSystem, readPreferences(product)]);
    const presets = path.join(path.dirname(yield* path.fromFileUrl(product.url)), 'Presets.localized');
    const chosen = Array.flatMap(held, ({ folder, plugin }) => Array.map(Array.fromNullishOr(plugin.KBSCShortcutFile), ({ IsPreset, FileName }) => path.join(IsPreset ? path.join(presets, path.basename(folder), 'Keyboard Shortcuts') : folder, `${FileName}.kys`)));
    const sets = yield* Effect.filter(chosen, (file) => files.exists(file));
    const decoded = yield* Effect.forEach(sets, (file) => Effect.flatMap(files.readFileString(file), decodeShortcuts));
    return { rows: Array.flatMap(decoded, ({ Tools }) => Record.toEntries(Tools)) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readIllustratorShortcuts };
