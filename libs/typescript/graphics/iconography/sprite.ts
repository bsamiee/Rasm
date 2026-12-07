import { Box } from '@rasm/vector/box';
import { type Atrule, clone, type CssNode, type Declaration, find, generate, type Identifier, ident, keyword, lexer, parse, property, type Selector, type SelectorList, type StringNode, walk, type WalkContext } from 'css-tree/dist/csstree.esm';
import { Array, Effect, Function, Match, Option, Order, Predicate, Record, Result, Schema, Stream, String } from 'effect';
import { Xml } from 'effect/encoding';
import { _collections, optimize, type PluginConfig } from 'svgo/browser';
import { IconographyError } from '#/errors';
import { Master } from '#/master';
import { SpriteRef } from '#/sprite-ref';

// --- [TYPES] ---------------------------------------------------------------------------

interface RewriteContext {
    readonly symbol: string;
    readonly idMap: ReadonlyMap<string, string>;
    readonly hoistedIds: ReadonlySet<string>;
    readonly hoistedTags: ReadonlySet<string>;
    readonly hoistedClasses: ReadonlySet<string>;
    readonly hoistedGroup: string;
    readonly hoistedGroupUsed: Set<string>;
    readonly keyframes: ReadonlyMap<string, string>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SVG_NS = 'http://www.w3.org/2000/svg';
const XLINK_NS = 'http://www.w3.org/1999/xlink';
const URL_SPACE_REF = /url\(\s*(?<quote>['"])?\s*#(?<id>[^'"\s)]+)\s*\k<quote>?\s*\)/giu;
const DEFINITION_ELEMENTS = (_collections.elemsGroups['nonRendering'] ?? new Set<string>()).union(_collections.elemsGroups['paintServer'] ?? new Set<string>()).difference(new Set(['symbol']));
const ARIA_ID_ATTRS = new Set(['aria-labelledby', 'aria-describedby', 'aria-controls', 'aria-owns', 'aria-details', 'aria-errormessage', 'aria-flowto', 'aria-activedescendant']);
const SYMBOL_ATTRIBUTES = _collections.inheritableAttrs
    .union(new Set(['class', 'clip-path', 'filter', 'mask', 'opacity', 'overflow', 'preserveAspectRatio', 'style', 'xml:lang', 'xml:space']))
    .union(ARIA_ID_ATTRS)
    .difference(new Set(['color-profile', 'glyph-orientation-horizontal', 'glyph-orientation-vertical', 'transform']));
const OPTIMIZE_PLUGINS: readonly PluginConfig[] = [{ name: 'preset-default', params: { overrides: { mergeStyles: false, inlineStyles: false, minifyStyles: false, cleanupIds: false, removeUnknownsAndDefaults: { defaultAttrs: false } } } }];

// --- [MODELS] --------------------------------------------------------------------------

const decodeXmlId = Schema.decodeOption(SpriteRef.XmlId);
const decodeSymbolName = Schema.decodeOption(SpriteRef.SymbolName);
const decodePrefix = Schema.decodeOption(SpriteRef.Prefix);

class Sprite extends Schema.Class<Sprite, { readonly brand: unique symbol }>('Sprite')({
    svg: Schema.NonEmptyString,
    prefix: SpriteRef.Prefix,
    symbols: Schema.Record(SpriteRef.SymbolName, Box).check(Schema.isMinProperties(1)),
}) {
    // --- [CONSTRUCTORS]

    static readonly build = Effect.fn('Sprite.build')(function* (masters: Record.ReadonlyRecord<string, Master>, options?: { readonly prefix?: string; readonly optimize?: boolean }) {
        const prefix = yield* Effect.fromOption(decodePrefix(options?.prefix ?? ''), IconographyError.of({ _tag: 'Unsupported', detail: `invalid sprite prefix '${options?.prefix ?? ''}'` }, 'sprite'));
        const sorted = Array.sortWith(Record.toEntries(masters), ([name]) => name, Order.String);
        const entries = yield* Effect.fromOption(Option.liftPredicate(sorted, Array.isReadonlyArrayNonEmpty), IconographyError.of({ _tag: 'Unsupported', detail: 'sprite requires at least one master' }, 'sprite'));
        const validated = yield* Effect.forEach(entries, ([name, master]) => validateSymbolEntry(name, master, prefix));
        const symbolIds = validated.map(({ symbolId }) => symbolId);
        const extracted = yield* Effect.forEach(validated, (entry, index) => extractSymbol(entry, index, symbolIds, options?.optimize === true));
        const namespaces = yield* collectNamespaces(extracted.flatMap(({ namespaces: ns }) => ns));
        const svg = yield* assembleSprite(
            extracted.flatMap(({ defs }) => defs),
            extracted.map(({ symbol }) => symbol),
            namespaces,
        );
        return Sprite.make({ svg, prefix, symbols: Record.fromEntries(validated.map(({ name, master }) => [name, master.viewBox] as const)) });
    });

    // --- [OPERATIONS]

    id(name: string): Option.Option<string> {
        return Option.as(Record.get(this.symbols, name), `${this.prefix}${name}`);
    }
    href(name: string): Option.Option<string> {
        return Option.map(this.id(name), (symbolId) => `#${symbolId}`);
    }
    viewBox(name: string): Option.Option<Box> {
        return Record.get(this.symbols, name);
    }
    ref(name: string): Option.Option<SpriteRef> {
        return Option.map(Record.get(this.symbols, name), (box) => SpriteRef.of(this.prefix, name, box));
    }
    refs(): Record.ReadonlyRecord<string, SpriteRef> {
        return Record.map(this.symbols, (box, name) => SpriteRef.of(this.prefix, name, box));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const whenSome = <A>(option: Option.Option<A>, action: (value: A) => void): void => Option.match(option, { onNone: Function.constVoid, onSome: action });
const runWhen = (condition: boolean, action: () => void): void => whenSome(Option.liftPredicate(condition, Predicate.isTruthy), action);
const isXmlElement = (child: Xml.Element | string): child is Xml.Element => !Predicate.isString(child);
const isKeyframes = ({ name }: Atrule): boolean => keyword(name).basename === 'keyframes';
const isSelector = (node: CssNode): node is Selector => node.type === 'Selector';
const isKeyframeToken = (node: CssNode | null): node is Identifier | StringNode => node !== null && (node.type === 'Identifier' || node.type === 'String');
const isRootToken = (node: CssNode): boolean => (node.type === 'TypeSelector' && node.name.toLowerCase() === 'svg') || (node.type === 'PseudoClassSelector' && node.name.toLowerCase() === 'root');
const isDefsToken = (node: CssNode): boolean => node.type === 'TypeSelector' && node.name.toLowerCase() === 'defs';
const readKeyframeName = (node: Identifier | StringNode): string => (node.type === 'Identifier' ? ident.decode(node.name) : node.value);
const keyframeToken = (rule: Atrule): Identifier | StringNode | null => Option.getOrNull(Option.liftPredicate(isKeyframes(rule) && rule.prelude?.type === 'AtrulePrelude' ? rule.prelude.children.first : null, isKeyframeToken));
const writeKeyframeName = (node: Identifier | StringNode, renamed: string): void => {
    Object.assign(node, node.type === 'Identifier' ? { name: ident.encode(renamed) } : { value: renamed });
};
const uniqueString = (candidateAt: (salt: number) => string, collides: (candidate: string) => boolean, salt = 0): string => (collides(candidateAt(salt)) ? uniqueString(candidateAt, collides, salt + 1) : candidateAt(salt));

const validateSymbolEntry = (name: string, master: Master, prefix: string) =>
    Option.match(decodeSymbolName(name), {
        onNone: IconographyError.of({ _tag: 'Unsupported', detail: `invalid symbol name '${name}'` }, name),
        onSome: () => Option.match(decodeXmlId(`${prefix}${name}`), { onNone: IconographyError.of({ _tag: 'Unsupported', detail: `invalid symbol id '${prefix}${name}'` }, name), onSome: (symbolId) => Effect.succeed({ name, symbolId, master }) }),
    });

const collectNamespaces = (entries: readonly (readonly [string, string, string])[]) => {
    const namespaces = new Map<string, string>();
    const conflict = entries.find(([, attr, uri]) => namespaces.getOrInsert(attr, uri) !== uri);
    return conflict === undefined ? Effect.succeed(namespaces) : IconographyError.of({ _tag: 'Unsupported', detail: `conflicting namespace '${conflict[1]}'` }, conflict[0])();
};

const normalizeSvgElement = (element: Xml.Element): Xml.Element => ({
    name: element.namespace === SVG_NS && element.localName !== undefined ? element.localName : element.name,
    ...(element.namespace === undefined ? {} : { namespace: element.namespace }),
    ...(element.localName === undefined ? {} : { localName: element.localName }),
    ...(element.namespaces === undefined ? {} : { namespaces: element.namespaces }),
    attributes: Record.filterMap(element.attributes, (value, key) => ((key === 'xmlns' || key.startsWith('xmlns:')) && value === SVG_NS ? Result.failVoid : Result.succeed(value))),
    children: element.children.map((child) => (isXmlElement(child) ? normalizeSvgElement(child) : child)),
});

const rewriteAnimation = (declaration: Declaration, names: ReadonlyMap<string, string>) => {
    const { basename, custom } = property(declaration.property);
    runWhen(declaration.value.type === 'Value' && !custom && (basename === 'animation' || basename === 'animation-name'), () => {
        const match = lexer.matchDeclaration(declaration);
        const hasVar = find(declaration.value, (node) => node.type === 'Function' && ident.decode(node.name).toLowerCase() === 'var') !== null;
        const tokens = declaration.value.type === 'Value' && (match.matched !== null || hasVar) ? Iterator.from(declaration.value.children).filter(isKeyframeToken).toArray() : [];
        Array.filterMap(tokens, (token) => {
            const renamed = names.get(readKeyframeName(token));
            return renamed !== undefined && (match.matched === null ? lexer.matchProperty(declaration.property, token) : match).isType(token, 'keyframes-name') ? Result.succeed([token, renamed] as const) : Result.failVoid;
        }).forEach(([token, renamed]) => writeKeyframeName(token, renamed));
    });
};

const hasHoistedId = (nodes: readonly CssNode[], hoistedIds: ReadonlySet<string>): boolean => Array.takeWhile(nodes, (node) => node.type !== 'Combinator').some((node) => node.type === 'IdSelector' && hoistedIds.has(ident.decode(node.name)));
const mayMatchHoisted = (nodes: readonly CssNode[], ctx: RewriteContext): boolean =>
    ctx.hoistedTags.size > 0 && !nodes.some((node) => node.type === 'IdSelector') && nodes.some((node) => (node.type === 'TypeSelector' && (node.name === '*' || ctx.hoistedTags.has(node.name.toLowerCase()))) || (node.type === 'ClassSelector' && ctx.hoistedClasses.has(ident.decode(node.name))));

const prependScope = ({ children }: Selector, id: string, addCombinator: boolean): void => {
    runWhen(addCombinator, () => {
        children.prependData({ type: 'Combinator', name: ' ' });
    });
    children.prependData({ type: 'IdSelector', name: id });
};

const scopeSelector = (selector: Selector, ctx: RewriteContext): Option.Option<Selector> => {
    const nodes = selector.children.toArray();
    const [first, second] = nodes;
    const isSymbolId = (node: CssNode | null | undefined) => node?.type === 'IdSelector' && node.name === ctx.symbol;
    const dropsToHoisted = first !== undefined && (isRootToken(first) || isDefsToken(first) || isSymbolId(first)) && second?.type === 'Combinator' && hasHoistedId(nodes.slice(2), ctx.hoistedIds);
    return Match.value({ keep: first === undefined || isSymbolId(first) || hasHoistedId(nodes, ctx.hoistedIds), dropsToHoisted, defsScoped: first !== undefined && isDefsToken(first) && second?.type === 'Combinator', rootScoped: first !== undefined && isRootToken(first) }).pipe(
        Match.when({ keep: true }, Option.none<Selector>),
        Match.when({ dropsToHoisted: true }, () => {
            selector.children.shift();
            selector.children.shift();
            return Option.none<Selector>();
        }),
        Match.when({ defsScoped: true }, () => {
            selector.children.shift();
            prependScope(selector, ctx.hoistedGroup, false);
            ctx.hoistedGroupUsed.add(ctx.hoistedGroup);
            return Option.none<Selector>();
        }),
        Match.when({ rootScoped: true }, () => {
            selector.children.shift();
            runWhen(!isSymbolId(selector.children.first), () => prependScope(selector, ctx.symbol, false));
            return Option.none<Selector>();
        }),
        Match.orElse(() => {
            const extra = (mayMatchHoisted(nodes, ctx) ? Option.liftPredicate(clone(selector), isSelector) : Option.none<Selector>()).pipe(
                Option.map((copy) => {
                    prependScope(copy, ctx.hoistedGroup, true);
                    ctx.hoistedGroupUsed.add(ctx.hoistedGroup);
                    return copy;
                }),
            );
            prependScope(selector, ctx.symbol, true);
            return extra;
        }),
    );
};

const rewriteCssAst = (sheet: CssNode, ctx: RewriteContext): string => {
    walk(sheet, {
        leave(this: WalkContext, node: CssNode) {
            Match.value(node).pipe(
                Match.when({ type: 'Atrule' }, (atrule) =>
                    whenSome(Option.fromNullishOr(keyframeToken(atrule)).pipe(Option.flatMap((token) => Option.fromUndefinedOr(ctx.keyframes.get(readKeyframeName(token))).pipe(Option.map((renamed) => [token, renamed] as const)))), ([token, renamed]) => writeKeyframeName(token, renamed)),
                ),
                Match.when({ type: 'IdSelector' }, (selector) => {
                    const mapped = ctx.idMap.get(ident.decode(selector.name));
                    Object.assign(selector, mapped === undefined ? {} : { name: ident.encode(mapped) });
                }),
                Match.when({ type: 'Url' }, (urlNode) => {
                    Object.assign(urlNode, { value: rewriteHref(urlNode.value, ctx.idMap) });
                }),
                Match.when({ type: 'Declaration' }, (declaration) => runWhen(ctx.keyframes.size > 0, () => rewriteAnimation(declaration, ctx.keyframes))),
                Match.when({ type: 'Rule' }, (rule) =>
                    whenSome(
                        Option.liftPredicate(rule.prelude, (prelude): prelude is SelectorList => prelude.type === 'SelectorList' && this.rule === null && (this.atrule === null || !isKeyframes(this.atrule))),
                        (prelude) =>
                            Array.getSomes(
                                Iterator.from(prelude.children)
                                    .filter(isSelector)
                                    .map((selector) => scopeSelector(selector, ctx))
                                    .toArray(),
                            ).forEach((extra) => {
                                prelude.children.appendData(extra);
                            }),
                    ),
                ),
                Match.orElse(() => undefined),
            );
        },
    });
    return generate(sheet);
};

const isHrefAttribute = (element: Xml.Element, key: string): boolean => key === 'href' || (key.includes(':') && Option.exists(Xml.resolveQName(element, key), ({ namespace, localName }) => namespace === XLINK_NS && localName === 'href'));

const rewriteHref = (value: string, idMap: ReadonlyMap<string, string>): string => {
    const trimmed = value.trim();
    const mapped = trimmed.startsWith('#') ? idMap.get(trimmed.slice(1)) : undefined;
    return mapped === undefined ? value : `#${mapped}`;
};

const rewriteAttributeValue = (element: Xml.Element, key: string, value: string, ctx: RewriteContext, isRoot: boolean): string =>
    Match.value(key).pipe(
        Match.when(
            (attr) => attr === 'id' && !isRoot,
            () => ctx.idMap.get(value) ?? value,
        ),
        Match.when('style', () => rewriteCssAst(parse(value, { context: 'declarationList', parseCustomProperty: true }), ctx)),
        Match.when(
            (attr) => isHrefAttribute(element, attr),
            () => rewriteHref(value, ctx.idMap),
        ),
        Match.when(
            (attr) => ARIA_ID_ATTRS.has(attr),
            () => value.replaceAll(/\S+/gu, (token) => ctx.idMap.get(token) ?? token),
        ),
        Match.orElse(() => (value.includes('url(') ? value.replaceAll(URL_SPACE_REF, (match, _quote, id: string) => Option.match(Option.fromUndefinedOr(ctx.idMap.get(id)), { onNone: () => match, onSome: (mapped) => `url(#${mapped})` })) : value)),
    );

const rewriteElementTree = (element: Xml.Element, ctx: RewriteContext, styleAsts: ReadonlyMap<Xml.Element, CssNode>): Xml.Element => {
    const attributes = Record.map(element.attributes, (value, key) => rewriteAttributeValue(element, key, value, ctx, false));
    return Option.match(Option.fromUndefinedOr(styleAsts.get(element)), {
        onSome: (sheet) => ({ ...element, attributes, children: [rewriteCssAst(sheet, ctx)] }),
        onNone: () => ({ ...element, attributes, children: element.children.map((child) => (isXmlElement(child) ? rewriteElementTree(child, ctx, styleAsts) : child)) }),
    });
};

const idOf = (el: Xml.Element) => Option.filter(Xml.attribute(el, '', 'id'), String.isNonEmpty);

const partitionChild = (child: Xml.Element | string) =>
    isXmlElement(child)
        ? Match.value(child).pipe(
              Match.when({ name: 'defs' }, (defsEl) => Result.succeed({ defs: defsEl.children, namespaces: Record.toEntries(defsEl.attributes).filter(([key]) => key.startsWith('xmlns:')) })),
              Match.when(
                  ({ name }) => DEFINITION_ELEMENTS.has(name),
                  (defEl) => Result.succeed({ defs: [defEl], namespaces: Array.empty<readonly [string, string]>() }),
              ),
              Match.orElse((retained) => Result.fail<Xml.Element | string>(retained)),
          )
        : Result.fail<Xml.Element | string>(child);

const partitionRoot = (node: Xml.Element, symbolId: string, viewBox: Box, index: number, symbolIds: readonly string[]) => {
    const [hoistedRaw, retainedRaw] = Array.partition(node.children, partitionChild);
    const hoistedChildren = hoistedRaw.flatMap(({ defs }) => defs);
    const hoistedElements = hoistedChildren.filter(isXmlElement).flatMap(Master.descendants);
    const allDescendants = [...hoistedElements, ...retainedRaw.filter(isXmlElement).flatMap(Master.descendants)];
    const rootId = idOf(node);
    const descendantIds = Array.getSomes(allDescendants.map(idOf));
    const taken = [...symbolIds, ...Option.toArray(rootId), ...descendantIds];
    const internalPrefix = uniqueString(
        (salt) => (salt === 0 ? `_s${index}_` : `_s${index}_${salt}_`),
        (candidate) => taken.some((id) => id.startsWith(candidate)),
    );
    const idMap = new Map<string, string>([
        ...descendantIds.map((id) => [id, `${internalPrefix}${id}`] as const),
        ...rootId.pipe(
            Option.map((id) => [id, symbolId] as const),
            Option.toArray,
        ),
    ]);
    const styleAsts = new Map<Xml.Element, CssNode>(
        Array.filterMap(allDescendants, (el) => {
            const text = el.name === 'style' ? el.children.filter(Predicate.isString).join('') : '';
            return text.length > 0 ? Result.succeed([el, parse(text, { context: 'stylesheet', parseCustomProperty: true })] as const) : Result.failVoid;
        }),
    );
    const keyframes = new Map<string, string>();
    [...styleAsts.values()].forEach((sheet) =>
        walk(sheet, {
            visit: 'Atrule',
            enter: (rule) =>
                whenSome(Option.fromNullishOr(keyframeToken(rule)), (token) => {
                    keyframes.getOrInsert(readKeyframeName(token), `${internalPrefix}${readKeyframeName(token)}`);
                }),
        }),
    );
    const hoistedIds = new Set(Array.getSomes(hoistedElements.map(idOf)).map((id) => idMap.get(id) ?? id));
    const hoistedTags = new Set(hoistedElements.map((el) => el.name.toLowerCase()));
    const hoistedClasses = new Set(
        hoistedElements.flatMap((el) =>
            Option.getOrElse(Xml.attribute(el, '', 'class'), () => '')
                .split(/\s+/u)
                .filter(String.isNonEmpty),
        ),
    );
    const usedIds = new Set([...symbolIds, ...idMap.values()]);
    const hoistedGroup = uniqueString(
        (salt) => (salt === 0 ? `${internalPrefix}defs` : `${internalPrefix}defs_${salt}`),
        (candidate) => usedIds.has(candidate),
    );
    const hoistedGroupUsed = new Set<string>();
    const ctx: RewriteContext = { symbol: ident.encode(symbolId), idMap, hoistedIds, hoistedTags, hoistedClasses, hoistedGroup: ident.encode(hoistedGroup), hoistedGroupUsed, keyframes };
    const mapChild = (child: Xml.Element | string) => (isXmlElement(child) ? rewriteElementTree(child, ctx, styleAsts) : child);
    const rewrittenDefs = hoistedChildren.map(mapChild);
    const rewrittenRetained = retainedRaw.map(mapChild);
    const attributes = Record.filterMap(node.attributes, (value, key) => (SYMBOL_ATTRIBUTES.has(key) ? Result.succeed(rewriteAttributeValue(node, key, value, ctx, true)) : Result.failVoid));
    const namespaces = [...Record.toEntries(node.attributes).filter(([key]) => key.startsWith('xmlns:')), ...hoistedRaw.flatMap(({ namespaces: ns }) => ns)];
    const defs: readonly (Xml.Element | string)[] = hoistedGroupUsed.size > 0 && rewrittenDefs.length > 0 ? [{ name: 'g', attributes: { id: hoistedGroup }, children: rewrittenDefs }] : rewrittenDefs;
    return { namespaces, defs, symbol: { name: 'symbol', attributes: { id: symbolId, viewBox: viewBox.toViewBox(), ...attributes }, children: rewrittenRetained } satisfies Xml.Element };
};

const extractSymbol = Effect.fnUntraced(function* ({ name, symbolId, master }: { readonly name: string; readonly symbolId: string; readonly master: Master }, index: number, symbolIds: readonly string[], optimizeFlag: boolean) {
    const source = optimizeFlag ? yield* Effect.try({ try: () => optimize(master.source, { multipass: true, plugins: [...OPTIMIZE_PLUGINS] }).data, catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, name) }) : master.source;
    const normalized = normalizeSvgElement(yield* Master.parseSvgRoot(source, name));
    const partitioned = yield* Effect.try({ try: () => partitionRoot(normalized, symbolId, master.viewBox, index, symbolIds), catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid svg style' }, name) });
    return { ...partitioned, namespaces: partitioned.namespaces.map(([attr, uri]) => [name, attr, uri] as const) };
});

const assembleSprite = (defs: readonly (Xml.Element | string)[], symbols: readonly Xml.Element[], namespaces: ReadonlyMap<string, string>) =>
    Stream.fromIterable(
        Xml.toEvents({
            name: 'svg',
            attributes: { xmlns: SVG_NS, width: '0', height: '0', 'aria-hidden': 'true', style: 'position:absolute;width:0;height:0;overflow:hidden', ...Record.fromEntries(namespaces) },
            children: [...(defs.length > 0 ? [{ name: 'defs', attributes: {}, children: [...defs] } satisfies Xml.Element] : []), ...symbols],
        }),
    ).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.mapError(IconographyError.of({ _tag: 'Unreadable', detail: 'invalid sprite xml' }, 'sprite')));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sprite };
