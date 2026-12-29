import { aria } from 'aria-query';
import { Array, Data, Effect, Match, Order, Predicate, Record, Schema, Struct } from 'effect';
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

class SpriteSheet extends Schema.Class<SpriteSheet, { readonly brand: unique symbol }>('SpriteSheet')({ svg: Schema.NonEmptyString, symbols: Schema.Record(Schema.String, SpriteSymbol) }) {
    static readonly create = Effect.fn('SpriteSheet.create')(function* (
        icons: Record.ReadonlyRecord<string, IconFamily>,
        { prefix = '', targetWidth, url, optimize, attributes = {} }: { readonly prefix?: string; readonly targetWidth?: number; readonly url?: string; readonly optimize?: NonNullable<Parameters<Master['optimize']>[0]>; readonly attributes?: Readonly<Record<string, string>> } = {},
    ) {
        yield* Record.isEmptyReadonlyRecord(icons) ? IconographyError.of({ _tag: 'Missing', names: ['symbol'] }, 'sprite') : Effect.void;
        const symbols = yield* Effect.forEach(
            Array.sortWith(Record.toEntries(icons), ([name]) => name, Order.String),
            Effect.fnUntraced(function* ([name, icon]: readonly [string, IconFamily]) {
                const opticalMaster = icon.select(targetWidth);
                const master = optimize === undefined ? opticalMaster : yield* Effect.fromResult(opticalMaster.optimize(optimize));
                const { x, y, width, height } = master.viewBox;
                const id = `${prefix}${name}`;
                const symbol = yield* Effect.mapError(SpriteSymbol.makeEffect({ id, viewBox: [x, y, width, height], ...(url !== undefined && { sheet: url }) }), IconographyError.from({ _tag: 'Attribute', name: 'id', value: id }, name));
                const element = yield* Effect.try({ try: () => SymbolScope.of(master, id).element(master.removeScripts()), catch: IconographyError.from({ _tag: 'Malformed', format: 'css' }, name) });
                return { name, symbol, element: { name: 'symbol', attributes: { ...Struct.omit(element.attributes, ['xmlns', 'x', 'y', 'width', 'height']), id, viewBox: master.viewBox.toViewBox() }, children: element.children } };
            }),
        );
        const svg = yield* Master.serialize({ name: 'svg', attributes: { ...HIDDEN, ...attributes }, children: symbols.map(Struct.get('element')) });
        return SpriteSheet.make({ svg, symbols: Record.fromIterableWith(symbols, ({ name, symbol }) => [name, symbol]) });
    });
}

class SymbolScope extends Data.Class<{ readonly symbol: string; readonly namespace: string | undefined; readonly ids: ReadonlyMap<string, string>; readonly keyframes: ReadonlyMap<string, string> }> {
    static readonly of = (master: Master, symbol: string): SymbolScope => {
        const { namespace, attributes } = master.root;
        const scopeName = symbol.replaceAll(/[\-._]/gv, (character) => `_${character.charCodeAt(0).toString(16)}`);
        const elements = master.elements();
        const styles = elements.filter((element) => element.namespace === namespace && element.localName === 'style');
        return new SymbolScope({
            symbol,
            namespace,
            ids: new Map(elements.flatMap(({ attributes: { id } }) => Array.fromNullishOr(id)).map((id) => [id, id === attributes['id'] ? symbol : `${scopeName}:${id}`])),
            keyframes: new Map(
                styles
                    .flatMap((style) => findAll(parse(Xml.text(style)), (node) => node.type === 'Atrule' && isKeyframes(node.name)))
                    .flatMap((node) => (node.type === 'Atrule' && node.prelude?.type === 'AtrulePrelude' ? node.prelude.children.toArray().filter(isName).map(readName) : []))
                    .map((name) => [name, `${scopeName}:${name}`]),
            ),
        });
    };

    element(element: Xml.Element): Xml.Element {
        const isOwn = element.namespace === this.namespace;
        const roots = () =>
            Array.dedupe([this.symbol, ...this.ids.values()])
                .map((id) => `#${ident.encode(id)}`)
                .join(',');
        return {
            name: isOwn ? (element.localName ?? element.name) : element.name,
            attributes: Record.map(element.attributes, (value, name) => this.#attribute(name, value)),
            children: isOwn && element.localName === 'style' ? [`@scope (${roots()}){${this.#css(Xml.text(element), { context: 'stylesheet' })}}`] : element.children.map((child) => (Predicate.isString(child) ? child : this.element(child))),
        };
    }

    // --- [ATTRIBUTES]

    #attribute(name: string, value: string): string {
        return Match.value(name).pipe(
            Match.when(
                (key) => ID_REFERENCES.has(key),
                () => value.replaceAll(/\S+/gv, (id) => this.#id(id)),
            ),
            Match.when(
                (key) => /(?:^|:)href$/v.test(key),
                () => this.#reference(value),
            ),
            Match.whenOr('begin', 'end', () => value.replaceAll(TIMED_ELEMENT, (_, lead: string, id: string) => `${lead}${this.#id(id.replaceAll(/\\(?<character>.)/gsv, '$<character>')).replaceAll(/[\(\)+\-.;\\]/gv, String.raw`\$&`)}`)),
            Match.when('style', () => this.#css(value, { context: 'declarationList' })),
            Match.orElse(() => (/url\(/iv.test(value) ? this.#css(value, { context: 'value' }) : value)),
        );
    }

    #id(id: string): string {
        return this.ids.get(id) ?? id;
    }

    #reference(reference: string): string {
        return reference.replace(/^\s*#(?<id>.*\S)\s*$/sv, (_, id: string) => `#${this.#id(id)}`);
    }

    // --- [STYLES]

    #css(css: string, options: ParseOptions): string {
        return generate(parse(css, { ...options, parseCustomProperty: true }), { decorator: (handlers) => ({ ...handlers, node: (node) => handlers.node(this.#node(node)) }) });
    }

    readonly #node: (node: CssNode) => CssNode = Match.type<CssNode>().pipe(
        Match.withReturnType<CssNode>(),
        Match.discriminators('type')({
            Atrule: (rule) => (isKeyframes(rule.name) && rule.prelude?.type === 'AtrulePrelude' ? { ...rule, prelude: { ...rule.prelude, children: rule.prelude.children.map((name) => this.#keyframesName(name)) } } : rule),
            IdSelector: (selector) => ({ ...selector, name: ident.encode(this.#id(ident.decode(selector.name))) }),
            Selector: (selector) => {
                const isKeyframe = selector.children.some((part) => part.type === 'Percentage' || (part.type === 'TypeSelector' && /^(?:from|to)$/iv.test(part.name)));
                return isKeyframe ? selector : { ...selector, children: selector.children.copy().appendData(IN_SCOPE) };
            },
            TypeSelector: (selector) => (selector.name.toLowerCase() === 'svg' ? { type: 'Raw', value: `:is(svg,symbol:where(#${ident.encode(this.symbol)}))` } : selector),
            PseudoClassSelector: (selector) => (selector.name.toLowerCase() === 'root' ? { type: 'Raw', value: `:scope:where(#${ident.encode(this.symbol)})` } : selector),
            Url: (url) => ({ ...url, value: this.#reference(url.value) }),
            Declaration: (declaration) => {
                const { value } = declaration;
                const match = lexer.matchDeclaration(declaration);
                const isAnimation = /^animation(?:-name)?$/v.test(property(declaration.property).basename);
                const namesKeyframes = (node: CssNode) => match.error !== null || match.isType(node, 'keyframes-name');
                return isAnimation && value.type === 'Value' ? { ...declaration, value: { ...value, children: value.children.map((node) => (namesKeyframes(node) ? this.#keyframesName(node) : node)) } } : declaration;
            },
        }),
        Match.orElse((node) => node),
    );

    #keyframesName(node: CssNode): CssNode {
        return isName(node) ? { type: 'Identifier', name: ident.encode(this.keyframes.get(readName(node)) ?? readName(node)) } : node;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isKeyframes = (name: string): boolean => /^(?:-\w+-)?keyframes$/iv.test(name);

const isName = (node: CssNode): node is Identifier | StringNode => node.type === 'Identifier' || node.type === 'String';

const readName = (node: Identifier | StringNode): string => (node.type === 'Identifier' ? ident.decode(node.name) : node.value);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpriteSheet };
