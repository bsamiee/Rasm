import { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Effect, FileSystem, Function, flow, Option, Order, Path, Predicate, pipe, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { _collections, type Config, optimize, type PluginConfig } from 'svgo/browser';
import { MIMEType } from 'whatwg-mimetype';
import { IconographyError } from '#/errors';
import { MasterName } from '#/source/master-name';
import { type CssNode, findAll, generate, type Identifier, lexer, parse, type Value } from '#css-tree';

// --- [VALUES] --------------------------------------------------------------------------

const NAMESPACE = 'http://www.w3.org/2000/svg';
const CSS_DPI = 96;
const CURRENT: Identifier = { type: 'Identifier', name: 'currentColor' };
const EVENT_ATTRIBUTES = new Set(['animationEvent', 'documentEvent', 'documentElementEvent', 'globalEvent', 'graphicalEvent'].flatMap((group) => [...(_collections.attrsGroups[group] ?? [])]));
const EXECUTABLE = new Map<string, (url: URL) => boolean>([
    ['javascript', Function.constTrue],
    ['vbscript', Function.constTrue],
    ['data', ({ pathname }) => Option.exists(Option.fromNullOr(MIMEType.parse(Array.headNonEmpty(String.split(pathname, ',')))), (media) => media.isHTML() || media.isXML())],
]);
const EMBEDDED = new Set<string | undefined>(['about:', 'data:']);
const URI_ESCAPE = /[\t\n\r"#%<>\\^`\{\|\}]/gv;

// --- [TYPES] ---------------------------------------------------------------------------

type Declaration = { readonly property: string; readonly value: Value; readonly painted: ReadonlySet<CssNode>; readonly fixed: ReadonlySet<CssNode> };

const PaintAttribute = Schema.Literals(['fill', 'stroke']);
const Dimension = Length.Css.check(Schema.makeFilter(({ value }) => value > 0, { expected: 'positive length' }));
const ViewBox = Box.ViewBox.check(Schema.makeFilter((box) => !box.isEmpty, { expected: 'viewBox of positive width and height' }));
const Finding = Schema.TaggedUnion({
    ScriptElement: {},
    EventHandler: { attribute: Schema.NonEmptyString },
    ExecutableUrl: { scheme: Schema.NonEmptyString },
    ExternalImage: { href: Schema.NonEmptyString },
    MissingViewBox: {},
    NonSquare: Box.Size.fields,
    FixedColor: { attribute: PaintAttribute, value: Schema.NonEmptyString },
    DefaultPaint: {},
    OpticalSize: { expected: Schema.Finite, received: Schema.Finite },
});

class Master extends Schema.Class<Master, { readonly brand: unique symbol }>('Master')({
    source: Schema.NonEmptyString,
    root: Schema.declare((input): input is Xml.Element => Predicate.hasProperty(input, 'attributes') && Predicate.hasProperty(input, 'children'), { identifier: 'XmlElement' }),
    width: Schema.OptionFromOptionalKey(Length),
    height: Schema.OptionFromOptionalKey(Length),
    viewBox: Box,
    preserveAspectRatio: Schema.OptionFromOptionalKey(Transform.Alignment),
    classes: Schema.Array(Schema.NonEmptyString),
    title: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    sourcePath: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    findings: Schema.Array(Finding),
}) {
    static readonly Finding = Finding;
    static readonly namespace = NAMESPACE;

    static readonly descendants = (root: Xml.Element): readonly Xml.Element[] => [root, ...root.children.flatMap((child) => (Predicate.isString(child) ? [] : Master.descendants(child)))];

    static readonly serialize = (root: Xml.Element): Effect.Effect<string> => Stream.fromArray(Xml.toEvents(root)).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.orDie);

    static readonly parse = Effect.fn('Master.parse')(function* (input: string | Uint8Array, { sourcePath, opticalSize }: { readonly sourcePath?: string; readonly opticalSize?: number } = {}) {
        const subject = sourcePath ?? 'svg';
        const malformed = IconographyError.from({ _tag: 'Malformed', format: 'svg' }, subject);
        const root = yield* Effect.fromResult(Xml.parse(input, { namespaces: 'strict' })).pipe(
            Effect.mapError(malformed),
            Effect.filterOrFail(
                ({ namespace, localName }) => namespace === NAMESPACE && localName === 'svg',
                () => malformed(),
            ),
        );
        const decodeAttribute = <A>(name: string, decode: (raw: string) => Result.Result<A, Schema.SchemaError>) =>
            Record.get(root.attributes, name).pipe(
                Option.map((value) => Result.mapError(decode(value), IconographyError.from({ _tag: 'Attribute', name, value }, subject))),
                Result.transposeOption,
                Effect.fromResult,
            );
        const viewBox = yield* decodeAttribute('viewBox', decodeViewBox);
        const lengths = yield* Effect.all({ width: decodeAttribute('width', decodeDimension), height: decodeAttribute('height', decodeDimension) });
        const size = yield* Effect.fromOption(Length.natural({ ...lengths, viewBox }), IconographyError.from({ _tag: 'Attribute', name: 'viewBox' }, subject));
        const elements = Master.descendants(root).map((element) => ({
            element,
            classes: Option.getOrElse(Record.get(element.attributes, 'class'), () => '').match(/\S+/gv) ?? [],
            declarations: [
                ..._collections.colorsProps.values().flatMap((property) =>
                    Record.get(element.attributes, property)
                        .pipe(Option.flatMap(valueOf), Option.toArray)
                        .map((value) => declaration(property, value)),
                ),
                ...Option.toArray(Record.get(element.attributes, 'style')).flatMap((style) => declarationsIn(parse(style, { context: 'declarationList' }))),
            ],
        }));
        const classes = Array.sort(Array.dedupe(elements.flatMap(Struct.get('classes'))), Order.String);
        const styled = elements.flatMap(({ element, declarations }) => (element.localName === 'style' ? declarationsIn(parse(Xml.text(element))) : declarations));
        return Master.make({
            source: Predicate.isString(input) ? input.replace(/^\u{FEFF}/v, '') : new TextDecoder().decode(input),
            root,
            ...lengths,
            viewBox: Option.getOrElse(viewBox, () => Box.make({ x: 0, y: 0, ...size })),
            preserveAspectRatio: yield* decodeAttribute('preserveAspectRatio', decodeAspectRatio),
            classes,
            title: Xml.child(root, `{${NAMESPACE}}title`).pipe(Option.map(flow(Xml.text, String.trim)), Option.filter(String.isNonEmpty)),
            sourcePath: Option.fromUndefinedOr(sourcePath),
            findings: [
                ...(Option.isNone(viewBox) ? [Finding.cases.MissingViewBox.make({})] : []),
                ...(size.width === size.height ? [] : [Finding.cases.NonSquare.make(size)]),
                ...(opticalSize === undefined || opticalSize === size.width ? [] : [Finding.cases.OpticalSize.make({ expected: opticalSize, received: size.width })]),
                ...(classes.length === 0 && styled.every(({ painted }) => painted.size === 0) ? [Finding.cases.DefaultPaint.make({})] : []),
                ...elements.flatMap(({ element: { localName, attributes }, classes: own, declarations }): Master['findings'] => [
                    ...(localName === 'script' ? [Finding.cases.ScriptElement.make({})] : []),
                    ...Record.toEntries(attributes).flatMap(([name, value]): Master['findings'] => [
                        ...(isEventAttribute(name) ? [Finding.cases.EventHandler.make({ attribute: name })] : []),
                        ...Option.toArray(executableScheme(value)).map((scheme) => Finding.cases.ExecutableUrl.make({ scheme })),
                        ...((localName === 'image' || localName === 'feImage') && /(?:^|:)href$/v.test(name) && !EMBEDDED.has(URL.parse(value.trim(), 'about:blank')?.protocol) ? [Finding.cases.ExternalImage.make({ href: value.trim() })] : []),
                    ]),
                    ...(own.length > 0
                        ? []
                        : declarations.flatMap(({ property, value, fixed }) =>
                              Option.toArray(decodePaintAttribute(property.toLowerCase()))
                                  .filter(() => fixed.size > 0)
                                  .map((attribute) => Finding.cases.FixedColor.make({ attribute, value: generate(value) })),
                          )),
                ]),
            ],
        });
    });

    static readonly fromFile = Effect.fn('Master.fromFile')(function* (sourcePath: string) {
        const [fs, { basename }] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const named = Option.flatMap(decodeMasterName(basename(sourcePath)), Struct.get('size'));
        return yield* Master.parse(yield* fs.readFile(sourcePath), { sourcePath, ...Record.getSomes({ opticalSize: named }) });
    });

    get subject(): string {
        return Option.getOrElse(this.sourcePath, () => 'svg');
    }
    get size(): Box['size'] {
        return this.canvas().size;
    }

    canvas(dpi = CSS_DPI): { readonly viewBox: Box; readonly size: Box['size'] } {
        const scaled = Option.map((length: typeof Length.Type) => (Length.guards.Absolute(length) && length.unit !== 'px' ? { ...length, value: (length.value * dpi) / CSS_DPI } : length));
        const size = Option.getOrElse(Length.natural({ width: scaled(this.width), height: scaled(this.height), viewBox: Option.some(this.viewBox) }), () => this.viewBox.size);
        return {
            size,
            viewBox: Transform.viewport(this.viewBox, size, Option.getOrUndefined(this.preserveAspectRatio)).pipe(
                Option.flatMap((viewport) => viewport.inverse()),
                Option.match({ onNone: () => this.viewBox, onSome: (design) => Box.make({ x: 0, y: 0, ...size }).transform(design) }),
            ),
        };
    }

    optimize({ plugins = [], ...config }: Pick<Config, 'floatPrecision' | 'js2svg' | 'plugins'> = {}) {
        return this.#transform({ ...config, plugins: [{ name: 'preset-default', params: { overrides: { inlineStyles: false, cleanupIds: false, removeUnknownsAndDefaults: { defaultAttrs: false } } } }, ...INERT, ...plugins] });
    }

    normalize() {
        return this.#transform({
            plugins: [
                ...INERT,
                {
                    name: 'normalizePaints',
                    fn: () => ({
                        element: {
                            enter: (node, { type }) => {
                                const repainted = String.hasNonWhitespace(node.attributes['class'] ?? '') ? node.attributes : Record.map(node.attributes, (value, key) => REPAINT.get(key)?.(value) ?? value);
                                Object.assign(node, { attributes: { ...(type === 'root' && { viewBox: this.viewBox.toViewBox() }), ...repainted } });
                            },
                        },
                    }),
                },
            ],
        });
    }

    #transform(config: Config) {
        return Effect.try({ try: () => optimize(this.source, { multipass: true, ...config }).data, catch: IconographyError.from({ _tag: 'Optimize' }, this.subject) }).pipe(Effect.flatMap((source) => Master.parse(source, Record.getSomes(Struct.pick(this, ['sourcePath'])))));
    }

    toDataUri(): string {
        return `data:image/svg+xml,${this.source.trim().replaceAll(URI_ESCAPE, encodeURIComponent)}`;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const valueOf = (raw: string): Option.Option<Value> => Option.liftPredicate(parse(raw, { context: 'value' }), (node): node is Value => node.type === 'Value');

const declaration = (property: string, value: Value): Declaration => {
    const fragments = (type: string, name: string) => new Set(lexer.findValueFragments(property, value, type, name).flatMap(({ nodes }) => nodes.toArray()));
    const painted = fragments('Type', 'color').difference(fragments('Keyword', 'transparent'));
    return { property, value, painted, fixed: painted.difference(fragments('Keyword', CURRENT.name)) };
};

const declarationsIn = (ast: CssNode): readonly Declaration[] => Array.filterMap(findAll(ast, Function.constTrue), (node) => (node.type === 'Declaration' && node.value.type === 'Value' ? Result.succeed(declaration(node.property, node.value)) : Result.failVoid));

const repaint = ({ value, fixed }: Declaration): Value => ({ ...value, children: value.children.map((node) => (fixed.has(node) ? CURRENT : node)) });

const REPAINT = new Map<string, (raw: string) => string>([
    ...PaintAttribute.literals.map((property) => [property, (raw: string) => Option.match(valueOf(raw), { onNone: () => raw, onSome: (value) => generate(repaint(declaration(property, value))) })] as const),
    [
        'style',
        (raw) =>
            pipe(parse(raw, { context: 'declarationList' }), (list) =>
                list.type === 'DeclarationList' ? generate({ ...list, children: list.children.map((node) => (node.type === 'Declaration' && node.value.type === 'Value' && isPaintAttribute(node.property.toLowerCase()) ? { ...node, value: repaint(declaration(node.property, node.value)) } : node)) }) : raw,
            ),
    ],
]);

const isEventAttribute = (name: string): boolean => EVENT_ATTRIBUTES.has(name.toLowerCase());

const executableScheme = (value: string): Option.Option<string> => Option.flatMap(Option.fromNullOr(URL.parse(value)), (url) => Option.liftPredicate(url.protocol.slice(0, -1), (scheme) => EXECUTABLE.get(scheme)?.(url) ?? false));

const INERT: readonly PluginConfig[] = [
    'removeScripts',
    {
        name: 'removeExecutableAttributes',
        fn: () => ({
            element: {
                enter: (node) => {
                    Object.assign(node, { attributes: Record.filter(node.attributes, (value, name) => !isEventAttribute(name) && Option.isNone(executableScheme(value))) });
                },
            },
        }),
    },
];

const decodeViewBox = Schema.decodeUnknownResult(ViewBox);
const decodeDimension = Schema.decodeUnknownResult(Dimension);
const decodeAspectRatio = Schema.decodeUnknownResult(Transform.PreserveAspectRatio);
const decodeMasterName = Schema.decodeUnknownOption(MasterName);
const decodePaintAttribute = Schema.decodeUnknownOption(PaintAttribute);
const isPaintAttribute = Schema.is(PaintAttribute);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Master };
