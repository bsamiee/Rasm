import { PreferencesFolder } from '@rasm/creative-cloud-installation/preferences.node';
import type { InstalledProduct } from '@rasm/creative-cloud-installation/registry.node';
import { ShortcutNotation } from '@rasm/creative-cloud-installation/shortcut-notation';
import type { ToolDeclaration } from '@rasm/macos-automation/interface-description';
import { readVersionAndDescriptor } from 'ag-psd/dist/descriptor.js';
import { createReader, readSignature, readUint16 } from 'ag-psd/dist/psdReader.js';
import { Array, Effect, FileSystem, Formatter, type HashMap, Record, Schema, SchemaGetter, SchemaIssue, Stream } from 'effect';
import { Xml } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

type Row = readonly [key: string, tool: HashMap.HashMap.Value<ToolDeclaration['tools']>];

// --- [MODELS] --------------------------------------------------------------------------

const CharId = Schema.Int.pipe(
    Schema.decodeTo(Schema.String, {
        decode: SchemaGetter.transform((code: number) => `$${String.fromCodePoint(...Array.map([24, 16, 8, 0], (shift) => (code >>> shift) & 0xff))}`),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const ShortcutSet = Schema.Array(Schema.Struct({ attributes: Schema.Struct({ name: Schema.String, key: Schema.FiniteFromString.pipe(Schema.decodeTo(CharId)) }), children: Schema.Array(ShortcutNotation) }));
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
                catch: (cause) => new SchemaIssue.InvalidValue({ expected: 'a Photoshop settings descriptor', message: `Expected a Photoshop settings descriptor: ${Formatter.format(cause)}` }, bytes),
            }),
        ),
        encode: SchemaGetter.forbiddenEncoding,
    }),
    Schema.decodeTo(Schema.Struct({ signature: Schema.Literal('8BPF'), descriptor: Schema.Struct({ tlst: Schema.Struct({ toolKey: CharId }).pipe(Schema.Array, Schema.Array) }) })),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readShortcuts = Effect.fnUntraced(function* (product: Pick<InstalledProduct, 'url' | 'channel'>) {
    const files = yield* FileSystem.FileSystem;
    const [sets, toolbars] = yield* Effect.all([PreferencesFolder.files(product, 'Keyboard Shortcuts.psp'), PreferencesFolder.files(product, 'Toolbar Customization.psp')]);
    const listed = yield* Effect.forEach(sets, (file) => files.stream(file).pipe(Stream.pipeThroughChannel(Xml.decode()), Stream.pipeThroughChannel(Xml.elements(['photoshop-keyboard-shortcuts', 'tool'])), Stream.runCollect));
    const tools = yield* Schema.decodeUnknownEffect(ShortcutSet)(Array.filter(Array.flatten(listed), ({ attributes }) => Record.has(attributes, 'key')));
    const groups = yield* Effect.forEach(toolbars, (file) => Effect.flatMap(files.readFile(file), Schema.decodeEffect(Toolbar)));
    return {
        rows: Array.map(tools, ({ attributes: { name, key }, children }): Row => [key, { label: name, ...Record.getSomes({ shortcut: Array.head(children) }) }]),
        toolbar: Array.flatMap(groups, ({ descriptor }) =>
            Array.map(
                descriptor.tlst,
                Array.map(({ toolKey }) => toolKey),
            ),
        ),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readShortcuts };
