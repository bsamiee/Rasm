import { hash } from 'node:crypto';
import { findAll, generate, parse as parseCss } from 'css-tree';
import { Array, Effect, FileSystem, Match, Option, Order, Path, pipe, Record, Result, Schema, SchemaGetter, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { _collections, optimize, type PluginConfig } from 'svgo';
import { IconographyError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECODER = new TextDecoder('utf-8', { fatal: true });
const CSS_UNITS: Readonly<Record<string, number>> = { px: 1, pt: 96 / 72, pc: 16, in: 96, cm: 96 / 2.54, mm: 96 / 25.4 };
const SCRIPT_SCHEME = /^\s*javascript:/iu;
const CURRENT_COLOR = /\bcurrentcolor\b/iu;
const COLOR_ATTRIBUTES = _collections.colorsProps.union(new Set(['style']));
const DYNAMIC_PAINTS = new Set(['none', 'transparent', 'currentcolor', 'inherit', 'context-fill', 'context-stroke']);
const URI_ESCAPE = /[\r\n%#<>"{}|\\^`]/gu;

// --- [MODELS] --------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const isPositive = Schema.is(Positive);
const PaintAttribute = Schema.Literals(['fill', 'stroke']);
const isPaintAttribute = Schema.is(PaintAttribute);
const SvgNumber = Schema.String.check(Schema.isPattern(/^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$/u)).pipe(Schema.decodeTo(Schema.FiniteFromString));
const Box = Schema.Struct({ x: Schema.Finite, y: Schema.Finite, width: Positive, height: Positive });
const Size = Box.mapFields(Struct.pick(['width', 'height']));
const Finding = Schema.TaggedUnion({
    ExternalImage: { href: Schema.NonEmptyString },
    Scripted: { detail: Schema.NonEmptyString },
    MissingViewBox: {},
    FixedColor: { attribute: PaintAttribute, value: Schema.NonEmptyString },
    NonSquare: Size.fields,
});
const decodeViewBox = Schema.decodeUnknownOption(
    Schema.Tuple([SvgNumber, SvgNumber, SvgNumber, SvgNumber]).pipe(
        Schema.decodeTo(Box, {
            decode: SchemaGetter.transform(([x, y, width, height]) => ({ x, y, width, height })),
            encode: SchemaGetter.forbiddenEncoding,
        }),
    ),
);

class Master extends Schema.Class<Master, { readonly brand: unique symbol }>('Master')({
    source: Schema.NonEmptyString,
    viewBox: Box,
    size: Size,
    classes: Schema.Array(Schema.NonEmptyString),
    usesCurrentColor: Schema.Boolean,
    title: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    digest: Schema.NonEmptyString,
    baseDir: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    findings: Schema.Array(Finding),
}) {
    // --- [SCHEMAS]

    static readonly Finding = Finding;

    // --- [CONSTRUCTORS]

    static readonly parse = Effect.fn('Master.parse')(function* (input: string | Uint8Array, options?: { readonly baseDir?: string; readonly subject?: string }) {
        const baseDir = Option.filter(Option.fromUndefinedOr(options?.baseDir?.trim()), String.isNonEmpty);
        const subject = Option.getOrElse(Option.firstSomeOf([Option.filter(Option.fromUndefinedOr(options?.subject?.trim()), String.isNonEmpty), baseDir]), () => 'svg');
        const decoded = typeof input === 'string' ? input.replace(/^\uFEFF/u, '') : yield* Effect.try({ try: () => DECODER.decode(input), catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid utf-8' }, subject) });
        if (!String.hasNonWhitespace(decoded)) {
            return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'empty svg' }, subject)();
        }
        const root = yield* Stream.make(decoded).pipe(
            Stream.pipeThroughChannel(Xml.decodeString({ namespaces: 'strict' })),
            Stream.pipeThroughChannel(Xml.elements(['{http://www.w3.org/2000/svg}svg'])),
            Stream.runHead,
            Effect.mapError(IconographyError.of({ _tag: 'Unreadable', detail: 'malformed svg' }, subject)),
            Effect.flatMap(Effect.fromOption(() => IconographyError.of({ _tag: 'Unreadable', detail: 'root element is not svg' }, subject)())),
        );
        const rawViewBox = root.attributes['viewBox'];
        const explicitViewBox = rawViewBox === undefined ? undefined : yield* Effect.fromOption(decodeViewBox(rawViewBox.trim().split(/\s*,\s*|\s+/u)), () => IconographyError.of({ _tag: 'Unreadable', detail: 'invalid viewBox' }, subject)());
        const explicitWidth = yield* parseLength(root.attributes['width'], 'width', subject);
        const explicitHeight = yield* parseLength(root.attributes['height'], 'height', subject);
        const resolved = yield* Match.value({ viewBox: explicitViewBox, width: explicitWidth, height: explicitHeight }).pipe(
            Match.when({ width: Match.number, height: Match.number }, ({ width, height, viewBox }) => ({ size: { width, height }, viewBox: viewBox ?? { x: 0, y: 0, width, height } })),
            Match.when({ viewBox: Match.defined, width: Match.number }, ({ viewBox, width }) => ({ size: { width, height: (width * viewBox.height) / viewBox.width }, viewBox })),
            Match.when({ viewBox: Match.defined, height: Match.number }, ({ viewBox, height }) => ({ size: { width: (height * viewBox.width) / viewBox.height, height }, viewBox })),
            Match.when({ viewBox: Match.defined }, ({ viewBox }) => ({ size: { width: viewBox.width, height: viewBox.height }, viewBox })),
            Match.option,
            Effect.fromOption(() => IconographyError.of({ _tag: 'Unreadable', detail: 'missing positive dimensions' }, subject)()),
        );
        const nodes = descendants(root);
        const classes = pipe(
            nodes.flatMap((element) => (element.attributes['class'] ?? '').split(/\s+/u).filter(String.isNonEmpty)),
            Array.dedupe,
            Array.sort(Order.String),
        );
        const title = Array.findFirst(root.children, (child) => (typeof child !== 'string' && child.localName === 'title' ? Option.some(textOf(child).trim()) : Option.none())).pipe(Option.filter(String.isNonEmpty));
        const findings: (typeof Finding.Type)[] = [...(explicitViewBox === undefined ? [Finding.cases.MissingViewBox.make({})] : []), ...(resolved.size.width === resolved.size.height ? [] : [Finding.cases.NonSquare.make(resolved.size)]), ...nodes.flatMap(auditElement)];
        return Master.make({
            source: decoded,
            viewBox: resolved.viewBox,
            size: resolved.size,
            classes,
            usesCurrentColor: nodes.some(hasCurrentColor),
            title,
            digest: hash('sha256', decoded),
            baseDir,
            findings,
        });
    });

    static readonly fromFile = Effect.fn('Master.fromFile')(function* (filePath: string) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const bytes = yield* fs.readFile(filePath);
        return yield* Master.parse(bytes, { baseDir: path.dirname(filePath), subject: filePath });
    });

    // --- [OPERATIONS]

    optimize(options?: { readonly floatPrecision?: number; readonly removeTitle?: boolean }) {
        const plugins: PluginConfig[] = [
            {
                name: 'preset-default',
                params: {
                    ...(options?.floatPrecision === undefined ? {} : { floatPrecision: options.floatPrecision }),
                    overrides: { inlineStyles: false },
                },
            },
            'removeScripts',
            ...(options?.removeTitle === true ? ['removeTitle' as const] : []),
        ];
        const baseDir = Option.getOrUndefined(this.baseDir);
        return Effect.try({
            try: () => optimize(this.source, { multipass: true, plugins }).data,
            catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, baseDir ?? 'svg'),
        }).pipe(Effect.flatMap((optimized) => Master.parse(optimized, baseDir === undefined ? undefined : { baseDir })));
    }

    toDataUri() {
        return `data:image/svg+xml,${this.source.trim().replaceAll(URI_ESCAPE, encodeURIComponent)}`;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const descendants = (root: Xml.Element): readonly Xml.Element[] => [root, ...root.children.flatMap((child) => (typeof child === 'string' ? [] : descendants(child)))];

const textOf = (element: Xml.Element): string => element.children.map((child) => (typeof child === 'string' ? child : textOf(child))).join('');

const attrLocalName = (name: string) => name.slice(name.indexOf(':') + 1);

const parseLength = (raw: string | undefined, axis: 'width' | 'height', subject: string): Effect.Effect<number | undefined, IconographyError> => {
    if (raw === undefined) {
        return Effect.undefined;
    }
    const invalid = IconographyError.of({ _tag: 'Unreadable', detail: `invalid ${axis}` }, subject);
    const ast = Result.try({ try: () => parseCss(raw.trim(), { context: 'value' }), catch: invalid });
    if (Result.isFailure(ast)) {
        return ast.failure;
    }
    const node = ast.success.type === 'Value' && ast.success.children.size === 1 ? ast.success.children.first : null;
    if (node === null) {
        return invalid();
    }
    const positive = (value: number) => (isPositive(value) ? Effect.succeed(value) : IconographyError.of({ _tag: 'Unreadable', detail: `non-positive ${axis}` }, subject)());
    return Match.value(node).pipe(
        Match.when({ type: 'Percentage' }, () => Effect.undefined),
        Match.when({ type: 'Number' }, ({ value }) => positive(Number(value))),
        Match.when({ type: 'Dimension' }, ({ value, unit }) => Option.match(Record.get(CSS_UNITS, unit.toLowerCase()), { onNone: invalid, onSome: (factor) => positive(Number(value) * factor) })),
        Match.orElse(invalid),
    );
};

const hasCurrentColor = (element: Xml.Element) => (element.localName === 'style' && CURRENT_COLOR.test(textOf(element))) || Record.toEntries(element.attributes).some(([name, value]) => !name.startsWith('xmlns:') && COLOR_ATTRIBUTES.has(attrLocalName(name).toLowerCase()) && CURRENT_COLOR.test(value));

const auditElement = (element: Xml.Element): readonly (typeof Finding.Type)[] => {
    const isImage = element.localName === 'image' || element.localName === 'feImage';
    const attrFindings = Record.toEntries(element.attributes).flatMap(([name, value]): readonly (typeof Finding.Type)[] => {
        const local = attrLocalName(name);
        const trimmed = value.trim();
        const lower = trimmed.toLowerCase();
        return [
            ...(name.toLowerCase().startsWith('on') ? [Finding.cases.Scripted.make({ detail: name })] : []),
            ...(local === 'href' && SCRIPT_SCHEME.test(value) ? [Finding.cases.Scripted.make({ detail: 'href:javascript' })] : []),
            ...(isImage && local === 'href' && String.isNonEmpty(trimmed) && !lower.startsWith('data:') && !(element.localName === 'feImage' && lower.startsWith('#')) ? [Finding.cases.ExternalImage.make({ href: trimmed })] : []),
        ];
    });
    const attrPaints = String.hasNonWhitespace(element.attributes['class'] ?? '') ? [] : PaintAttribute.literals.map((attribute) => [attribute, element.attributes[attribute] ?? ''] as const);
    const { style } = element.attributes;
    const styleDecls = style !== undefined && String.hasNonWhitespace(style) ? findAll(parseCss(style, { context: 'declarationList' }), (node) => node.type === 'Declaration') : [];
    const stylePaints = Array.filterMap(styleDecls, (node) => (node.type === 'Declaration' ? Result.succeed([node.property.toLowerCase(), generate(node.value)] as const) : Result.failVoid));
    const colorFindings = Array.filterMap([...attrPaints, ...stylePaints], ([attribute, raw]) => {
        const value = raw.trim();
        const lower = value.toLowerCase();
        return isPaintAttribute(attribute) && String.isNonEmpty(value) && !DYNAMIC_PAINTS.has(lower) && !lower.startsWith('url(') && !lower.startsWith('var(') ? Result.succeed(Finding.cases.FixedColor.make({ attribute, value })) : Result.failVoid;
    });
    return [...(element.localName === 'script' ? [Finding.cases.Scripted.make({ detail: 'script' })] : []), ...attrFindings, ...colorFindings];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Master };
