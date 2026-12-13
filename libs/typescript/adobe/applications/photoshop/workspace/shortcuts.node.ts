import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import { ShortcutNotation } from '@rasm/adobe-installation/shortcut-notation';
import { readVersionAndDescriptor } from 'ag-psd/dist/descriptor.js';
import { createReader, readSignature, readUint16 } from 'ag-psd/dist/psdReader.js';
import { Array, Effect, FileSystem, Formatter, Option, Record, Schema, SchemaGetter, SchemaIssue, Stream } from 'effect';
import { Xml } from 'effect/encoding';

// --- [MODELS] --------------------------------------------------------------------------

const CharId = Schema.Int.pipe(
    Schema.decodeTo(Schema.String, {
        decode: SchemaGetter.transform((code: number) => `$${String.fromCodePoint(...Array.map([24, 16, 8, 0], (shift) => (code >>> shift) & 0xff))}`),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const decodeShortcuts = Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ attributes: Schema.Struct({ name: Schema.String, key: Schema.FiniteFromString.pipe(Schema.decodeTo(CharId)) }), children: Schema.Array(ShortcutNotation) })));
const Toolbar = Schema.Uint8Array.pipe(
    Schema.decodeTo(Schema.Unknown, {
        decode: SchemaGetter.transformEffect((bytes: Uint8Array) =>
            Effect.try({
                try: () => {
                    const reader = createReader(bytes.buffer, bytes.byteOffset, bytes.byteLength);
                    const signature = readSignature(reader);
                    readUint16(reader);
                    const descriptor: unknown = readVersionAndDescriptor(reader);
                    return { signature, descriptor };
                },
                catch: (cause) => new SchemaIssue.InvalidValue({ message: `Photoshop settings descriptor: ${Formatter.format(cause)}` }, bytes),
            }),
        ),
        encode: SchemaGetter.forbiddenEncoding,
    }),
    Schema.decodeTo(Schema.Struct({ signature: Schema.Literal('8BPF'), descriptor: Schema.Struct({ tlst: Schema.Struct({ toolKey: CharId }).pipe(Schema.Array, Schema.Array) }) })),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeToolbar = Schema.decodeEffect(Toolbar);
const readPhotoshopShortcuts = Effect.fnUntraced(function* (product: Parameters<typeof PreferencesFolder.findFiles>[0]) {
    const files = yield* FileSystem.FileSystem;
    const [sets, toolbars] = yield* Effect.all([PreferencesFolder.findFiles(product, 'Keyboard Shortcuts.psp'), PreferencesFolder.findFiles(product, 'Toolbar Customization.psp')]);
    const listed = yield* Effect.forEach(sets, (file) => files.stream(file).pipe(Stream.pipeThroughChannel(Xml.decode()), Stream.pipeThroughChannel(Xml.elements(['photoshop-keyboard-shortcuts', 'tool'])), Stream.runCollect));
    const tools = yield* decodeShortcuts(Array.filter(Array.flatten(listed), ({ attributes }) => Record.has(attributes, 'key')));
    const groups = yield* Effect.forEach(toolbars, (file) => Effect.flatMap(files.readFile(file), decodeToolbar));
    return {
        rows: Array.map(tools, ({ attributes: { name, key }, children }) => {
            const shortcut = Option.getOrUndefined(Array.head(children));
            return [key, { label: name, ...(shortcut === undefined ? {} : { shortcut }) }] as const;
        }),
        toolbar: Array.flatMap(groups, ({ descriptor }) =>
            Array.map(
                descriptor.tlst,
                Array.map(({ toolKey }) => toolKey),
            ),
        ),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readPhotoshopShortcuts };
