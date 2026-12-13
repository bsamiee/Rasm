import { aria } from 'aria-query';
import { Array, Effect, Filter, Match, Option, Order, Predicate, Record, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Xml } from 'effect/encoding';
import { _collections } from 'svgo/browser';
import { IconographyError } from '#/errors';
import { Master } from '#/source/master';
import { SpriteSymbol } from '#/sprite/symbol';
import { type Atrule, type CssNode, find, findAll, generate, type Identifier, ident, keyword, List, lexer, parse, type StringNode } from '#css-tree';

// --- [TYPES] ---------------------------------------------------------------------------

interface RewriteContext {
    readonly symbol: string;
    readonly prefix: string;
    readonly idMap: ReadonlyMap<string, string>;
    readonly hoistedIds: ReadonlySet<string>;
    readonly hoistedTags: ReadonlySet<string>;
    readonly hoistedClasses: ReadonlySet<string>;
    readonly hoistedGroup: string;
    readonly keyframes: ReadonlySet<string>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SVG_NS = 'http://www.w3.org/2000/svg';
const DEFINITION_ELEMENTS = new Set(['defs', ...['nonRendering', 'paintServer'].flatMap((group) => [...(_collections.elemsGroups[group] ?? [])])]).difference(new Set(['symbol']));

// --- [MODELS] --------------------------------------------------------------------------

const SymbolName = Schema.String.check(Schema.isPattern(/^[A-Za-z0-9._-]+$/u));
const decodeSymbolName = Schema.decodeOption(Schema.Tuple([SymbolName, SpriteSymbol.fields.id]));
const decodePrefix = Schema.decodeOption(Schema.Union([Schema.Literal(''), SpriteSymbol.fields.id]));

class SpriteSheet extends Schema.Class<SpriteSheet, { readonly brand: unique symbol }>('SpriteSheet')({
    svg: Schema.NonEmptyString,
    symbols: Schema.Record(SymbolName, SpriteSymbol).check(Schema.isMinProperties(1)),
}) {
    // --- [CONSTRUCTORS]

    static readonly build = Effect.fn('SpriteSheet.build')(function* (masters: Record.ReadonlyRecord<string, Master>, { prefix = '', optimize = false }: { readonly prefix?: string; readonly optimize?: boolean } = {}) {
        yield* Effect.fromOption(decodePrefix(prefix), IconographyError.from({ _tag: 'Attribute', name: 'id', value: prefix }, 'sprite'));
        const validated = yield* Array.match(
            Array.sortWith(Record.toEntries(masters), ([name]) => name, Order.String),
            {
                onEmpty: () => IconographyError.of({ _tag: 'Missing', names: ['symbol'] }, 'sprite'),
                onNonEmpty: Effect.forEach(([name, master]) =>
                    decodeSymbolName([name, `${prefix}${name}`]).pipe(
                        Option.map(([, symbolId]) => ({ name, symbolId, master })),
                        Effect.fromOption(IconographyError.from({ _tag: 'Attribute', name: 'id', value: name }, name)),
                    ),
                ),
            },
        );
        const symbolIds = validated.map(Struct.get('symbolId'));
        const extracted = yield* Effect.forEach(
            validated,
            Effect.fnUntraced(function* ({ name, symbolId, master }, index) {
                const { root } = optimize ? yield* master.optimize() : master;
                return yield* Effect.try({
                    try: () => {
                        const [hoisted, retained] = Array.partition(root.children, (child) => (Predicate.isString(child) || !DEFINITION_ELEMENTS.has(unprefixSvg(child)) ? Result.fail(child) : Result.succeed<Pick<Xml.Element, 'children' | 'namespaces'>>(unprefixSvg(child) === 'defs' ? child : { children: [child] })));
                        const hoistedChildren = hoisted.flatMap(Struct.get('children'));
                        const hoistedElements = hoistedChildren.flatMap((child) => (Predicate.isString(child) ? [] : Master.descendants(child)));
                        const descendants = [...hoistedElements, ...retained.flatMap((child) => (Predicate.isString(child) ? [] : Master.descendants(child)))];
                        const rootId = Option.toArray(idOf(root));
                        const descendantIds = Array.filterMap(descendants, Filter.fromPredicateOption(idOf));
                        const taken = [...symbolIds, ...rootId, ...descendantIds];
                        const internalPrefix = uniqueString(
                            (salt) => `_s${index}${salt}_`,
                            (candidate) => taken.some(String.startsWith(candidate)),
                        );
                        const idMap = new Map([...descendantIds.map((id) => [id, `${internalPrefix}${id}`] as const), ...rootId.map((id) => [id, symbolId] as const)]);
                        const sheets = descendants.flatMap((element) => {
                            const css = unprefixSvg(element) === 'style' ? element.children.filter(Predicate.isString).join('') : '';
                            return String.isNonEmpty(css) ? [[element, parse(css, { parseCustomProperty: true })] as const] : [];
                        });
                        const ctx: RewriteContext = {
                            symbol: symbolId,
                            prefix: internalPrefix,
                            idMap,
                            hoistedIds: new Set(Array.filterMap(hoistedElements, Filter.fromPredicateOption(idOf))),
                            hoistedTags: new Set(hoistedElements.flatMap((element) => ['*', unprefixSvg(element).toLowerCase()])),
                            hoistedClasses: new Set(hoistedElements.flatMap((element) => Option.toArray(Xml.attribute(element, '', 'class')).flatMap(tokensOf))),
                            hoistedGroup: uniqueString(
                                (salt) => `${internalPrefix}defs${salt}`,
                                (candidate) => idMap.values().some((id) => id === candidate),
                            ),
                            keyframes: new Set(
                                sheets.flatMap(([, sheet]) =>
                                    findAll(sheet, function keyframes() {
                                        return this.atrulePrelude !== null && this.atrule !== null && isKeyframes(this.atrule);
                                    })
                                        .filter(isKeyframeToken)
                                        .map(readKeyframeName),
                                ),
                            ),
                        };
                        const styles = new Map(sheets.map(([element, sheet]) => [element, rewriteCssAst(sheet, ctx)] as const));
                        const defs = rewriteChildren(hoistedChildren, ctx, styles);
                        return {
                            bindings: [root, ...hoisted].flatMap(({ namespaces }) => Record.toEntries(bindingsOf(namespaces)).flatMap(([namespace, uri]) => (String.isNonEmpty(namespace) && uri === SVG_NS ? [] : [{ subject: name, attribute: String.isEmpty(namespace) ? 'xmlns' : `xmlns:${namespace}`, uri }]))),
                            defs: Array.isReadonlyArrayNonEmpty(defs) && styles.values().some(([, scopesHoisted]) => scopesHoisted) ? [{ name: 'g', attributes: { id: ctx.hoistedGroup }, children: defs }] : defs,
                            symbol: {
                                name: 'symbol',
                                attributes: {
                                    id: symbolId,
                                    viewBox: master.viewBox.toViewBox(),
                                    ...Record.filterMap(root.attributes, (value, key) => (SYMBOL_ATTRIBUTES.has(key) ? Result.succeed(rewriteAttributeValue(root, ctx)(value, key)) : Result.failVoid)),
                                },
                                children: rewriteChildren(retained, ctx, styles),
                            },
                        };
                    },
                    catch: IconographyError.from({ _tag: 'Malformed', format: 'css' }, name),
                });
            }),
        );
        const bindings = [{ subject: 'sprite', attribute: 'xmlns', uri: SVG_NS }, ...extracted.flatMap(Struct.get('bindings'))];
        const declarations = Record.map(Array.groupBy(bindings, Struct.get('attribute')), ([{ uri }]) => uri);
        yield* Array.findFirst(bindings, ({ attribute, uri }) => declarations[attribute] !== uri).pipe(
            Option.map(({ subject, attribute }) => IconographyError.of({ _tag: 'Conflict', key: attribute }, subject)),
            Effect.transposeOption,
        );
        const svg = yield* Stream.fromArray(
            Xml.toEvents({
                name: 'svg',
                attributes: { ...declarations, width: '0', height: '0', 'aria-hidden': 'true', style: 'position:absolute;width:0;height:0;overflow:hidden' },
                children: [...Array.match(extracted.flatMap(Struct.get('defs')), { onEmpty: () => [], onNonEmpty: (children) => [{ name: 'defs', attributes: {}, children }] }), ...extracted.map(Struct.get('symbol'))],
            }),
        ).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.orDie);
        return SpriteSheet.make({ svg, symbols: Record.fromEntries(validated.map(({ name, symbolId, master: { viewBox } }) => [name, SpriteSymbol.make({ id: symbolId, viewBox: [viewBox.x, viewBox.y, viewBox.width, viewBox.height] })] as const)) });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isKeyframes = ({ name }: Atrule): boolean => keyword(name).basename === 'keyframes';
const isKeyframeToken = (node: CssNode): node is Identifier | StringNode => node.type === 'Identifier' || node.type === 'String';
const readKeyframeName = (node: Identifier | StringNode): string => (node.type === 'Identifier' ? ident.decode(node.name) : node.value);
const writeKeyframeName = (node: Identifier | StringNode, { prefix }: RewriteContext): CssNode => (node.type === 'Identifier' ? { ...node, name: `${prefix}${node.name}` } : { ...node, value: `${prefix}${node.value}` });
const uniqueString = (candidateAt: (salt: string) => string, collides: Predicate.Predicate<string>, attempt = 0): string => Option.getOrElse(Option.liftPredicate(candidateAt(attempt === 0 ? '' : `_${attempt}`), Predicate.not(collides)), () => uniqueString(candidateAt, collides, attempt + 1));
const tokensOf = (value: string): readonly string[] => value.split(/\s+/u).filter(String.isNonEmpty);
const idOf = (element: Xml.Element) => Option.filter(Xml.attribute(element, '', 'id'), String.isNonEmpty);
const unprefixSvg = ({ name, namespace, localName }: Xml.Element): string => (namespace === SVG_NS ? (localName ?? name) : name);
const bindingsOf = (scope: Xml.Namespaces | undefined): Record.ReadonlyRecord<string, string> => UndefinedOr.match(scope, { onUndefined: () => ({}), onDefined: ({ declarations, parent }) => ({ ...bindingsOf(parent), ...declarations }) });
const hasHoistedId = (nodes: readonly CssNode[], { hoistedIds }: RewriteContext): boolean => Array.takeWhile(nodes, (node) => node.type !== 'Combinator').some((node) => node.type === 'IdSelector' && hoistedIds.has(ident.decode(node.name)));

const mapIdref = (value: string, { idMap }: RewriteContext): string => idMap.get(value) ?? value;
const rewriteHref = (value: string, { idMap }: RewriteContext): string =>
    Option.liftPredicate(value.trim(), String.startsWith('#')).pipe(
        Option.flatMapNullishOr((href) => idMap.get(href.slice(1))),
        Option.match({ onNone: () => value, onSome: (mapped) => `#${mapped}` }),
    );
const rewriteTiming = (value: string, { idMap }: RewriteContext): string =>
    value.replaceAll(/(?:\\.|[^\\;])+/gsu, (item) =>
        item.replace(/^(?<space>\s*)(?<id>(?!(?:\\[+-])?\\?\d)(?:\\.|[^\\\s.;()+-])+)(?=\.)/su, (prefix, space: string, id: string) =>
            UndefinedOr.match(idMap.get(id.replaceAll(/\\(?<character>.)/gsu, '$<character>')), {
                onUndefined: () => prefix,
                onDefined: (mapped) => space + mapped.replaceAll(/[\\.;()+-]/gu, (character) => '\\' + character),
            }),
        ),
    );

const rewriteCssAst = (sheet: CssNode, ctx: RewriteContext) => {
    const symbol: CssNode = { type: 'Raw', value: `#${ident.encode(ctx.symbol)}` };
    const group: CssNode = { type: 'Raw', value: `#${ident.encode(ctx.hoistedGroup)}` };
    const isSymbol = (node: CssNode | undefined) => node?.type === 'IdSelector' && mapIdref(ident.decode(node.name), ctx) === ctx.symbol;
    const preludes = new Map<CssNode, CssNode>(
        findAll(sheet, function preludes() {
            return this.rule === null && (this.atrule === null || !isKeyframes(this.atrule));
        })
            .flatMap((node) => (node.type === 'Rule' && node.prelude.type === 'SelectorList' ? [node.prelude] : []))
            .map((prelude) => [
                prelude,
                {
                    ...prelude,
                    children: new List<CssNode>().fromArray(
                        prelude.children.toArray().flatMap((selector) => {
                            const nodes = selector.type === 'Selector' ? selector.children.toArray() : [selector];
                            const [head, ...tail] = nodes;
                            const nested = tail[0]?.type === 'Combinator' ? tail.slice(1) : [];
                            return Match.value({
                                kept: selector.type !== 'Selector' || isSymbol(head) || hasHoistedId(nodes, ctx),
                                root: isSymbol(head) || (head?.type === 'TypeSelector' && head.name.toLowerCase() === 'svg') || (head?.type === 'PseudoClassSelector' && head.name.toLowerCase() === 'root'),
                                defs: head?.type === 'TypeSelector' && head.name.toLowerCase() === 'defs',
                                descends: Array.isReadonlyArrayNonEmpty(nested),
                                targetsHoisted: hasHoistedId(nested, ctx),
                            })
                                .pipe(
                                    Match.withReturnType<CssNode[][]>(),
                                    Match.whenOr({ root: true, targetsHoisted: true }, { defs: true, targetsHoisted: true }, () => [nested]),
                                    Match.when({ kept: true }, () => [nodes]),
                                    Match.when({ defs: true, descends: true }, () => [[group, ...tail]]),
                                    Match.when({ root: true }, () => [isSymbol(tail[0]) ? tail : [symbol, ...tail]]),
                                    Match.orElse(() => {
                                        const mayMatchHoisted = !nodes.some((node) => node.type === 'IdSelector') && nodes.some((node) => (node.type === 'TypeSelector' && ctx.hoistedTags.has(node.name.toLowerCase())) || (node.type === 'ClassSelector' && ctx.hoistedClasses.has(ident.decode(node.name))));
                                        return [symbol, ...(mayMatchHoisted ? [group] : [])].map((scope) => [scope, { type: 'Combinator', name: ' ' }, ...nodes]);
                                    }),
                                )
                                .map((children): CssNode => ({ type: 'Selector', children: new List<CssNode>().fromArray(children) }));
                        }),
                    ),
                },
            ]),
    );
    const rewriteNode = Match.type<CssNode>().pipe(
        Match.withReturnType<CssNode>(),
        Match.discriminators('type')({
            SelectorList: (list) => preludes.get(list) ?? list,
            IdSelector: (selector) => UndefinedOr.match(ctx.idMap.get(ident.decode(selector.name)), { onUndefined: () => selector, onDefined: (mapped) => ({ ...selector, name: ident.encode(mapped) }) }),
            Url: (reference) => ({ ...reference, value: rewriteHref(reference.value, ctx) }),
            Atrule: (atrule) => (isKeyframes(atrule) && atrule.prelude?.type === 'AtrulePrelude' ? { ...atrule, prelude: { ...atrule.prelude, children: atrule.prelude.children.map((token) => (isKeyframeToken(token) ? writeKeyframeName(token, ctx) : token)) } } : atrule),
            Declaration: (declaration) =>
                ctx.keyframes.size > 0 && declaration.value.type === 'Value'
                    ? {
                          ...declaration,
                          value: {
                              ...declaration.value,
                              children: declaration.value.children.map((token) =>
                                  isKeyframeToken(token) &&
                                  ctx.keyframes.has(readKeyframeName(token)) &&
                                  (find(declaration, (child) => child.type === 'Function' && ident.decode(child.name).toLowerCase() === 'var') === null ? lexer.matchDeclaration(declaration) : lexer.matchProperty(declaration.property, token)).isType(token, 'keyframes-name')
                                      ? writeKeyframeName(token, ctx)
                                      : token,
                              ),
                          },
                      }
                    : declaration,
        }),
        Match.orElse((node) => node),
    );
    return [generate(sheet, { decorator: (handlers) => ({ ...handlers, node: (node) => handlers.node(rewriteNode(node)) }) }), preludes.values().some((prelude) => find(prelude, (node) => node === group) !== null)] as const;
};

const ARIA_REFERENCES = Record.filterMap(Record.fromEntries(aria.entries()), ({ type }) =>
    Match.value(type).pipe(
        Match.when('id', () => mapIdref),
        Match.when(
            'idlist',
            () => (value: string, ctx: RewriteContext) =>
                tokensOf(value)
                    .map((token) => mapIdref(token, ctx))
                    .join(' '),
        ),
        Match.result,
    ),
);
const SYMBOL_ATTRIBUTES = _collections.inheritableAttrs
    .union(new Set(['class', 'clip-path', 'filter', 'mask', 'opacity', 'overflow', 'preserveAspectRatio', 'style', 'xml:lang', 'xml:space', ...Record.keys(ARIA_REFERENCES)]))
    .difference(new Set(['color-profile', 'glyph-orientation-horizontal', 'glyph-orientation-vertical', 'transform']));
const ATTRIBUTE_REWRITES: Record.ReadonlyRecord<string, (value: string, ctx: RewriteContext) => string> = {
    ...ARIA_REFERENCES,
    id: mapIdref,
    href: rewriteHref,
    begin: rewriteTiming,
    end: rewriteTiming,
    style: (value, ctx) => rewriteCssAst(parse(value, { context: 'declarationList', parseCustomProperty: true }), ctx)[0],
};

const rewriteAttributeValue =
    (element: Xml.Element, ctx: RewriteContext) =>
    (value: string, key: string): string =>
        Option.match(Record.get(ATTRIBUTE_REWRITES, key), {
            onSome: (rewrite) => rewrite(value, ctx),
            onNone: () =>
                Option.match(
                    Option.filter(Xml.resolveQName(element, key), ({ namespace, localName }) => namespace === 'http://www.w3.org/1999/xlink' && localName === 'href'),
                    {
                        onSome: () => rewriteHref(value, ctx),
                        onNone: () =>
                            /url\(/iu.test(value)
                                ? Result.try(() => parse(value, { context: 'value', positions: true })).pipe(
                                      Result.match({
                                          onFailure: () => value,
                                          onSuccess: (css) => {
                                              const [end, pieces] = Array.mapAccum(
                                                  findAll(css, (node) => node.type === 'Url').filter((node) => node.type === 'Url'),
                                                  0,
                                                  (offset, node) => {
                                                      const rewritten = rewriteHref(node.value, ctx);
                                                      return rewritten !== node.value && node.loc !== undefined ? [node.loc.end.offset, value.slice(offset, node.loc.start.offset) + generate({ ...node, value: rewritten })] : [offset, ''];
                                                  },
                                              );
                                              return pieces.join('') + value.slice(end);
                                          },
                                      }),
                                  )
                                : value,
                    },
                ),
        });
const rewriteChildren = (children: Xml.Element['children'], ctx: RewriteContext, styles: ReadonlyMap<Xml.Element, ReturnType<typeof rewriteCssAst>>): Xml.Element['children'] =>
    children.map((child) =>
        Predicate.isString(child)
            ? child
            : {
                  ...child,
                  name: unprefixSvg(child),
                  attributes: Record.map(child.attributes, rewriteAttributeValue(child, ctx)),
                  children: UndefinedOr.match(styles.get(child), { onUndefined: () => rewriteChildren(child.children, ctx, styles), onDefined: ([css]) => [css] }),
              },
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpriteSheet };
