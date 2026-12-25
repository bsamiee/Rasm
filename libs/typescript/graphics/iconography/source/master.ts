import { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Effect, Function, flow, Option, Order, Predicate, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { type Config, optimize, type PluginConfig } from 'svgo/browser';
import { MIMEType } from 'whatwg-mimetype';
import { IconographyError } from '#/errors';
import { CssPaints } from '#/source/css-paints';
import { generate } from '#css-tree';

// --- [VALUES] --------------------------------------------------------------------------

const NAMESPACE = 'http://www.w3.org/2000/svg';
const URI_ESCAPE = /[\t\n\r"#%<>\\^`\{\|\}]/gv;

// --- [TYPES] ---------------------------------------------------------------------------

const PaintAttribute = Schema.Literals(['fill', 'stroke']);
const Dimension = Length.Css.check(Schema.makeFilter(({ value }) => value > 0, { expected: 'positive length' }));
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
    width: Schema.OptionFromOptionalKey(Schema.Union([Length, Length.Percentage])),
    height: Schema.OptionFromOptionalKey(Schema.Union([Length, Length.Percentage])),
    viewBox: Box.NonEmpty,
    preserveAspectRatio: Schema.OptionFromOptionalKey(Transform.Alignment),
    sourcePath: Schema.OptionFromOptionalKey(Schema.NonEmptyString),
    opticalSize: Schema.OptionFromOptionalKey(Schema.Finite),
}) {
    static readonly Finding = Finding;

    static readonly serialize = (root: Xml.Element): Effect.Effect<string> => Stream.fromArray(Xml.toEvents({ ...root, attributes: { xmlns: NAMESPACE, ...root.attributes } })).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.orDie);

    static readonly parse = (input: string | Uint8Array, { sourcePath = Option.none(), opticalSize = Option.none() }: Partial<Pick<Master, 'sourcePath' | 'opticalSize'>> = {}): Result.Result<Master, IconographyError> =>
        Result.gen(function* () {
            const subject = Option.getOrElse(sourcePath, () => 'svg');
            const malformed = IconographyError.from({ _tag: 'Malformed', format: 'svg' }, subject);
            const root = yield* Xml.parse(input, { namespaces: 'strict' }).pipe(
                Result.mapError(malformed),
                Result.filterOrFail(
                    ({ namespace, localName }) => namespace === NAMESPACE && localName === 'svg',
                    () => malformed(),
                ),
            );
            const attribute = <A>(name: string, decode: (raw: string) => Result.Result<A, Schema.SchemaError>) => Result.transposeMapOption(Record.get(root.attributes, name), (value) => Result.mapError(decode(value), IconographyError.from({ _tag: 'Attribute', name, value }, subject)));
            const { viewBox, ...dimensions } = yield* Result.all({ viewBox: attribute('viewBox', decodeViewBox), width: attribute('width', decodeDimension), height: attribute('height', decodeDimension), preserveAspectRatio: attribute('preserveAspectRatio', decodeAspectRatio) });
            const size = yield* Result.fromOption(Length.natural({ ...dimensions, viewBox }), IconographyError.from({ _tag: 'Attribute', name: 'viewBox' }, subject));
            const source = Predicate.isString(input) ? input.replace(/^\u{FEFF}/v, '') : new TextDecoder().decode(input);
            return Master.make({ source, root, ...dimensions, viewBox: Option.getOrElse(viewBox, () => Box.make({ x: 0, y: 0, ...size })), sourcePath, opticalSize });
        });

    get subject(): string {
        return Option.getOrElse(this.sourcePath, () => 'svg');
    }
    get title(): Option.Option<string> {
        return Xml.child(this.root, `{${NAMESPACE}}title`).pipe(Option.map(flow(Xml.text, String.trim)), Option.filter(String.isNonEmpty));
    }
    get classes(): readonly string[] {
        return Array.sort(Array.dedupe(describeElements(this).flatMap(Struct.get('classes'))), Order.String);
    }
    get colors(): { readonly current: boolean; readonly fixed: readonly string[] } {
        const declarations = describeElements(this).flatMap(({ element, paints }) => (element.localName === 'style' ? CssPaints.ofStyles(Xml.text(element), 'stylesheet').declarations : paints));
        return { current: declarations.some(({ painted, fixed }) => painted.length > fixed.length), fixed: Array.dedupe(declarations.flatMap(({ fixed }) => fixed.map((node) => generate(node)))) };
    }

    get findings(): readonly (typeof Finding.Type)[] {
        const { size, colors, opticalSize } = this;
        return [
            ...findingsWhere([this.root.attributes['viewBox'] === undefined, { _tag: 'MissingViewBox' }], [size.width !== size.height, { _tag: 'NonSquare', ...size }], [this.classes.length === 0 && !colors.current && colors.fixed.length === 0, { _tag: 'DefaultPaint' }]),
            ...Option.toArray(opticalSize).flatMap((expected) => findingsWhere([expected !== size.width, { _tag: 'OpticalSize', expected, received: size.width }])),
            ...describeElements(this).flatMap(({ element, classes, paints }) => [
                ...findingsWhere([element.localName === 'script', { _tag: 'ScriptElement' }]),
                ...Record.toEntries(element.attributes).flatMap(([name, value]) => executableFindings(name, value)),
                ...linkedImages(element).flatMap((href) => findingsWhere([!/^(?:about|data):$/v.test(URL.parse(href, 'about:blank')?.protocol ?? ''), { _tag: 'ExternalImage', href }])),
                ...paints.flatMap(({ property, value, fixed }) => (isPaintAttribute(property) ? findingsWhere([classes.length === 0 && fixed.length > 0, { _tag: 'FixedColor', attribute: property, value: generate(value) }]) : [])),
            ]),
        ];
    }

    withoutScripts(): Xml.Element {
        return removeScripts(this.root);
    }

    elements(): readonly Xml.Element[] {
        return descendants(this.root);
    }

    get size(): Box['size'] {
        return this.canvas().size;
    }

    design(size: Box['size']): Option.Option<Transform> {
        return Option.flatMap(Transform.viewport(this.viewBox, size, Option.getOrUndefined(this.preserveAspectRatio)), (viewport) => viewport.inverse());
    }

    canvas(dpi = Length.of(1, 'in').to('px')): { readonly viewBox: Box; readonly size: Box['size'] } {
        const scaled = Option.map((length: typeof Length.Css.Type) => (length._tag === 'Length' && length.unit !== 'px' ? Length.of(length.to('in') * dpi, 'px') : length));
        const size = Option.getOrElse(Length.natural({ width: scaled(this.width), height: scaled(this.height), viewBox: Option.some(this.viewBox) }), () => this.viewBox.size);
        return { size, viewBox: Option.match(this.design(size), { onNone: () => this.viewBox, onSome: (matrix) => Box.make({ x: 0, y: 0, ...size }).transform(matrix) }) };
    }

    optimize({ plugins = [], ...config }: Pick<Config, 'floatPrecision' | 'js2svg' | 'plugins'> = {}): Result.Result<Master, IconographyError> {
        return this.#rewrite({ ...config, plugins: [{ name: 'preset-default', params: { overrides: { inlineStyles: false, cleanupIds: false, removeUnknownsAndDefaults: { defaultAttrs: false } } } }, ...plugins] });
    }

    normalize(): Result.Result<Master, IconographyError> {
        const repainted = Record.map((value: string, name) => Option.match(CssPaints.ofAttribute(name, value), { onNone: () => value, onSome: (paints) => paints.toCurrentColor(isPaintAttribute) }));
        const viewBox = this.viewBox.toViewBox();
        return this.#rewrite({ plugins: [mapAttributes('normalizePaints', (attributes, isRoot) => ({ ...(isRoot && { viewBox }), ...(String.hasNonWhitespace(attributes['class'] ?? '') ? attributes : repainted(attributes)) }))] });
    }

    #rewrite({ plugins = [], ...config }: Config): Result.Result<Master, IconographyError> {
        const removeExecutable = ['removeScripts' as const, mapAttributes('removeExecutableAttributes', (attributes) => Record.filter(attributes, (value, name) => executableFindings(name, value).length === 0))];
        return Result.try({ try: () => optimize(this.source, { multipass: true, ...config, plugins: [...removeExecutable, ...plugins] }).data, catch: IconographyError.from({ _tag: 'Optimize' }, this.subject) }).pipe(Result.flatMap((source) => Master.parse(source, this)));
    }

    toDataUri(): string {
        return `data:image/svg+xml,${this.source.trim().replaceAll(URI_ESCAPE, encodeURIComponent)}`;
    }
    toCssUrl(): string {
        return `url("${this.toDataUri()}")`;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const descendants = (root: Xml.Element): readonly Xml.Element[] => [root, ...root.children.flatMap((child) => (Predicate.isString(child) ? [] : descendants(child)))];

const describeElements = Function.memoize((master: Master) =>
    master.elements().map((element) => ({ element, classes: element.attributes['class']?.match(/\S+/gv) ?? [], paints: Record.toEntries(element.attributes).flatMap(([name, value]) => Option.toArray(CssPaints.ofAttribute(name, value)).flatMap(Struct.get('declarations'))) })),
);

const findingsWhere = (...rows: readonly (readonly [holds: boolean, finding: typeof Finding.Type])[]): readonly (typeof Finding.Type)[] => rows.flatMap(([holds, finding]) => (holds ? [finding] : []));

const executableFindings = (attribute: string, value: string): readonly (typeof Finding.Type)[] => {
    const link = URL.parse(value);
    const media = link?.protocol === 'data:' ? MIMEType.parse(Array.headNonEmpty(String.split(link.pathname, ','))) : null;
    return findingsWhere([/^on/iv.test(attribute), { _tag: 'EventHandler', attribute }], [/^(?:java|vb)script:$/v.test(link?.protocol ?? '') || media?.isHTML() === true || media?.isXML() === true, { _tag: 'ExecutableUrl', scheme: link?.protocol.slice(0, -1) ?? '' }]);
};

const removeScripts = (element: Xml.Element): Xml.Element => ({
    ...element,
    attributes: Record.filter(element.attributes, (value, name) => executableFindings(name, value).length === 0),
    children: element.children.filter((child) => Predicate.isString(child) || child.localName !== 'script').map((child) => (Predicate.isString(child) ? child : removeScripts(child))),
});

const linkedImages = ({ localName, attributes }: Pick<Xml.Element, 'localName' | 'attributes'>): readonly string[] => (/image$/iv.test(localName ?? '') ? Record.values(Record.filter(attributes, (_, name) => /(?:^|:)href$/v.test(name))).map(String.trim) : []);

const mapAttributes = (name: string, map: (attributes: Readonly<Record<string, string>>, isRoot: boolean) => Readonly<Record<string, string>>): PluginConfig => ({
    name,
    fn: () => ({
        element: {
            enter: (node, { type }) => {
                Object.assign(node, { attributes: map(node.attributes, type === 'root') });
            },
        },
    }),
});

const isPaintAttribute = Schema.is(PaintAttribute);
const decodeViewBox = Schema.decodeUnknownResult(Box.ViewBox.pipe(Schema.decodeTo(Schema.toType(Box.NonEmpty))));
const decodeDimension = Schema.decodeUnknownResult(Dimension);
const decodeAspectRatio = Schema.decodeUnknownResult(Transform.PreserveAspectRatio);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Master };
