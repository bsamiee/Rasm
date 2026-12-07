import { Box } from '@rasm/vector/box';
import * as CssTree from 'css-tree';
import { Array, Boolean, Effect, FileSystem, Function, Match, Option, Order, Path, pipe, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Xml } from 'effect/encoding';
import { _collections, type CustomPlugin, optimize, type PluginConfig } from 'svgo';
import { IconographyError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECODER = new TextDecoder('utf-8', { fatal: true });
const ENCODER = new TextEncoder();
const CSS_UNITS = { px: 1, pt: 96 / 72, pc: 16, in: 96, cm: 96 / 2.54, mm: 96 / 25.4 } as const;
const SCRIPT_SCHEME = /^\s*javascript:/iu;
const CURRENT_COLOR = /\bcurrentcolor\b/iu;
const COLOR_ATTRIBUTES = _collections.colorsProps.union(new Set(['style']));
const EVENT_ATTRIBUTES = new Set(Record.toEntries(_collections.attrsGroups).flatMap(([group, attrs]) => (group.endsWith('Event') ? [...attrs] : [])));
const DYNAMIC_PAINTS = new Set(['none', 'transparent', 'currentcolor', 'inherit', 'context-fill', 'context-stroke']);
const URI_ESCAPE = /[\r\n%#<>"{}|\\^`]/gu;

// --- [MODELS] --------------------------------------------------------------------------

const isPositive = Schema.is(Schema.Finite.check(Schema.isGreaterThan(0)));
const PaintAttribute = Schema.Literals(['fill', 'stroke']);
const isPaintAttribute = Schema.is(PaintAttribute);
const CssUnit = Schema.Literals(Struct.keys(CSS_UNITS));
const decodeLength = Schema.decodeUnknownOption(Schema.Union([Schema.TemplateLiteralParser([Schema.Finite, '%']), Schema.TemplateLiteralParser([Schema.Finite, CssUnit]), Schema.TemplateLiteralParser([Schema.Finite])]));
const Finding = Schema.TaggedUnion({
    ExternalImage: { href: Schema.NonEmptyString },
    Scripted: { detail: Schema.NonEmptyString },
    MissingViewBox: {},
    FixedColor: { attribute: PaintAttribute, value: Schema.NonEmptyString },
    NonSquare: Box.Size.fields,
});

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

    static readonly parse = Effect.fn('Master.parse')(function* (input: string | Uint8Array, options?: { readonly baseDir?: string; readonly sourcePath?: string; readonly subject?: string }) {
        const digestService = yield* Digest.Digest;
        const baseDir = nonEmptyOption(options?.baseDir);
        const sourcePath = nonEmptyOption(options?.sourcePath);
        const subject = Option.getOrElse(Option.firstSomeOf([nonEmptyOption(options?.subject), sourcePath, baseDir]), () => 'svg');
        const decoded = yield* (typeof input === 'string' ? Effect.succeed(input.replace(/^\uFEFF/u, '')) : Effect.try({ try: () => DECODER.decode(input), catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid utf-8' }, subject) })).pipe(
            Effect.filterOrFail(String.hasNonWhitespace, IconographyError.of({ _tag: 'Unreadable', detail: 'empty svg' }, subject)),
        );
        const root = yield* Stream.make(decoded).pipe(
            Stream.pipeThroughChannel(Xml.decodeString({ namespaces: 'strict' })),
            Stream.pipeThroughChannel(Xml.elements(['{http://www.w3.org/2000/svg}svg'])),
            Stream.runCollect,
            Effect.mapBoth({ onSuccess: Array.head, onFailure: IconographyError.of({ _tag: 'Unreadable', detail: 'malformed svg' }, subject) }),
            Effect.flatMap(Effect.fromOption(IconographyError.of({ _tag: 'Unreadable', detail: 'root element is not svg' }, subject))),
        );
        const rawViewBox = root.attributes['viewBox'];
        const explicitViewBox = rawViewBox === undefined ? undefined : yield* parsePositiveViewBox(rawViewBox, subject);
        const explicitWidth = yield* parseLength(root.attributes['width'], 'width', subject);
        const explicitHeight = yield* parseLength(root.attributes['height'], 'height', subject);
        const resolved = yield* resolveGeometry(explicitViewBox, explicitWidth, explicitHeight, subject);
        const nodes = descendants(root);
        const classes = pipe(
            nodes.flatMap((element) => (element.attributes['class'] ?? '').split(/\s+/u).filter(String.isNonEmpty)),
            Array.dedupe,
            Array.sort(Order.String),
        );
        const title = Array.findFirst(root.children, (child) => (typeof child !== 'string' && child.localName === 'title' ? Option.some(textOf(child).trim()) : Option.none())).pipe(Option.filter(String.isNonEmpty));
        const findings: (typeof Finding.Type)[] = [...(explicitViewBox === undefined ? [Finding.cases.MissingViewBox.make({})] : []), ...(resolved.size.width === resolved.size.height ? [] : [Finding.cases.NonSquare.make(resolved.size)]), ...nodes.flatMap(auditElement)];
        const digest = yield* digestService.digestHex(Digest.sha256, ENCODER.encode(decoded));
        return Master.make({
            source: decoded,
            viewBox: resolved.viewBox,
            size: resolved.size,
            classes,
            usesCurrentColor: nodes.some(hasCurrentColor),
            title,
            digest,
            baseDir,
            sourcePath,
            findings,
        });
    });

    static readonly fromFile = Effect.fn('Master.fromFile')(function* (filePath: string) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const bytes = yield* fs.readFile(filePath);
        return yield* Master.parse(bytes, { baseDir: path.dirname(filePath), sourcePath: filePath, subject: filePath });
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
        return runTransform(this, plugins);
    }

    normalize() {
        const viewBox = this.viewBox.toViewBox();
        const normalizePlugin: CustomPlugin = {
            name: 'normalizeMaster',
            fn: () => ({
                element: {
                    enter: (node, parentNode) => {
                        Boolean.match(parentNode.type === 'root' && node.attributes['viewBox'] === undefined, {
                            onFalse: Function.constVoid,
                            onTrue: () => {
                                Object.assign(node.attributes, { viewBox });
                            },
                        });
                        Boolean.match(String.hasNonWhitespace(node.attributes['class'] ?? ''), {
                            onTrue: Function.constVoid,
                            onFalse: () => normalizeElementPaints(node.attributes),
                        });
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const nonEmptyOption = (value?: string): Option.Option<string> => Option.filter(Option.fromUndefinedOr(value?.trim()), String.isNonEmpty);

const runTransform = (master: Master, plugins: readonly PluginConfig[]) => {
    const baseDir = Option.getOrUndefined(master.baseDir);
    const sourcePath = Option.getOrUndefined(master.sourcePath);
    const subject = sourcePath ?? baseDir ?? 'svg';
    return Effect.try({
        try: () => optimize(master.source, { multipass: true, plugins: [...plugins] }).data,
        catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, subject),
    }).pipe(
        Effect.flatMap((transformed) =>
            Master.parse(transformed, {
                ...(baseDir === undefined ? {} : { baseDir }),
                ...(sourcePath === undefined ? {} : { sourcePath }),
                subject,
            }),
        ),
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

const descendants = (root: Xml.Element): readonly Xml.Element[] => [root, ...root.children.flatMap((child) => (typeof child === 'string' ? [] : descendants(child)))];

const textOf = (element: Xml.Element): string => element.children.map((child) => (typeof child === 'string' ? child : textOf(child))).join('');

const attrLocalName = (name: string): string => name.slice(name.indexOf(':') + 1);

const parseLength = (raw: string | undefined, axis: 'width' | 'height', subject: string): Effect.Effect<number | undefined, IconographyError> =>
    Option.match(Option.fromUndefinedOr(raw), {
        onNone: () => Effect.undefined,
        onSome: (text) =>
            Option.match(decodeLength(text.trim().toLowerCase()), {
                onNone: IconographyError.of({ _tag: 'Unreadable', detail: `invalid ${axis}` }, subject),
                onSome: ([amount, unit]) => {
                    const pixels = unit === '%' ? amount : amount * (unit === undefined ? 1 : CSS_UNITS[unit]);
                    return Boolean.match(isPositive(pixels), {
                        onFalse: IconographyError.of({ _tag: 'Unreadable', detail: `non-positive ${axis}` }, subject),
                        onTrue: () => (unit === '%' ? Effect.undefined : Effect.succeed(pixels)),
                    });
                },
            }),
    });

const hasCurrentColor = (element: Xml.Element): boolean => (element.localName === 'style' && CURRENT_COLOR.test(textOf(element))) || Record.toEntries(element.attributes).some(([name, value]) => !name.startsWith('xmlns:') && COLOR_ATTRIBUTES.has(attrLocalName(name).toLowerCase()) && CURRENT_COLOR.test(value));

const isFixedPaint = (raw: string): boolean => {
    const value = raw.trim();
    const lower = value.toLowerCase();
    return String.isNonEmpty(value) && !DYNAMIC_PAINTS.has(lower) && !lower.startsWith('url(') && !lower.startsWith('var(');
};

const normalizeElementPaints = (attributes: Record<string, string>) => {
    Object.assign(attributes, Record.fromEntries(PaintAttribute.literals.filter((key) => isFixedPaint(attributes[key] ?? '')).map((key) => [key, 'currentColor'] as const)));
    Option.fromUndefinedOr(attributes['style']).pipe(
        Option.filter(String.hasNonWhitespace),
        Option.flatMap((style) => Result.getSuccess(Result.try(() => CssTree.parse(style, { context: 'declarationList' })))),
        Option.match({
            onNone: Function.constVoid,
            onSome: (ast) => {
                CssTree.walk(ast, {
                    visit: 'Declaration',
                    enter: (node) => {
                        Boolean.match(isPaintAttribute(node.property.toLowerCase()) && isFixedPaint(CssTree.generate(node.value)), {
                            onFalse: Function.constVoid,
                            onTrue: () => {
                                Object.assign(node, { value: CssTree.parse('currentColor', { context: 'value' }) });
                            },
                        });
                    },
                });
                Object.assign(attributes, { style: CssTree.generate(ast) });
            },
        }),
    );
};

const auditElement = (element: Xml.Element): readonly (typeof Finding.Type)[] => {
    const isImage = element.localName === 'image' || element.localName === 'feImage';
    const attrFindings = Record.toEntries(element.attributes).flatMap(([name, value]): readonly (typeof Finding.Type)[] => {
        const local = attrLocalName(name);
        const trimmed = value.trim();
        const lower = trimmed.toLowerCase();
        return [
            ...(EVENT_ATTRIBUTES.has(name.toLowerCase()) ? [Finding.cases.Scripted.make({ detail: name })] : []),
            ...(local === 'href' && SCRIPT_SCHEME.test(value) ? [Finding.cases.Scripted.make({ detail: 'href:javascript' })] : []),
            ...(isImage && local === 'href' && String.isNonEmpty(trimmed) && !lower.startsWith('data:') && !(element.localName === 'feImage' && lower.startsWith('#')) ? [Finding.cases.ExternalImage.make({ href: trimmed })] : []),
        ];
    });
    const hasClass = String.hasNonWhitespace(element.attributes['class'] ?? '');
    const attrPaints = hasClass ? [] : PaintAttribute.literals.map((attribute) => [attribute, element.attributes[attribute] ?? ''] as const);
    const { style } = element.attributes;
    const styleAst = !hasClass && style !== undefined && String.hasNonWhitespace(style) ? Result.try(() => CssTree.parse(style, { context: 'declarationList' })) : Result.failVoid;
    const stylePaints = Result.match(styleAst, {
        onFailure: Array.empty<readonly [string, string]>,
        onSuccess: (ast) =>
            Array.filterMap(
                CssTree.findAll(ast, (node) => node.type === 'Declaration'),
                (node) => (node.type === 'Declaration' ? Result.succeed([node.property.toLowerCase(), CssTree.generate(node.value)] as const) : Result.failVoid),
            ),
    });
    const colorFindings = Array.filterMap([...attrPaints, ...stylePaints], ([attribute, raw]) => (isPaintAttribute(attribute) && isFixedPaint(raw) ? Result.succeed(Finding.cases.FixedColor.make({ attribute, value: raw.trim() })) : Result.failVoid));
    return [...(element.localName === 'script' ? [Finding.cases.Scripted.make({ detail: 'script' })] : []), ...attrFindings, ...colorFindings];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Master };
