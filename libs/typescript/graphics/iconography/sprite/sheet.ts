import { aria } from 'aria-query';
import { Array, Effect, Match, Order, Predicate, Record, Schema, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { IconographyError } from '#/errors';
import type { IconFamily } from '#/family';
import { Master } from '#/source/master';
import { SpriteSymbol } from '#/sprite/symbol';
import { type CssNode, findAll, generate, type Identifier, ident, lexer, type ParseOptions, parse, property, type StringNode } from '#css-tree';

// --- [VALUES] --------------------------------------------------------------------------

const HIDDEN = { width: '0', height: '0', 'aria-hidden': 'true', style: 'position:absolute;width:0;height:0;overflow:hidden' };
const ID_REFERENCES = new Set(['id', ...aria.entries().flatMap(([name, { type }]) => (type === 'id' || type === 'idlist' ? [name] : []))]);
const IN_SCOPE: CssNode = { type: 'Raw', value: ':where(*,:scope)' };
const TIMED_ELEMENT = /(?<lead>(?:^|(?<!\\);)\s*)(?!(?:\\[+\-])?\\?\d)(?<id>(?:\\.|[^\s\(\)+\-.;\\])+)(?=\.)/gsv;

// --- [TYPES] ---------------------------------------------------------------------------

type Rename = { readonly symbol: string; readonly id: (id: string) => string; readonly keyframes: (name: string) => string };

class SpriteSheet extends Schema.Class<SpriteSheet, { readonly brand: unique symbol }>('SpriteSheet')({ svg: Schema.NonEmptyString, symbols: Schema.Record(Schema.String, SpriteSymbol) }) {
    static readonly build = Effect.fn('SpriteSheet.build')(function* (
        icons: Record.ReadonlyRecord<string, IconFamily>,
        { prefix = '', targetWidth, url, optimize, attributes = {} }: { readonly prefix?: string; readonly targetWidth?: number; readonly url?: string; readonly optimize?: NonNullable<Parameters<Master['optimize']>[0]>; readonly attributes?: Readonly<Record<string, string>> } = {},
    ) {
        const drawn = yield* Effect.forEach(
            Array.sortWith(Record.toEntries(icons), ([name]) => name, Order.String),
            Effect.fnUntraced(function* ([name, icon]) {
                const selected = icon.select(targetWidth);
                const master = optimize === undefined ? selected : yield* selected.optimize(optimize);
                const { x, y, width, height } = master.viewBox;
                const id = `${prefix}${name}`;
                const symbol = yield* Effect.mapError(SpriteSymbol.makeEffect({ id, viewBox: [x, y, width, height], ...(url !== undefined && { sheet: url }) }), IconographyError.from({ _tag: 'Attribute', name: 'id', value: id }, name));
                const element = yield* Effect.try({ try: () => symbolElement(master, id), catch: IconographyError.from({ _tag: 'Malformed', format: 'css' }, name) });
                return { name, symbol, element };
            }),
            { concurrency: 'unbounded' },
        );
        const svg = yield* Master.serialize({ name: 'svg', attributes: { xmlns: Master.namespace, ...HIDDEN, ...attributes }, children: drawn.map(Struct.get('element')) });
        return SpriteSheet.make({ svg, symbols: Record.fromIterableWith(drawn, ({ name, symbol }) => [name, symbol]) });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const symbolElement = ({ root, viewBox }: Master, symbol: string): Xml.Element => {
    const elements = Master.descendants(root);
    const ids = new Set(elements.flatMap(({ attributes }) => Array.fromNullishOr(attributes['id'])));
    const scope = `${symbol.replaceAll(/[\-._]/gv, (character) => `_${character.charCodeAt(0).toString(16)}`)}:`;
    const keyframes = new Set(
        elements.filter(isStyle).flatMap((element) => findAll(parse(Xml.text(element)), (node) => node.type === 'Atrule' && isKeyframes(node.name)).flatMap((node) => (node.type === 'Atrule' && node.prelude?.type === 'AtrulePrelude' ? node.prelude.children.toArray().filter(isName).map(readName) : []))),
    );
    const rename: Rename = {
        symbol,
        id: (id) =>
            Match.value({ root: id === root.attributes['id'], held: ids.has(id) }).pipe(
                Match.when({ root: true }, () => symbol),
                Match.when({ held: true }, () => `${scope}${id}`),
                Match.orElse(() => id),
            ),
        keyframes: (name) => (keyframes.has(name) ? `${scope}${name}` : name),
    };
    const roots = Array.dedupe([symbol, ...ids.values().map(rename.id)])
        .map((id) => `#${ident.encode(id)}`)
        .join(',');
    const rewrite = (element: Xml.Element): Xml.Element => ({
        name: element.namespace === Master.namespace ? (element.localName ?? element.name) : element.name,
        attributes: Record.map(element.attributes, (value, name) => rewriteAttribute(name, value, rename)),
        children: isStyle(element) ? [`@scope (${roots}){${rewriteCss(Xml.text(element), { context: 'stylesheet' }, rename)}}`] : element.children.map((child) => (Predicate.isString(child) ? child : rewrite(child))),
    });
    const { attributes, children } = rewrite(root);
    return { name: 'symbol', attributes: { ...Struct.omit(attributes, ['xmlns', 'x', 'y', 'width', 'height']), id: symbol, viewBox: viewBox.toViewBox() }, children };
};

const isStyle = ({ namespace, localName }: Xml.Element): boolean => namespace === Master.namespace && localName === 'style';

const rewriteAttribute = (name: string, value: string, rename: Rename): string =>
    Match.value(name).pipe(
        Match.when(
            (key) => ID_REFERENCES.has(key),
            () => value.replaceAll(/\S+/gv, rename.id),
        ),
        Match.when(
            (key) => /(?:^|:)href$/v.test(key),
            () => rewriteReference(value, rename),
        ),
        Match.whenOr('begin', 'end', () => value.replaceAll(TIMED_ELEMENT, (_, lead: string, id: string) => lead + rename.id(id.replaceAll(/\\(?<character>.)/gsv, '$<character>')).replaceAll(/[\(\)+\-.;\\]/gv, String.raw`\$&`))),
        Match.when('style', () => rewriteCss(value, { context: 'declarationList' }, rename)),
        Match.orElse(() => (/url\(/iv.test(value) ? rewriteCss(value, { context: 'value' }, rename) : value)),
    );

const rewriteReference = (reference: string, rename: Rename): string => reference.replace(/^\s*#(?<id>.*\S)\s*$/sv, (_, id: string) => `#${rename.id(id)}`);

// --- [STYLES]

const isKeyframes = (name: string): boolean => /^(?:-\w+-)?keyframes$/iv.test(name);
const isName = (node: CssNode): node is Identifier | StringNode => node.type === 'Identifier' || node.type === 'String';
const readName = (node: Identifier | StringNode): string => (node.type === 'Identifier' ? ident.decode(node.name) : node.value);
const renamed = (node: CssNode, { keyframes }: Rename): CssNode => (isName(node) ? { type: 'Identifier', name: ident.encode(keyframes(readName(node))) } : node);

const rewriteCss = (css: string, options: ParseOptions, rename: Rename): string => {
    const rewriteNode = Match.type<CssNode>().pipe(
        Match.withReturnType<CssNode>(),
        Match.discriminators('type')({
            IdSelector: (node) => ({ ...node, name: ident.encode(rename.id(ident.decode(node.name))) }),
            Selector: (node) => (node.children.some((part) => part.type === 'Percentage' || (part.type === 'TypeSelector' && /^(?:from|to)$/iv.test(part.name))) ? node : { ...node, children: node.children.copy().appendData(IN_SCOPE) }),
            TypeSelector: (node) => (node.name.toLowerCase() === 'svg' ? { type: 'Raw', value: `:is(svg,symbol:where(#${ident.encode(rename.symbol)}))` } : node),
            PseudoClassSelector: (node) => (node.name.toLowerCase() === 'root' ? { type: 'Raw', value: `:scope:where(#${ident.encode(rename.symbol)})` } : node),
            Url: (node) => ({ ...node, value: rewriteReference(node.value, rename) }),
            Atrule: (node) => (isKeyframes(node.name) && node.prelude?.type === 'AtrulePrelude' ? { ...node, prelude: { ...node.prelude, children: node.prelude.children.map((name) => renamed(name, rename)) } } : node),
            Declaration: (node) => {
                const matched = lexer.matchDeclaration(node);
                return /^animation(?:-name)?$/v.test(property(node.property).basename) && node.value.type === 'Value' ? { ...node, value: { ...node.value, children: node.value.children.map((name) => (matched.error !== null || matched.isType(name, 'keyframes-name') ? renamed(name, rename) : name)) } } : node;
            },
        }),
        Match.orElse((node) => node),
    );
    return generate(parse(css, { ...options, parseCustomProperty: true }), { decorator: (handlers) => ({ ...handlers, node: (node) => handlers.node(rewriteNode(node)) }) });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpriteSheet };
