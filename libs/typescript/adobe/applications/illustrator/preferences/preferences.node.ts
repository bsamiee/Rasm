import { PreferencesFolder } from '@rasm/adobe-installation/preferences';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Effect, FileSystem, Formatter, Function, Option, Path, Record, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Value = string | { readonly [name: string]: Value };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ESCAPED = /\\(?<escaped>.)/gu;
const TOKEN = /\/(?<name>(?:\\.|[^\s\\/{}[\]<>])*)|(?<open>\{)|(?<close>\})|\[\s*\d+(?<bytes>[\da-f\s]*)\]|<\s*\d+(?<bytes>[\da-f\s]*)>|\((?<text>(?:\\.|[^\\)])*)\)|(?<word>[^\s/{}[\]()<>]+)/giu;

// --- [MODELS] --------------------------------------------------------------------------

const Dictionary = Schema.String.pipe(
    Schema.decodeTo(Schema.Unknown, {
        decode: SchemaGetter.transformEffect((text: string) => Effect.try({ try: () => entries(text.matchAll(TOKEN)), catch: (cause) => new SchemaIssue.InvalidValue({ message: `Expected an Illustrator dictionary: ${Formatter.format(cause)}` }, text) })),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const Prefs = Dictionary.pipe(
    Schema.decodeTo(
        Schema.Struct({
            plugin: Schema.Struct({
                KBSCShortcutFile: Schema.optionalKey(Schema.Struct({ IsPreset: Schema.Literals(['1', '0']).transform([true, false]), FileName: Schema.StringFromHex })),
                AIMCPServer: Schema.optionalKey(Schema.Struct({ AuthToken: Schema.StringFromHex })),
            }),
        }),
    ),
);
const RunConfig = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown));

// --- [OPERATIONS] ----------------------------------------------------------------------

const entries = (tokens: Iterator<RegExpExecArray, undefined>): Readonly<Record<string, Value>> => Record.fromEntries(Iterator.from({ next: () => pair(tokens) }));
const pair = (tokens: Iterator<RegExpExecArray, undefined>): IteratorResult<readonly [string, Value], undefined> => {
    const head = tokens.next().value;
    const name = head?.groups?.['name'];
    const value = name === undefined ? undefined : tokens.next().value?.groups;
    if (head === undefined || head.groups?.['close'] !== undefined) {
        return { done: true, value: undefined };
    }
    if (name === undefined || value === undefined) {
        throw new SyntaxError(`${head[0]} stands where a /name and its value belong`);
    }
    return { done: false, value: [name.replaceAll(ESCAPED, '$<escaped>'), value['open'] === undefined ? (value['bytes']?.replaceAll(/\s/gu, '') ?? (value['text'] ?? value['name'])?.replaceAll(ESCAPED, '$<escaped>') ?? value['word'] ?? '') : entries(tokens)] };
};
const readPreferences = Effect.fnUntraced(function* (product: Parameters<typeof PreferencesFolder.files>[0] & Pick<Installation, 'version'>) {
    const [path, files] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const ran = Option.match(product.version, { onNone: () => Function.constFalse, onSome: (version) => Record.has(version) });
    const configs = yield* Effect.filter(yield* PreferencesFolder.files(product, '*/.runConfig'), (file) => files.readFileString(file).pipe(Effect.flatMap(Schema.decodeEffect(RunConfig)), Effect.map(ran)));
    return yield* Effect.forEach(configs, (file) => files.readFileString(path.join(path.dirname(file), 'Adobe Illustrator Prefs')).pipe(Effect.flatMap(Schema.decodeEffect(Prefs)), Effect.map(Struct.assign({ folder: path.dirname(file) }))));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dictionary, readPreferences };
