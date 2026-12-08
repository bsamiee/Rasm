import { Box } from '@rasm/vector/box';
import { Transform } from '@rasm/vector/transform';
import { Array, Data, Effect, FileSystem, Filter, Function, flow, Match, Option, Order, Path, Predicate, pipe, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Xml } from 'effect/encoding';
import { _collections, optimize, type PluginConfig } from 'svgo/browser';
import { MIMEType } from 'whatwg-mimetype';
import { IconographyError } from '#/errors';
import { MasterFile } from '#/source/file';
import { type CssNode, findAll, generate, type Identifier, lexer, parse, type Value } from '#css-tree';

// --- [TYPES] ---------------------------------------------------------------------------

type Paint = Data.TaggedEnum<{ Current: object; Fixed: { readonly colors: ReadonlySet<CssNode> }; Inert: object }>;
type Declaration = { readonly property: string; readonly value: Value; readonly paint: Paint };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENCODER = new TextEncoder();
const CURRENT_COLOR = 'currentColor';
const CURRENT: Identifier = { type: 'Identifier', name: CURRENT_COLOR };
const UNITS = { '': Option.some(1), px: Option.some(1), in: Option.some(96), cm: Option.some(96 / 2.54), mm: Option.some(96 / 25.4), q: Option.some(96 / 101.6), pt: Option.some(96 / 72), pc: Option.some(96 / 6), '%': Option.none<number>() } as const;
const EVENT_ATTRIBUTES = new Set(Array.getSomes(['animationEvent', 'documentEvent', 'documentElementEvent', 'globalEvent', 'graphicalEvent'].map((group) => Record.get(_collections.attrsGroups, group))).flatMap((attributes) => [...attributes]));
const ACTIVE = { javascript: Function.constTrue, vbscript: Function.constTrue, data: ({ pathname }: URL) => Option.exists(Option.fromNullOr(MIMEType.parse(Array.headNonEmpty(String.split(pathname, ',')))), (media) => media.isHTML() || media.isXML()) } as const;
const URI_ESCAPE = /[\t\r\n%#<>"{}|\\^`]/gu;

// --- [MODELS] --------------------------------------------------------------------------

const Paint = Data.taggedEnum<Paint>();
const PaintAttribute = Schema.Literals(['fill', 'stroke']);
const Scheme = Schema.TemplateLiteralParser([Schema.Literals(Struct.keys(ACTIVE)), ':']);
const Length = Schema.TemplateLiteralParser([Schema.Finite, Schema.Literals(Struct.keys(UNITS))]).check(Schema.makeFilter(([amount]) => amount > 0, { expected: 'a positive length' }));
const ViewBox = Box.ViewBox.check(Schema.makeFilter((box) => !box.isEmpty, { expected: 'a viewBox of positive width and height' }));
const Finding = Schema.TaggedUnion({
    ScriptElement: {},
    EventHandler: { attribute: Schema.NonEmptyString },
    ExecutableUrl: { scheme: Schema.NonEmptyString },
    ExternalImage: { href: Schema.NonEmptyString },
    MissingViewBox: {},
    NonSquare: Box.Size.fields,
    FixedColor: { attribute: PaintAttribute, value: Schema.NonEmptyString },
    DefaultPaint: {},
    OpticalSize: { expected: MasterFile.fields.size.value, received: Schema.Finite },
});

class Master extends Schema.Class<Master, { readonly brand: unique symbol }>('Master')({
    source: Schema.NonEmptyString,
    root: Schema.declare((input): input is Xml.Element => Predicate.hasProperty(input, 'attributes') && Predicate.hasProperty(input, 'children'), { identifier: 'XmlElement' }),
    viewBox: Box,
    size: Box.Size,
    preserveAspectRatio: Schema.OptionFromOptionalKey(Transform.Alignment),
    classes: Schema.Array(Schema.NonEmptyString),
    usesCurrentColor: Schema.Boolean,
    title: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    digest: Schema.NonEmptyString,
    sourcePath: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    findings: Schema.Array(Finding),
}) {
    // --- [SCHEMAS]

    static readonly Finding = Finding;

    // --- [READERS]

    static readonly subject = ({ sourcePath }: Pick<Master, 'sourcePath'>): string => Option.getOrElse(sourcePath, () => 'svg');

    static readonly parseSvgRoot = (source: string, subject: string) =>
        Stream.make(source).pipe(
            Stream.pipeThroughChannel(Xml.decodeString({ namespaces: 'strict' })),
            Stream.pipeThroughChannel(Xml.elements(['{http://www.w3.org/2000/svg}svg'])),
            Stream.runCollect,
            Effect.mapBoth({ onSuccess: Array.head, onFailure: IconographyError.of({ _tag: 'Malformed', format: 'svg' }, subject) }),
            Effect.flatMap(Effect.fromOption(IconographyError.of({ _tag: 'Malformed', format: 'svg' }, subject))),
        );

    static readonly descendants = (root: Xml.Element): readonly Xml.Element[] => [root, ...root.children.flatMap((child) => (Predicate.isString(child) ? [] : Master.descendants(child)))];

    // --- [CONSTRUCTORS]

    static readonly parse = Effect.fn('Master.parse')(function* (input: string | Uint8Array, { sourcePath = Option.none() }: Partial<Pick<Master, 'sourcePath'>> = {}) {
        const [{ digestHex }, { basename }] = yield* Effect.all([Digest.Digest, Path.Path]);
        const subject = Master.subject({ sourcePath });
        const source = yield* Effect.try({ try: () => new TextDecoder('utf-8', { fatal: true }).decode(Predicate.isString(input) ? ENCODER.encode(input) : input), catch: IconographyError.of({ _tag: 'Malformed', format: 'svg' }, subject) });
        const root = yield* Master.parseSvgRoot(source, subject);
        const decodeAttribute = <A>(name: string, decode: (raw: string) => Result.Result<A, Schema.SchemaError>) =>
            Xml.attribute(root, '', name).pipe(
                Option.map((value) => decode(value).pipe(Effect.fromResult, Effect.mapError(IconographyError.of({ _tag: 'Attribute', name, value }, subject)))),
                Effect.transposeOption,
            );
        const [viewBox, width, height, preserveAspectRatio] = yield* Effect.all([
            decodeAttribute('viewBox', Schema.decodeUnknownResult(ViewBox)),
            decodeAttribute('width', decodeLength),
            decodeAttribute('height', decodeLength),
            decodeAttribute('preserveAspectRatio', Schema.decodeUnknownResult(Transform.PreserveAspectRatio)),
        ]);
        const resolved = yield* Match.value({ viewBox: Option.getOrUndefined(viewBox), width: width.pipe(Option.flatten, Option.getOrUndefined), height: height.pipe(Option.flatten, Option.getOrUndefined) }).pipe(
            Match.when({ width: Match.number, height: Match.number }, (given) => ({ size: { width: given.width, height: given.height }, viewBox: given.viewBox ?? Box.make({ x: 0, y: 0, width: given.width, height: given.height }) })),
            Match.when({ viewBox: Match.defined, width: Match.number }, (given) => ({ size: { width: given.width, height: (given.width * given.viewBox.height) / given.viewBox.width }, viewBox: given.viewBox })),
            Match.when({ viewBox: Match.defined, height: Match.number }, (given) => ({ size: { width: (given.height * given.viewBox.width) / given.viewBox.height, height: given.height }, viewBox: given.viewBox })),
            Match.when({ viewBox: Match.defined }, (given) => ({ size: given.viewBox.size, viewBox: given.viewBox })),
            Match.option,
            Effect.fromOption(IconographyError.of({ _tag: 'Attribute', name: 'viewBox' }, subject)),
        );
        const elements = Master.descendants(root);
        const painted = elements.map((element) => ({
            element,
            declarations: [
                ..._collections.colorsProps.values().flatMap((property) =>
                    Xml.attribute(element, '', property)
                        .pipe(Option.flatMap(valueOf), Option.toArray)
                        .map((value) => declaration(property, value)),
                ),
                ...Option.toArray(Xml.attribute(element, '', 'style')).flatMap((style) => declarationsIn(parse(style, { context: 'declarationList' }))),
            ],
        }));
        const paints = [...painted.flatMap(({ declarations }) => declarations), ...elements.filter(({ localName }) => localName === 'style').flatMap((element) => declarationsIn(parse(textOf(element))))].map(Struct.get('paint'));
        const classes = pipe(
            elements.flatMap((element) => Option.toArray(Xml.attribute(element, '', 'class')).flatMap((value) => value.split(/\s+/u).filter(String.isNonEmpty))),
            Array.dedupe,
            Array.sort(Order.String),
        );
        const findings = [
            ...(Option.isNone(viewBox) ? [Finding.cases.MissingViewBox.make({})] : []),
            ...(resolved.size.width === resolved.size.height ? [] : [Finding.cases.NonSquare.make(resolved.size)]),
            ...Option.toArray(
                sourcePath.pipe(
                    Option.flatMap((file) => Schema.decodeUnknownOption(MasterFile.Name)(basename(file))),
                    Option.flatMap(Struct.get('size')),
                    Option.filter((expected) => expected !== resolved.size.width),
                    Option.map((expected) => Finding.cases.OpticalSize.make({ expected, received: resolved.size.width })),
                ),
            ),
            ...(Array.isReadonlyArrayEmpty(classes) && paints.every(Paint.$is('Inert')) ? [Finding.cases.DefaultPaint.make({})] : []),
            ...painted.flatMap(({ element, declarations }): Master['findings'] => [
                ...(element.localName === 'script' ? [Finding.cases.ScriptElement.make({})] : []),
                ...Record.toEntries(element.attributes).flatMap(([name, value]): Master['findings'] => [
                    ...(EVENT_ATTRIBUTES.has(String.toLowerCase(name)) ? [Finding.cases.EventHandler.make({ attribute: name })] : []),
                    ...executableScheme(value).pipe(
                        Option.map((scheme) => Finding.cases.ExecutableUrl.make({ scheme })),
                        Option.toArray,
                    ),
                ]),
                ...(Option.exists(Xml.attribute(element, '', 'class'), String.hasNonWhitespace)
                    ? []
                    : Array.filterMap(declarations, ({ property, value, paint }) =>
                          Schema.decodeUnknownResult(PaintAttribute)(String.toLowerCase(property)).pipe(
                              Result.filterOrFail(() => Paint.$is('Fixed')(paint), Function.constVoid),
                              Result.map((attribute) => Finding.cases.FixedColor.make({ attribute, value: generate(value) })),
                          ),
                      )),
                ...(element.localName === 'image' || element.localName === 'feImage'
                    ? Array.getSomes([Xml.attribute(element, '', 'href'), Xml.attribute(element, 'http://www.w3.org/1999/xlink', 'href')])
                          .map(String.trim)
                          .filter((href) => String.isNonEmpty(href) && Option.match(Option.fromNullOr(URL.parse(href)), { onNone: () => !URL.canParse(href, 'about:blank'), onSome: ({ protocol }) => !Option.exists(Schema.decodeUnknownOption(Scheme)(protocol), ([scheme]) => scheme === 'data') }))
                          .map((href) => Finding.cases.ExternalImage.make({ href }))
                    : []),
            ]),
        ];
        return Master.make({
            source,
            root,
            viewBox: resolved.viewBox,
            size: resolved.size,
            preserveAspectRatio,
            classes,
            usesCurrentColor: paints.some(Paint.$is('Current')),
            title: Array.findFirst(root.children, (child) => (Predicate.isString(child) || child.localName !== 'title' ? Option.none() : Option.some(textOf(child).trim()))).pipe(Option.filter(String.isNonEmpty)),
            digest: yield* digestHex(Digest.sha256, ENCODER.encode(source)),
            sourcePath,
            findings,
        });
    });

    static readonly fromFile = Effect.fn('Master.fromFile')(function* (filePath: string) {
        const fs = yield* FileSystem.FileSystem;
        return yield* Master.parse(yield* fs.readFile(filePath), { sourcePath: Option.some(filePath) });
    });

    // --- [OPERATIONS]

    optimize(options?: { readonly floatPrecision?: number; readonly removeTitle?: boolean }) {
        return runTransform(this, [{ name: 'preset-default', params: { ...(options?.floatPrecision === undefined ? {} : { floatPrecision: options.floatPrecision }), overrides: { inlineStyles: false } } }, ...SCRIPTS, ...(options?.removeTitle === true ? ['removeTitle' as const] : [])]);
    }

    normalize() {
        const viewBox = this.viewBox.toViewBox();
        return runTransform(this, [
            ...SCRIPTS,
            {
                name: 'normalizeMaster',
                fn: () => ({
                    element: {
                        enter: (node, parentNode) => {
                            Object.assign(node, {
                                attributes: {
                                    ...(parentNode.type === 'root' ? { viewBox } : {}),
                                    ...(Option.exists(Record.get(node.attributes, 'class'), String.hasNonWhitespace) ? node.attributes : Record.map(node.attributes, (value, key) => Option.match(Record.get(REPAINT, key), { onNone: () => value, onSome: (repainted) => repainted(value) }))),
                                },
                            });
                        },
                    },
                }),
            },
        ]);
    }

    toDataUri(): string {
        return `data:image/svg+xml,${this.source.trim().replaceAll(URI_ESCAPE, encodeURIComponent)}`;
    }
    toCssUrl(): string {
        return `url("${this.toDataUri()}")`;
    }
    toCssMask(): string {
        return `mask: ${this.toCssUrl()} center / contain no-repeat`;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const textOf = (element: Xml.Element): string =>
    Array.filterMap(Xml.toEvents(element), Filter.tagged('Text'))
        .map(({ text }) => text)
        .join('');

const valueOf = (raw: string): Option.Option<Value> => Option.liftPredicate(parse(raw, { context: 'value' }), (node): node is Value => node.type === 'Value');

const declaration = (property: string, value: Value): Declaration => {
    const fragments = (type: string, name: string) => new Set(lexer.findValueFragments(property, value, type, name).flatMap(({ nodes }) => nodes.toArray()));
    const fixed = fragments('Type', 'color').difference(fragments('Keyword', 'transparent'));
    return {
        property,
        value,
        paint: Match.value({ current: fragments('Keyword', CURRENT_COLOR).size > 0, fixed: fixed.size > 0 }).pipe(
            Match.when({ current: true }, () => Paint.Current()),
            Match.when({ fixed: true }, () => Paint.Fixed({ colors: fixed })),
            Match.orElse(() => Paint.Inert()),
        ),
    };
};

const declarationsIn = (ast: CssNode): readonly Declaration[] => Array.filterMap(findAll(ast, Function.constTrue), (node) => (node.type === 'Declaration' && node.value.type === 'Value' ? Result.succeed(declaration(node.property, node.value)) : Result.failVoid));

const repaint = ({ value, paint }: Declaration): Value => (Paint.$is('Fixed')(paint) ? { ...value, children: value.children.map((node) => (paint.colors.has(node) ? CURRENT : node)) } : value);

const executableScheme = (value: string): Option.Option<string> =>
    Option.fromNullOr(URL.parse(value)).pipe(
        Option.flatMap((url) => Schema.decodeUnknownOption(Scheme)(url.protocol).pipe(Option.filter(([scheme]) => ACTIVE[scheme](url)))),
        Option.map(([scheme]) => scheme),
    );

const decodeLength = flow(
    String.trim,
    String.toLowerCase,
    Schema.decodeUnknownResult(Length),
    Result.map(([amount, unit]) => Option.map(UNITS[unit], (ratio) => amount * ratio)),
);

const runTransform = (master: Master, plugins: readonly PluginConfig[]) =>
    Effect.try({ try: () => optimize(master.source, { multipass: true, plugins: [...plugins] }).data, catch: IconographyError.of({ _tag: 'Optimize' }, Master.subject(master)) }).pipe(Effect.flatMap((source) => Master.parse(source, Struct.pick(master, ['sourcePath']))));

const SCRIPTS: readonly PluginConfig[] = [
    'removeScripts',
    {
        name: 'removeScriptAttributes',
        fn: () => ({
            element: {
                enter: (node) => {
                    Object.assign(node, { attributes: Record.filter(node.attributes, (value, key) => !EVENT_ATTRIBUTES.has(String.toLowerCase(key)) && Option.isNone(executableScheme(value))) });
                },
            },
        }),
    },
];

const REPAINT: Record.ReadonlyRecord<string, (raw: string) => string> = {
    ...Record.fromIterableWith(PaintAttribute.literals, (property) => [property, (raw: string) => Option.match(valueOf(raw), { onNone: () => raw, onSome: (value) => generate(repaint(declaration(property, value))) })] as const),
    style: (raw) =>
        Match.value(parse(raw, { context: 'declarationList' })).pipe(
            Match.when({ type: 'DeclarationList' }, (list) =>
                generate({ ...list, children: list.children.map((node) => (node.type === 'Declaration' && node.value.type === 'Value' && Schema.is(PaintAttribute)(String.toLowerCase(node.property)) ? { ...node, value: repaint(declaration(node.property, node.value)) } : node)) }),
            ),
            Match.orElse(() => raw),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Master };
