import { ElementShortcut } from '@rasm/macos-automation/interface/element';
import { Array, Effect, FileSystem, Match, Option, Path, Record, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { Dictionary } from '#/dictionary.node';
import { readPreferences } from '#/preferences.node';

// --- [VALUES] --------------------------------------------------------------------------

const KEYS = { modifiers: { shift: 32, command: 64, option: 128 }, tab: 9, functions: 13 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Key = Schema.Struct({ Modifiers: Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Int)), Key: Schema.FiniteFromString.pipe(Schema.decodeTo(Schema.Int)) }).pipe(
    Schema.decodeTo(Schema.Struct({ shortcut: Schema.optionalKey(ElementShortcut) }), {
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
                Match.orElse(() => Option.match(stated, { onNone: () => Effect.fail(new SchemaIssue.InvalidValue({ expected: 'Tab, a function key, or a printable character code' }, code)), onSome: (key) => Effect.succeed({ shortcut: { key, modifiers: held } }) })),
            );
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeKey = Schema.decodeOption(ElementShortcut.fields.key);
const decodeShortcuts = Schema.decodeEffect(Dictionary.pipe(Schema.decodeTo(Schema.Struct({ Tools: Schema.Record(Schema.String, Key) }))));

const readIllustratorShortcuts = Effect.fnUntraced(function* (product: Parameters<typeof readPreferences>[0]) {
    const [path, files] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const install = path.dirname(yield* path.fromFileUrl(product.url));
    const chosen = Array.flatMap(yield* readPreferences(product), ({ folder, plugin }) => Array.map(Array.fromNullishOr(plugin.KBSCShortcutFile), ({ IsPreset, FileName }) => path.join(IsPreset ? path.join(install, 'Presets.localized', path.basename(folder), 'Keyboard Shortcuts') : folder, `${FileName}.kys`)));
    const sets = yield* Effect.filter(chosen, (file) => files.exists(file));
    const decoded = yield* Effect.forEach(sets, (file) => Effect.flatMap(files.readFileString(file), decodeShortcuts));
    return { rows: Array.flatMap(decoded, ({ Tools }) => Record.toEntries(Tools)) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readIllustratorShortcuts };
