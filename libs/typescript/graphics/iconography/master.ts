import { hash } from 'node:crypto';
import { generate, parse as parseCss, walk } from 'css-tree';
import { Array, Effect, FileSystem, Match, Option, Order, Path, Record, Result, Schema, Stream, String } from 'effect';
import { Xml } from 'effect/encoding';
import { _collections, optimize, type PluginConfig } from 'svgo';
import { IconographyError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECODER = new TextDecoder('utf-8', { fatal: true });
const CSS_UNITS: Readonly<Record<string, number>> = { px: 1, pt: 96 / 72, pc: 16, in: 96, cm: 96 / 2.54, mm: 96 / 25.4 };
const VIEW_BOX = /^\s*(?<x>[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)(?:\s*,\s*|\s+)(?<y>[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)(?:\s*,\s*|\s+)(?<width>[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)(?:\s*,\s*|\s+)(?<height>[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)\s*$/u;
const SCRIPT_SCHEME = /^\s*javascript:/iu;
const CURRENT_COLOR = /\bcurrentcolor\b/iu;
const PAINT_ATTRIBUTES = ['fill', 'stroke'] as const;
const COLOR_ATTRIBUTES = _collections.colorsProps.union(new Set(['style']));
const DYNAMIC_PAINTS = new Set(['none', 'transparent', 'currentcolor', 'inherit', 'context-fill', 'context-stroke']);
const URI_ESCAPE = /[\r\n%#<>"{}|\\^`]/gu;

// --- [MODELS] --------------------------------------------------------------------------

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const Box = Schema.Struct({ x: Schema.Finite, y: Schema.Finite, width: Positive, height: Positive });
const Size = Schema.Struct({ width: Positive, height: Positive });
const Finding = Schema.TaggedUnion({
    ExternalImage: { href: Schema.NonEmptyString },
    Scripted: { detail: Schema.NonEmptyString },
    MissingViewBox: {},
    FixedColor: { attribute: Schema.Literals(PAINT_ATTRIBUTES), value: Schema.NonEmptyString },
    NonSquare: { width: Positive, height: Positive },
});
const decodeBox = Schema.decodeUnknownOption(Box);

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
        const subject = Option.fromUndefinedOr(options?.subject?.trim()).pipe(
            Option.filter(String.isNonEmpty),
            Option.orElse(() => baseDir),
            Option.getOrElse(() => 'svg'),
        );
        const decoded = typeof input === 'string' ? input.replace(/^\uFEFF/u, '') : yield* Effect.try({ try: () => DECODER.decode(input), catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid utf-8' }, subject) });
        if (!String.isNonEmpty(decoded.trim())) {
            return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'empty svg' }, subject)();
        }
        const root = yield* parseSvgRoot(decoded, subject);
        const explicitViewBox = yield* parseViewBox(root.attributes['viewBox'], subject);
        const explicitWidth = yield* Effect.fromResult(parseLength(root.attributes['width'], 'width', subject));
        const explicitHeight = yield* Effect.fromResult(parseLength(root.attributes['height'], 'height', subject));
        const resolved = yield* resolveDimensions(explicitViewBox, explicitWidth, explicitHeight, subject);
        const nodes = descendants(root);
        const classes = Array.sort(Array.dedupe(nodes.flatMap((element) => (element.attributes['class'] ?? '').split(/\s+/u).filter(String.isNonEmpty))), Order.String);
        const usesCurrentColor = nodes.some(hasCurrentColor);
        const title = Array.findFirst(root.children.filter(isElement), (element) => element.localName === 'title').pipe(
            Option.map((element) => textOf(element).trim()),
            Option.filter(String.isNonEmpty),
        );
        const findings: (typeof Finding.Type)[] = [...(Option.isSome(explicitViewBox) ? [] : [Finding.cases.MissingViewBox.make({})]), ...(resolved.size.width === resolved.size.height ? [] : [Finding.cases.NonSquare.make(resolved.size)]), ...nodes.flatMap(auditElement)];
        return Master.make({
            source: decoded,
            viewBox: resolved.viewBox,
            size: resolved.size,
            classes,
            usesCurrentColor,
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
        return Effect.try({
            try: () => optimize(this.source, { multipass: true, plugins }).data,
            catch: IconographyError.of(
                { _tag: 'Render', tool: 'svgo' },
                Option.getOrElse(this.baseDir, () => 'svg'),
            ),
        }).pipe(Effect.flatMap((optimized) => Master.parse(optimized, Option.match(this.baseDir, { onNone: () => undefined, onSome: (baseDir) => ({ baseDir }) }))));
    }

    toDataUri() {
        return `data:image/svg+xml,${this.source.trim().replaceAll(URI_ESCAPE, encodeURIComponent)}`;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isElement = (child: Xml.Element | string): child is Xml.Element => typeof child !== 'string';

const descendants = (root: Xml.Element): readonly Xml.Element[] => [root, ...root.children.filter(isElement).flatMap(descendants)];

const textOf = (element: Xml.Element): string => element.children.map((child) => (typeof child === 'string' ? child : textOf(child))).join('');

const isXmlns = (name: string) => name === 'xmlns' || name.startsWith('xmlns:');

const attrLocalName = (name: string) => name.slice(name.indexOf(':') + 1);

const parseSvgRoot = (decoded: string, subject: string) =>
    Stream.make(decoded).pipe(
        Stream.pipeThroughChannel(Xml.decodeString({ namespaces: 'strict' })),
        Stream.pipeThroughChannel(Xml.elements(['{http://www.w3.org/2000/svg}svg'])),
        Stream.runHead,
        Effect.mapError(IconographyError.of({ _tag: 'Unreadable', detail: 'malformed svg' }, subject)),
        Effect.flatMap(Effect.fromOption(() => IconographyError.of({ _tag: 'Unreadable', detail: 'root element is not svg' }, subject)())),
    );

const parseViewBox = (raw: string | undefined, subject: string) => {
    if (raw === undefined) {
        return Effect.succeedNone;
    }
    const parsed = Option.flatMap(Option.fromNullishOr(VIEW_BOX.exec(raw)?.groups), (groups) => decodeBox({ x: Number(groups['x']), y: Number(groups['y']), width: Number(groups['width']), height: Number(groups['height']) }));
    return Effect.fromOption(parsed, () => IconographyError.of({ _tag: 'Unreadable', detail: 'invalid viewBox' }, subject)()).pipe(Effect.asSome);
};

const parseLength = (raw: string | undefined, axis: 'width' | 'height', subject: string): Result.Result<Option.Option<number>, IconographyError> => {
    if (raw === undefined) {
        return Result.succeed(Option.none());
    }
    const invalid = IconographyError.of({ _tag: 'Unreadable', detail: `invalid ${axis}` }, subject);
    const ast = Result.try({ try: () => parseCss(raw.trim(), { context: 'value' }), catch: invalid });
    if (Result.isFailure(ast) || ast.success.type !== 'Value') {
        return Result.fail(invalid());
    }
    const [node, extra] = ast.success.children.toArray();
    if (node === undefined || extra !== undefined) {
        return Result.fail(invalid());
    }
    if (node.type === 'Percentage') {
        return Result.succeed(Option.none());
    }
    const scaled = Match.value(node).pipe(
        Match.when({ type: 'Number' }, ({ value }) => Option.some(Number(value))),
        Match.when({ type: 'Dimension' }, ({ value, unit }) => Option.map(Record.get(CSS_UNITS, unit.toLowerCase()), (factor) => Number(value) * factor)),
        Match.orElse(() => Option.none<number>()),
    );
    if (Option.isNone(scaled)) {
        return Result.fail(invalid());
    }
    return Number.isFinite(scaled.value) && scaled.value > 0 ? Result.succeed(scaled) : Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: `non-positive ${axis}` }, subject)());
};

const resolveDimensions = (explicitViewBox: Option.Option<typeof Box.Type>, explicitWidth: Option.Option<number>, explicitHeight: Option.Option<number>, subject: string) =>
    Match.value({
        viewBox: Option.getOrUndefined(explicitViewBox),
        width: Option.getOrUndefined(explicitWidth),
        height: Option.getOrUndefined(explicitHeight),
    }).pipe(
        Match.when({ width: Match.number, height: Match.number }, ({ width, height, viewBox }) => ({ size: { width, height }, viewBox: viewBox ?? { x: 0, y: 0, width, height } })),
        Match.when({ viewBox: Match.defined, width: Match.number }, ({ viewBox, width }) => ({ size: { width, height: (width * viewBox.height) / viewBox.width }, viewBox })),
        Match.when({ viewBox: Match.defined, height: Match.number }, ({ viewBox, height }) => ({ size: { width: (height * viewBox.width) / viewBox.height, height }, viewBox })),
        Match.when({ viewBox: Match.defined }, ({ viewBox }) => ({ size: { width: viewBox.width, height: viewBox.height }, viewBox })),
        Match.option,
        Effect.fromOption(() => IconographyError.of({ _tag: 'Unreadable', detail: 'missing positive dimensions' }, subject)()),
    );

const hasCurrentColor = (element: Xml.Element) => {
    if (element.localName === 'style' && CURRENT_COLOR.test(textOf(element))) {
        return true;
    }
    return Record.toEntries(element.attributes).some(([name, value]) => !isXmlns(name) && COLOR_ATTRIBUTES.has(attrLocalName(name).toLowerCase()) && CURRENT_COLOR.test(value));
};

const isFixedPaint = (value: string) => {
    const lower = value.toLowerCase();
    return String.isNonEmpty(value) && !DYNAMIC_PAINTS.has(lower) && !lower.startsWith('url(') && !lower.startsWith('var(');
};

const auditScripted = (element: Xml.Element, attrs: readonly (readonly [string, string])[]): readonly (typeof Finding.Type)[] => [
    ...(element.localName === 'script' ? [Finding.cases.Scripted.make({ detail: 'script' })] : []),
    ...attrs.filter(([name]) => name.toLowerCase().startsWith('on')).map(([name]) => Finding.cases.Scripted.make({ detail: name })),
    ...attrs.filter(([name, value]) => attrLocalName(name) === 'href' && SCRIPT_SCHEME.test(value)).map(() => Finding.cases.Scripted.make({ detail: 'href:javascript' })),
];

const auditExternal = (element: Xml.Element, attrs: readonly (readonly [string, string])[]): readonly (typeof Finding.Type)[] => {
    if (element.localName !== 'image' && element.localName !== 'feImage') {
        return [];
    }
    const isFeImage = element.localName === 'feImage';
    return Array.filterMap(attrs, ([name, value]) => {
        const trimmed = value.trim();
        const lower = trimmed.toLowerCase();
        return attrLocalName(name) === 'href' && String.isNonEmpty(trimmed) && !lower.startsWith('data:') && !(isFeImage && lower.startsWith('#')) ? Result.succeed(Finding.cases.ExternalImage.make({ href: trimmed })) : Result.failVoid;
    });
};

const extractStylePaints = (style: string): readonly (typeof Finding.Type)[] => {
    const findings: (typeof Finding.Type)[] = [];
    walk(parseCss(style, { context: 'declarationList' }), {
        visit: 'Declaration',
        enter: (node) => {
            const attribute = node.property.toLowerCase();
            const value = generate(node.value).trim();
            if ((attribute === 'fill' || attribute === 'stroke') && isFixedPaint(value)) {
                findings.push(Finding.cases.FixedColor.make({ attribute, value }));
            }
        },
    });
    return findings;
};

const auditFixedColors = (element: Xml.Element): readonly (typeof Finding.Type)[] => {
    const hasClass = String.isNonEmpty((element.attributes['class'] ?? '').trim());
    const attrFixed = hasClass
        ? []
        : Array.filterMap(PAINT_ATTRIBUTES, (attribute) => {
              const value = (element.attributes[attribute] ?? '').trim();
              return isFixedPaint(value) ? Result.succeed(Finding.cases.FixedColor.make({ attribute, value })) : Result.failVoid;
          });
    const { style } = element.attributes;
    const styleFixed = style !== undefined && String.isNonEmpty(style.trim()) ? extractStylePaints(style) : [];
    return [...attrFixed, ...styleFixed];
};

const auditElement = (element: Xml.Element): readonly (typeof Finding.Type)[] => {
    const attrs = Record.toEntries(element.attributes);
    return [...auditScripted(element, attrs), ...auditExternal(element, attrs), ...auditFixedColors(element)];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Master };
