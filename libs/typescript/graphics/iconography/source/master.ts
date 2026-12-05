import { hash } from 'node:crypto';
import { DOMParser, type Element, MIME_TYPE, NAMESPACE, Node, onErrorStopParsing } from '@xmldom/xmldom';
import { Array, Effect, FileSystem, Match, Option, Order, Path, Predicate, Record, Result, Schema, String } from 'effect';
import { optimize, type PluginConfig } from 'svgo';
import { IconographyError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECODER = new TextDecoder('utf-8', { fatal: true });
const CSS_UNITS: Readonly<Record<string, number>> = { '': 1, px: 1, pt: 96 / 72, pc: 16, in: 96, cm: 96 / 2.54, mm: 96 / 25.4 };
const VIEW_BOX = /^\s*(?<x>[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)(?:\s*,\s*|\s+)(?<y>[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)(?:\s*,\s*|\s+)(?<width>[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)(?:\s*,\s*|\s+)(?<height>[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)\s*$/u;
const LENGTH = /^\s*(?<amount>[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)(?<unit>[a-zA-Z%]*)\s*$/u;
const SCRIPT_SCHEME = /^\s*javascript:/iu;
const CURRENT_COLOR = /\bcurrentcolor\b/iu;
const STYLE_PAINT = /(?:^|;)\s*(?<property>fill|stroke)\s*:\s*(?<value>[^;]+)/giu;
const PAINT_ATTRIBUTES = ['fill', 'stroke'] as const;
const COLOR_ATTRIBUTES = new Set(['fill', 'stroke', 'color', 'stop-color', 'flood-color', 'lighting-color', 'style']);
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
        const subject = Option.getOrElse(Option.filter(Option.fromUndefinedOr(options?.subject?.trim()), String.isNonEmpty), () => Option.getOrElse(baseDir, () => 'svg'));
        const decoded = typeof input === 'string' ? input.replace(/^\uFEFF/u, '') : yield* Effect.try({ try: () => DECODER.decode(input), catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid utf-8' }, subject) });
        if (!String.isNonEmpty(decoded.trim())) {
            return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'empty svg' }, subject)();
        }
        const root = yield* Effect.try({
            try: () => new DOMParser({ onError: onErrorStopParsing }).parseFromString(decoded, MIME_TYPE.XML_SVG_IMAGE).documentElement,
            catch: IconographyError.of({ _tag: 'Unreadable', detail: 'malformed svg' }, subject),
        }).pipe(
            Effect.filterOrFail(
                (element): element is Element => element?.localName === 'svg' && element.namespaceURI === NAMESPACE.SVG,
                () => IconographyError.of({ _tag: 'Unreadable', detail: 'root element is not svg' }, subject)(),
            ),
        );
        const rawViewBox = root.getAttribute('viewBox');
        const explicitViewBox = yield* rawViewBox === null
            ? Effect.succeedNone
            : Effect.fromOption(
                  Option.flatMap(Option.fromNullishOr(VIEW_BOX.exec(rawViewBox)?.groups), (groups) => {
                      const [x, y, width, height] = [Number(groups['x']), Number(groups['y']), Number(groups['width']), Number(groups['height'])];
                      return Number.isFinite(x) && Number.isFinite(y) && Number.isFinite(width) && Number.isFinite(height) && width > 0 && height > 0 ? Option.some({ x, y, width, height }) : Option.none();
                  }),
                  () => IconographyError.of({ _tag: 'Unreadable', detail: 'invalid viewBox' }, subject)(),
              ).pipe(Effect.asSome);
        const explicitWidth = yield* Effect.fromResult(parseLength(root.getAttribute('width'), 'width', subject));
        const explicitHeight = yield* Effect.fromResult(parseLength(root.getAttribute('height'), 'height', subject));
        const resolved = yield* Match.value({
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
        const nodes = elements(root);
        const classes = Array.sort(Array.dedupe(nodes.flatMap((element) => (element.getAttribute('class') ?? '').split(/\s+/u).filter(String.isNonEmpty))), Order.String);
        const usesCurrentColor = nodes.some((element) => {
            if (element.localName === 'style' && CURRENT_COLOR.test(element.textContent ?? '')) {
                return true;
            }
            return elementAttributes(element).some(({ localName, value }) => COLOR_ATTRIBUTES.has((localName ?? '').toLowerCase()) && CURRENT_COLOR.test(value));
        });
        const title = Array.findFirst(nodes, (element) => element.parentNode === root && element.localName === 'title').pipe(
            Option.map((element) => (element.textContent ?? '').trim()),
            Option.filter(String.isNonEmpty),
        );
        const findings: (typeof Finding.Type)[] = [
            ...(Option.isSome(explicitViewBox) ? [] : [Finding.cases.MissingViewBox.make({})]),
            ...(resolved.size.width === resolved.size.height ? [] : [Finding.cases.NonSquare.make(resolved.size)]),
            ...nodes.flatMap((element) => {
                const attrs = elementAttributes(element);
                const scripted = [
                    ...(element.localName === 'script' ? [Finding.cases.Scripted.make({ detail: 'script' })] : []),
                    ...attrs.filter(({ name }) => name.toLowerCase().startsWith('on')).map(({ name }) => Finding.cases.Scripted.make({ detail: name })),
                    ...attrs.filter(({ localName, value }) => localName === 'href' && SCRIPT_SCHEME.test(value)).map(({ localName }) => Finding.cases.Scripted.make({ detail: `${localName}:javascript` })),
                ];
                const external =
                    element.localName === 'image' || element.localName === 'feImage'
                        ? attrs
                              .filter(({ localName, value }) => {
                                  const trimmed = value.trim();
                                  const lower = trimmed.toLowerCase();
                                  return localName === 'href' && String.isNonEmpty(trimmed) && !lower.startsWith('data:') && !(element.localName === 'feImage' && lower.startsWith('#'));
                              })
                              .map(({ value }) => Finding.cases.ExternalImage.make({ href: value.trim() }))
                        : [];
                const hasClass = String.isNonEmpty((element.getAttribute('class') ?? '').trim());
                const attrFixed = hasClass
                    ? []
                    : PAINT_ATTRIBUTES.flatMap((attribute) => {
                          const value = (element.getAttribute(attribute) ?? '').trim();
                          return isFixedPaint(value) ? [Finding.cases.FixedColor.make({ attribute, value })] : [];
                      });
                const styleFixed = Array.fromIterable((element.getAttribute('style') ?? '').matchAll(STYLE_PAINT)).flatMap(({ groups }) => {
                    const property = groups?.['property']?.toLowerCase();
                    const value = groups?.['value']?.replace(/\s*!important\s*$/iu, '').trim() ?? '';
                    return (property === 'fill' || property === 'stroke') && isFixedPaint(value) ? [Finding.cases.FixedColor.make({ attribute: property, value })] : [];
                });
                return [...scripted, ...external, ...attrFixed, ...styleFixed];
            }),
        ];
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

const parseLength = (raw: string | null, axis: 'width' | 'height', subject: string): Result.Result<Option.Option<number>, IconographyError> => {
    if (raw === null) {
        return Result.succeed(Option.none());
    }
    const groups = LENGTH.exec(raw)?.groups;
    const unit = groups?.['unit']?.toLowerCase();
    if (unit === '%') {
        return Result.succeed(Option.none());
    }
    const factor = unit === undefined ? Option.none() : Record.get(CSS_UNITS, unit);
    if (Option.isNone(factor)) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: `invalid ${axis}` }, subject)());
    }
    const value = Number(groups?.['amount']) * factor.value;
    return Number.isFinite(value) && value > 0 ? Result.succeed(Option.some(value)) : Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: `non-positive ${axis}` }, subject)());
};

const elements = (root: Element): readonly Element[] => {
    const children = Array.makeBy(root.childNodes.length, (index) => root.childNodes.item(index)).filter((node): node is Element => node?.nodeType === Node.ELEMENT_NODE);
    return [root, ...children.flatMap(elements)];
};

const elementAttributes = (element: Element) => Array.makeBy(element.attributes.length, (index) => element.attributes.item(index)).filter(Predicate.isNotNull);

const isFixedPaint = (value: string) => {
    const lower = value.toLowerCase();
    return String.isNonEmpty(value) && !DYNAMIC_PAINTS.has(lower) && !lower.startsWith('url(') && !lower.startsWith('var(');
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Master };
