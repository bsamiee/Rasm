import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import type { AdobeProduct } from '@rasm/adobe-installation/product';
import { ShortcutNotation } from '@rasm/adobe-installation/shortcut-notation';
import { ExtendScript } from '@rasm/extendscript/script';
import type { ScriptRuntime } from '@rasm/extendscript/script-runtime.es5';
import { uxpDeclarations } from '@rasm/uxp/declarations.node';
import { UxpManifest } from '@rasm/uxp/manifest';
import { readVersionAndDescriptor } from 'ag-psd/dist/descriptor.js';
import { createReader, readSignature, readUint16 } from 'ag-psd/dist/psdReader.js';
import { Array, Effect, FileSystem, Formatter, HashMap, Option, Record, Schema, SchemaGetter, SchemaIssue, Stream, Struct, UndefinedOr } from 'effect';
import { Xml } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

const CharId = Schema.Int.pipe(Schema.decodeTo(Schema.String, { decode: SchemaGetter.transform((code: number) => `$${String.fromCodePoint(...Array.map([24, 16, 8, 0], (shift) => (code >>> shift) & 0xff))}`), encode: SchemaGetter.forbiddenEncoding }));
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

const decodeShortcuts = Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ attributes: Schema.Struct({ name: Schema.String, key: Schema.FiniteFromString.pipe(Schema.decodeTo(CharId)) }), children: Schema.Array(Schema.String) })));
const decodeShortcut = Schema.decodeOption(ShortcutNotation);
const decodeToolbar = Schema.decodeEffect(Toolbar);

// --- [COMPOSITION] ---------------------------------------------------------------------

const PhotoshopProduct = {
    code: UxpManifest.hosts.PS.product,
    declarations: () => uxpDeclarations({ module: 'photoshop', root: '@types/photoshop' }),
    tools: Effect.fnUntraced(function* (application: Pick<typeof AdobeInstallation.Application.Type, 'url' | 'urlSchemes' | 'version' | 'build' | 'channel'>) {
        const [files, { settings, tools }] = yield* Effect.all([FileSystem.FileSystem, AdobeInstallation]);
        const [shortcutFiles, toolbars] = yield* Effect.all([settings(application, 'Keyboard Shortcuts.psp'), settings(application, 'Toolbar Customization.psp')]);
        const elements = yield* Effect.forEach(shortcutFiles, (file) => files.stream(file).pipe(Stream.pipeThroughChannel(Xml.decode()), Stream.pipeThroughChannel(Xml.elements(['photoshop-keyboard-shortcuts', 'tool'])), Stream.runCollect));
        const keyed = yield* decodeShortcuts(Array.filter(Array.flatten(elements), ({ attributes }) => Record.has(attributes, 'key')));
        const groups = yield* Effect.forEach(toolbars, (file) => Effect.flatMap(files.readFile(file), decodeToolbar));
        const { tools: shipped } = yield* tools(application);
        const pages = Record.fromIterableWith(HashMap.values(shipped), ({ label = '', help }) => [label, UndefinedOr.map(help, (page) => ({ help: page }))]);
        return {
            ...(yield* tools(application, { stated: Array.map(keyed, ({ attributes: { name, key }, children }) => [key, { label: name, ...pages[name], ...Record.getSomes({ shortcut: Option.flatMap(Array.head(children), decodeShortcut) }) }] as const) })),
            toolbar: Array.flatMap(groups, ({ descriptor }) => Array.map(descriptor.tlst, Array.map(Struct.get('toolKey')))),
        };
    }),
    script: { compiler: new ExtendScript({ around: ({ app, DialogModes }: { readonly app: object; readonly DialogModes: { readonly NO: unknown } }, body, runtime: typeof ScriptRuntime) => runtime.preserve(app, { displayDialogs: DialogModes.NO }, body) }) },
} as const satisfies AdobeProduct;

// --- [EXPORTS] -------------------------------------------------------------------------

export { PhotoshopProduct };
