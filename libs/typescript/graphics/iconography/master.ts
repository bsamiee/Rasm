import { Box } from '@rasm/vector/box';
import * as CssTree from 'css-tree/dist/csstree.esm';
import { Array, Effect, FileSystem, Function, Match, Option, Order, Path, Predicate, pipe, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Xml } from 'effect/encoding';
import { _collections, type CustomPlugin, optimize, type PluginConfig } from 'svgo/browser';
import { IconographyError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECODER = new TextDecoder('utf-8', { fatal: true });
const ENCODER = new TextEncoder();
const XLINK_NS = 'http://www.w3.org/1999/xlink';
const CSS_UNITS = { px: 1, pt: 96 / 72, pc: 16, in: 96, cm: 96 / 2.54, mm: 96 / 25.4 } as const;
const EXECUTABLE_URL = /^(?:(?:javascript|vbscript):|data:\s*(?:text\/html|image\/svg\+xml|application\/xhtml\+xml)\s*[;,])/u;
const CURRENT_COLOR = /\bcurrentcolor\b/iu;
const COLOR_ATTRIBUTES = [..._collections.colorsProps, 'style'] as const;
const EVENT_ATTRIBUTES = new Set(Record.toEntries(_collections.attrsGroups).flatMap(([group, attrs]) => (group.endsWith('Event') ? [...attrs] : [])));
const DYNAMIC_PAINTS = new Set(['none', 'transparent', 'currentcolor', 'inherit', 'context-fill', 'context-stroke']);
const URI_ESCAPE = /[\t\r\n%#<>"{}|\\^`]/gu;

// --- [MODELS] --------------------------------------------------------------------------

const isPositive = Schema.is(Schema.Finite.check(Schema.isGreaterThan(0)));
const PaintAttribute = Schema.Literals(['fill', 'stroke']);
const isPaintAttribute = Schema.is(PaintAttribute);
const CssUnit = Schema.Literals(Struct.keys(CSS_UNITS));
const decodeLength = Schema.decodeUnknownOption(Schema.Union([Schema.TemplateLiteralParser([Schema.Finite, '%']), Schema.TemplateLiteralParser([Schema.Finite, CssUnit]), Schema.TemplateLiteralParser([Schema.Finite])]));
const Finding = Schema.TaggedUnion({ ExternalImage: { href: Schema.NonEmptyString }, Scripted: { detail: Schema.NonEmptyString }, MissingViewBox: {}, FixedColor: { attribute: PaintAttribute, value: Schema.NonEmptyString }, NonSquare: Box.Size.fields });

class Master extends Schema.Class<Master, { readonly brand: unique symbol }>('Master')({
    source: Schema.NonEmptyString,
    viewBox: Box,
    size: Box.Size,
    classes: Schema.Array(Schema.NonEmptyString),
    usesCurrentColor: Schema.Boolean,
    title: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    digest: Schema.NonEmptyString,
    baseDir: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    sourcePath: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    findings: Schema.Array(Finding),
}) {
    // --- [SCHEMAS]

    static readonly Finding = Finding;

    // --- [CONSTRUCTORS]

    static readonly parseSvgRoot = (source: string, subject: string, missingDetail = 'missing svg root element') =>
        Stream.make(source).pipe(
            Stream.pipeThroughChannel(Xml.decodeString({ namespaces: 'strict' })),
            Stream.pipeThroughChannel(Xml.elements(['{http://www.w3.org/2000/svg}svg'])),
            Stream.runCollect,
            Effect.mapBoth({ onSuccess: Array.head, onFailure: IconographyError.of({ _tag: 'Unreadable', detail: 'malformed svg' }, subject) }),
            Effect.flatMap(Effect.fromOption(IconographyError.of({ _tag: 'Unreadable', detail: missingDetail }, subject))),
        );

    static readonly descendants = (root: Xml.Element): readonly Xml.Element[] => [root, ...root.children.flatMap((child) => (Predicate.isString(child) ? [] : Master.descendants(child)))];

    static readonly parse = Effect.fn('Master.parse')(function* (input: string | Uint8Array, options?: { readonly baseDir?: string; readonly sourcePath?: string; readonly subject?: string }) {
        const digestService = yield* Digest.Digest;
        const baseDir = nonEmptyOption(options?.baseDir);
        const sourcePath = nonEmptyOption(options?.sourcePath);
        const subject = IconographyError.label('svg', options?.subject, sourcePath, baseDir);
        const decoded = yield* Predicate.isString(input) ? Effect.succeed(input.replace(/^\uFEFF/u, '')) : Effect.try({ try: () => DECODER.decode(input), catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid utf-8' }, subject) });
        yield* IconographyError.ensure(String.hasNonWhitespace(decoded), { _tag: 'Unreadable', detail: 'empty svg' }, subject);
        const root = yield* Master.parseSvgRoot(decoded, subject, 'root element is not svg');
        const rawViewBox = Option.getOrUndefined(Xml.attribute(root, '', 'viewBox'));
        const explicitViewBox = rawViewBox === undefined ? undefined : yield* parsePositiveViewBox(rawViewBox, subject);
        const explicitWidth = yield* parseLength(Option.getOrUndefined(Xml.attribute(root, '', 'width')), 'width', subject);
        const explicitHeight = yield* parseLength(Option.getOrUndefined(Xml.attribute(root, '', 'height')), 'height', subject);
        const resolved = yield* resolveGeometry(explicitViewBox, explicitWidth, explicitHeight, subject);
        const nodes = Master.descendants(root);
        const classes = pipe(
            nodes.flatMap((element) =>
                Option.getOrElse(Xml.attribute(element, '', 'class'), () => '')
                    .split(/\s+/u)
                    .filter(String.isNonEmpty),
            ),
            Array.dedupe,
            Array.sort(Order.String),
        );
        const title = Array.findFirst(root.children, (child) => (!Predicate.isString(child) && child.localName === 'title' ? Option.some(textOf(child).trim()) : Option.none())).pipe(Option.filter(String.isNonEmpty));
        const findings: Finding[] = [...(explicitViewBox === undefined ? [Finding.cases.MissingViewBox.make({})] : []), ...(resolved.size.width === resolved.size.height ? [] : [Finding.cases.NonSquare.make(resolved.size)]), ...nodes.flatMap(auditElement)];
        const digest = yield* digestService.digestHex(Digest.sha256, ENCODER.encode(decoded));
        return Master.make({ source: decoded, viewBox: resolved.viewBox, size: resolved.size, classes, usesCurrentColor: nodes.some(hasCurrentColor), title, digest, baseDir, sourcePath, findings });
    });

    static readonly fromFile = Effect.fn('Master.fromFile')(function* (filePath: string) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        return yield* Master.parse(yield* fs.readFile(filePath), { baseDir: path.dirname(filePath), sourcePath: filePath, subject: filePath });
    });

    // --- [OPERATIONS]

    optimize(options?: { readonly floatPrecision?: number; readonly removeTitle?: boolean }) {
        const plugins: PluginConfig[] = [{ name: 'preset-default', params: { ...(options?.floatPrecision === undefined ? {} : { floatPrecision: options.floatPrecision }), overrides: { inlineStyles: false } } }, 'removeScripts', ...(options?.removeTitle === true ? ['removeTitle' as const] : [])];
        return runTransform(this, plugins);
    }

    normalize() {
        const viewBox = this.viewBox.toViewBox();
        const normalizePlugin: CustomPlugin = {
            name: 'normalizeMaster',
            fn: () => ({
                element: {
                    enter: (node, parentNode) => {
                        Object.assign(node.attributes, parentNode.type === 'root' && node.attributes['viewBox'] === undefined ? { viewBox } : {});
                        Option.match(
                            Option.liftPredicate(node.attributes, (attrs) => !String.hasNonWhitespace(attrs['class'] ?? '')),
                            { onNone: Function.constVoid, onSome: normalizeElementPaints },
                        );
                    },
                },
            }),
        };
        return runTransform(this, ['removeScripts', normalizePlugin]);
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

type Finding = Master['findings'][number];

// --- [OPERATIONS] ----------------------------------------------------------------------

const nonEmptyOption = (value?: string): Option.Option<string> => Option.filter(Option.fromUndefinedOr(value?.trim()), String.isNonEmpty);
const runTransform = (master: Master, plugins: readonly PluginConfig[]) => {
    const baseDir = Option.getOrUndefined(master.baseDir);
    const sourcePath = Option.getOrUndefined(master.sourcePath);
    const subject = IconographyError.label('svg', undefined, master.sourcePath, master.baseDir);
    return Effect.try({ try: () => optimize(master.source, { multipass: true, plugins: [...plugins] }).data, catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, subject) }).pipe(
        Effect.flatMap((transformed) => Master.parse(transformed, { ...(baseDir === undefined ? {} : { baseDir }), ...(sourcePath === undefined ? {} : { sourcePath }), subject })),
    );
};
const parsePositiveViewBox = (raw: string, subject: string) =>
    Effect.fromResult(Box.parseViewBox(raw)).pipe(
        Effect.mapError(IconographyError.of({ _tag: 'Unreadable', detail: 'invalid viewBox' }, subject)),
        Effect.filterOrFail((box) => !box.isEmpty, IconographyError.of({ _tag: 'Unreadable', detail: 'invalid viewBox' }, subject)),
    );
const resolveGeometry = (explicitViewBox: Box | undefined, explicitWidth: number | undefined, explicitHeight: number | undefined, subject: string) =>
    Match.value({ viewBox: explicitViewBox, width: explicitWidth, height: explicitHeight }).pipe(
        Match.when({ width: Match.number, height: Match.number }, ({ width, height, viewBox }) => ({ size: { width, height }, viewBox: viewBox ?? Box.of(0, 0, width, height) })),
        Match.when({ viewBox: Match.defined, width: Match.number }, ({ viewBox, width }) => ({ size: { width, height: (width * viewBox.height) / viewBox.width }, viewBox })),
        Match.when({ viewBox: Match.defined, height: Match.number }, ({ viewBox, height }) => ({ size: { width: (height * viewBox.width) / viewBox.height, height }, viewBox })),
        Match.when({ viewBox: Match.defined }, ({ viewBox }) => ({ size: viewBox.size, viewBox })),
        Match.option,
        Effect.fromOption(IconographyError.of({ _tag: 'Unreadable', detail: 'missing positive dimensions' }, subject)),
    );
const textOf = (element: Xml.Element): string => element.children.map((child) => (Predicate.isString(child) ? child : textOf(child))).join('');
const parseLength = (raw: string | undefined, axis: 'width' | 'height', subject: string): Effect.Effect<number | undefined, IconographyError> =>
    Option.match(Option.fromUndefinedOr(raw), {
        onNone: () => Effect.undefined,
        onSome: (text) =>
            Option.match(decodeLength(text.trim().toLowerCase()), {
                onNone: IconographyError.of({ _tag: 'Unreadable', detail: `invalid ${axis}` }, subject),
                onSome: ([amount, unit]) => {
                    const pixels = unit === '%' ? amount : amount * (unit === undefined ? 1 : CSS_UNITS[unit]);
                    return isPositive(pixels) ? Effect.succeed(unit === '%' ? undefined : pixels) : IconographyError.of({ _tag: 'Unreadable', detail: `non-positive ${axis}` }, subject)();
                },
            }),
    });
const hasCurrentColor = (element: Xml.Element): boolean => (element.localName === 'style' && CURRENT_COLOR.test(textOf(element))) || COLOR_ATTRIBUTES.some((attr) => Option.exists(Xml.attribute(element, '', attr), (value) => CURRENT_COLOR.test(value)));
const isFixedPaint = (raw: string): boolean => {
    const lower = raw.trim().toLowerCase();
    return String.isNonEmpty(lower) && !DYNAMIC_PAINTS.has(lower) && !lower.startsWith('url(') && !lower.startsWith('var(');
};
const parseStyle = (raw: Option.Option<string>): Option.Option<CssTree.CssNode> =>
    raw.pipe(
        Option.filter(String.hasNonWhitespace),
        Option.flatMap((style) => Result.getSuccess(Result.try(() => CssTree.parse(style, { context: 'declarationList' })))),
    );

const normalizeElementPaints = (attributes: Record<string, string>) => {
    Object.assign(attributes, Record.fromEntries(PaintAttribute.literals.filter((key) => isFixedPaint(attributes[key] ?? '')).map((key) => [key, 'currentColor'] as const)));
    Option.fromUndefinedOr(attributes['style']).pipe(
        parseStyle,
        Option.match({
            onNone: Function.constVoid,
            onSome: (ast) => {
                CssTree.walk(ast, {
                    visit: 'Declaration',
                    enter: (node) => {
                        Object.assign(node, isPaintAttribute(node.property.toLowerCase()) && isFixedPaint(CssTree.generate(node.value)) ? { value: CssTree.parse('currentColor', { context: 'value' }) } : {});
                    },
                });
                Object.assign(attributes, { style: CssTree.generate(ast) });
            },
        }),
    );
};

const auditElement = (element: Xml.Element): readonly Finding[] => {
    const isImage = element.localName === 'image' || element.localName === 'feImage';
    const hrefFindings = Array.getSomes([Xml.attribute(element, '', 'href'), Xml.attribute(element, XLINK_NS, 'href')]).flatMap((value): readonly Finding[] => {
        const cleaned = value
            .replaceAll(/[\t\n\r]/gu, '')
            .trimStart()
            .toLowerCase();
        const trimmed = value.trim();
        return [
            ...(EXECUTABLE_URL.test(cleaned) ? [Finding.cases.Scripted.make({ detail: `href:${cleaned.slice(0, cleaned.indexOf(':'))}` })] : []),
            ...(isImage && String.isNonEmpty(trimmed) && !trimmed.toLowerCase().startsWith('data:') && !(element.localName === 'feImage' && trimmed.startsWith('#')) ? [Finding.cases.ExternalImage.make({ href: trimmed })] : []),
        ];
    });
    const eventFindings = Record.keys(element.attributes).flatMap((name): readonly Finding[] => (!name.includes(':') && EVENT_ATTRIBUTES.has(name.toLowerCase()) ? [Finding.cases.Scripted.make({ detail: name })] : []));
    const hasClass = Option.exists(Xml.attribute(element, '', 'class'), String.hasNonWhitespace);
    const attrPaints = hasClass ? [] : PaintAttribute.literals.map((attribute) => [attribute, Option.getOrElse(Xml.attribute(element, '', attribute), () => '')] as const);
    const stylePaints = Option.match(hasClass ? Option.none() : parseStyle(Xml.attribute(element, '', 'style')), {
        onNone: Array.empty<readonly [string, string]>,
        onSome: (ast) =>
            Array.filterMap(
                CssTree.findAll(ast, (node) => node.type === 'Declaration'),
                (node) => (node.type === 'Declaration' ? Result.succeed([node.property.toLowerCase(), CssTree.generate(node.value)] as const) : Result.failVoid),
            ),
    });
    const colorFindings = Array.filterMap([...attrPaints, ...stylePaints], ([attribute, raw]) => (isPaintAttribute(attribute) && isFixedPaint(raw) ? Result.succeed(Finding.cases.FixedColor.make({ attribute, value: raw.trim() })) : Result.failVoid));
    return [...(element.localName === 'script' ? [Finding.cases.Scripted.make({ detail: 'script' })] : []), ...hrefFindings, ...eventFindings, ...colorFindings];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Master };
