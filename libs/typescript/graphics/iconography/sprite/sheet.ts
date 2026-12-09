import { aria } from 'aria-query';
import { Array, Effect, Match, Option, Order, Predicate, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { _collections } from 'svgo/browser';
import { IconographyError } from '#/errors';
import { Master } from '#/source/master';
import { SpriteSymbol } from '#/sprite/symbol';
import { type Atrule, clone, type CssNode, find, findAll, generate, type Identifier, ident, keyword, lexer, parse, property, type Selector, type StringNode, walk, type WalkContext } from '#css-tree';

// --- [TYPES] ---------------------------------------------------------------------------

interface RewriteContext {
    readonly symbol: string;
    readonly idMap: ReadonlyMap<string, string>;
    readonly hoistedIds: ReadonlySet<string>;
    readonly hoistedTags: ReadonlySet<string>;
    readonly hoistedClasses: ReadonlySet<string>;
    readonly hoistedGroup: string;
    readonly keyframes: ReadonlyMap<string, string>;
}
type Rewritten<A> = readonly [value: A, scopesHoisted: boolean];
type Lexeme = { readonly raw: string; readonly char: string; readonly escaped: boolean };
type TimingHead = { readonly raw: string; readonly name: string };
type TimingScan = { readonly text: string; readonly head: Option.Option<TimingHead> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const SVG_NS = 'http://www.w3.org/2000/svg';
const URL_SPACE_REF = /url\(\s*(?<quote>['"])?\s*#(?<id>[^'"\s)]+)\s*\k<quote>?\s*\)/giu;
const DEFINITION_ELEMENTS = (_collections.elemsGroups['nonRendering'] ?? new Set<string>()).union(_collections.elemsGroups['paintServer'] ?? new Set<string>()).difference(new Set(['symbol']));
const SMIL_ESCAPE = '\\';
const SMIL_DELIMITERS = new Set(['+', '-', ';', '(', ')']);
const SMIL_ESCAPED = SMIL_DELIMITERS.union(new Set(['.', SMIL_ESCAPE]));
const TIMING_ITEM: TimingHead = { raw: '', name: '' };

// --- [MODELS] --------------------------------------------------------------------------

const SymbolName = Schema.String.check(Schema.isPattern(/^[A-Za-z0-9._-]+$/u));
const decodeXmlId = Schema.decodeOption(SpriteSymbol.fields.id);
const decodeSymbolName = Schema.decodeOption(SymbolName);
const decodePrefix = Schema.decodeOption(Schema.Union([Schema.Literal(''), SpriteSymbol.fields.id]));

class SpriteSheet extends Schema.Class<SpriteSheet, { readonly brand: unique symbol }>('SpriteSheet')({
    svg: Schema.NonEmptyString,
    symbols: Schema.Record(SymbolName, SpriteSymbol).check(Schema.isMinProperties(1)),
}) {
    // --- [CONSTRUCTORS]

    static readonly build = Effect.fn('SpriteSheet.build')(function* (masters: Record.ReadonlyRecord<string, Master>, options?: { readonly prefix?: string; readonly optimize?: boolean }) {
        const idPrefix = yield* Effect.fromOption(decodePrefix(options?.prefix ?? ''), IconographyError.from({ _tag: 'Attribute', name: 'id', value: options?.prefix ?? '' }, 'sprite'));
        const sorted = Array.sortWith(Record.toEntries(masters), ([name]) => name, Order.String);
        const entries = yield* Effect.fromOption(Option.liftPredicate(sorted, Array.isReadonlyArrayNonEmpty), IconographyError.from({ _tag: 'Missing', names: ['symbol'] }, 'sprite'));
        const validated = yield* Effect.forEach(entries, ([name, master]) =>
            Option.match(decodeSymbolName(name), {
                onNone: () => IconographyError.of({ _tag: 'Attribute', name: 'id', value: name }, name),
                onSome: () => Option.match(decodeXmlId(`${idPrefix}${name}`), { onNone: () => IconographyError.of({ _tag: 'Attribute', name: 'id', value: `${idPrefix}${name}` }, name), onSome: (symbolId) => Effect.succeed({ name, symbolId, master }) }),
            }),
        );
        const symbolIds = validated.map(({ symbolId }) => symbolId);
        const extracted = yield* Effect.forEach(
            validated,
            Effect.fnUntraced(function* ({ name, symbolId, master }, index) {
                const node = unprefixSvg((options?.optimize === true ? yield* master.optimize() : master).root);
                return yield* Effect.try({
                    try: () => {
                        const [hoistedRaw, retainedRaw] = Array.partition(node.children, (child) =>
                            isXmlElement(child)
                                ? Match.value(child).pipe(
                                      Match.when({ name: 'defs' }, (defsEl) => Result.succeed({ defs: defsEl.children, scope: defsEl.namespaces })),
                                      Match.when(
                                          (element) => DEFINITION_ELEMENTS.has(element.name),
                                          (defEl) => Result.succeed({ defs: [defEl], scope: node.namespaces }),
                                      ),
                                      Match.orElse((retained) => Result.fail<Xml.Element | string>(retained)),
                                  )
                                : Result.fail<Xml.Element | string>(child),
                        );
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
                        const keyframes = new Map(
                            [...styleAsts.values()]
                                .flatMap((sheet) => findAll(sheet, (candidate) => candidate.type === 'Atrule'))
                                .flatMap((rule) => (rule.type === 'Atrule' ? Array.fromNullishOr(keyframeToken(rule)) : []))
                                .map((token) => [readKeyframeName(token), `${internalPrefix}${readKeyframeName(token)}`] as const),
                        );
                        const hoistedIds = new Set(Array.getSomes(hoistedElements.map(idOf)).map((id) => idMap.get(id) ?? id));
                        const hoistedTags = new Set(hoistedElements.map((el) => el.name.toLowerCase()));
                        const hoistedClasses = new Set(hoistedElements.flatMap((el) => Option.toArray(Xml.attribute(el, '', 'class')).flatMap(tokensOf)));
                        const usedIds = new Set([...symbolIds, ...idMap.values()]);
                        const hoistedGroup = uniqueString(
                            (salt) => (salt === 0 ? `${internalPrefix}defs` : `${internalPrefix}defs_${salt}`),
                            (candidate) => usedIds.has(candidate),
                        );
                        const ctx: RewriteContext = { symbol: ident.encode(symbolId), idMap, hoistedIds, hoistedTags, hoistedClasses, hoistedGroup: ident.encode(hoistedGroup), keyframes };
                        const [rewrittenDefs, defsScoped] = rewriteChildren(hoistedChildren, ctx, styleAsts);
                        const [rewrittenRetained, retainedScoped] = rewriteChildren(retainedRaw, ctx, styleAsts);
                        const attributes = Record.map(
                            Record.filter(node.attributes, (_, key) => SYMBOL_ATTRIBUTES.has(key)),
                            rewriteAttributeValue(node, ctx),
                        );
                        const namespaces = [node.namespaces, ...hoistedRaw.map(Struct.get('scope'))].flatMap((scope) => Record.toEntries(Record.filter(bindingsOf(scope), (uri, prefix) => String.isEmpty(prefix) || uri !== SVG_NS)).map(([prefix, uri]) => [name, prefix, uri] as const));
                        const defs: readonly (Xml.Element | string)[] = (defsScoped || retainedScoped) && Array.isReadonlyArrayNonEmpty(rewrittenDefs) ? [{ name: 'g', attributes: { id: hoistedGroup }, children: rewrittenDefs }] : rewrittenDefs;
                        return { namespaces, defs, symbol: { name: 'symbol', attributes: { id: symbolId, viewBox: master.viewBox.toViewBox(), ...attributes }, children: rewrittenRetained } satisfies Xml.Element };
                    },
                    catch: IconographyError.from({ _tag: 'Malformed', format: 'css' }, name),
                });
            }),
        );
        const declarations = new Map([['', SVG_NS]]);
        yield* Array.findFirst(extracted.flatMap(Struct.get('namespaces')), ([, prefix, uri]) => declarations.getOrInsert(prefix, uri) !== uri).pipe(
            Option.map(([subject, prefix]) => IconographyError.of({ _tag: 'Conflict', key: declarationName(prefix) }, subject)),
            Effect.transposeOption,
        );
        const defs = extracted.flatMap(Struct.get('defs'));
        const svg = yield* Stream.fromIterable(
            Xml.toEvents({
                name: 'svg',
                attributes: { ...Record.fromEntries(declarations.entries().map(([prefix, uri]) => [declarationName(prefix), uri] as const)), width: '0', height: '0', 'aria-hidden': 'true', style: 'position:absolute;width:0;height:0;overflow:hidden' },
                children: [...(defs.length > 0 ? [{ name: 'defs', attributes: {}, children: [...defs] } satisfies Xml.Element] : []), ...extracted.map(Struct.get('symbol'))],
            }),
        ).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.orDie);
        return SpriteSheet.make({ svg, symbols: Record.fromEntries(validated.map(({ name, symbolId, master: { viewBox } }) => [name, SpriteSymbol.make({ id: symbolId, viewBox: [viewBox.x, viewBox.y, viewBox.width, viewBox.height] })] as const)) });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
const tokensOf = (value: string): readonly string[] => value.split(/\s+/u).filter(String.isNonEmpty);
const idOf = (el: Xml.Element) => Option.filter(Xml.attribute(el, '', 'id'), String.isNonEmpty);

const unprefixSvg = (element: Xml.Element): Xml.Element => ({
    ...element,
    name: element.namespace === SVG_NS ? (element.localName ?? element.name) : element.name,
    children: element.children.map((child) => (isXmlElement(child) ? unprefixSvg(child) : child)),
});
const bindingsOf = (scope: Xml.Namespaces | undefined): Record.ReadonlyRecord<string, string> => (scope === undefined ? {} : { ...bindingsOf(scope.parent), ...scope.declarations });
const declarationName = (prefix: string): string => (String.isEmpty(prefix) ? 'xmlns' : `xmlns:${prefix}`);

const hasHoistedId = (nodes: readonly CssNode[], hoistedIds: ReadonlySet<string>): boolean => Array.takeWhile(nodes, (node) => node.type !== 'Combinator').some((node) => node.type === 'IdSelector' && hoistedIds.has(ident.decode(node.name)));
const prependScope = ({ children }: Selector, id: string, addCombinator: boolean): void => {
    if (addCombinator) {
        children.prependData({ type: 'Combinator', name: ' ' });
    }
    children.prependData({ type: 'IdSelector', name: id });
};

const mapIdref = (value: string, { idMap }: RewriteContext): string => idMap.get(value) ?? value;
const rewriteHref = (value: string, { idMap }: RewriteContext): string => {
    const trimmed = value.trim();
    const mapped = trimmed.startsWith('#') ? idMap.get(trimmed.slice(1)) : undefined;
    return mapped === undefined ? value : `#${mapped}`;
};

const rewriteTiming = (value: string, { idMap }: RewriteContext): string => {
    const [pending, lexemes] = Array.mapAccum(Array.fromIterable(value), false, (escaping, char): [boolean, Option.Option<Lexeme>] =>
        escaping ? [false, Option.some({ raw: `${SMIL_ESCAPE}${char}`, char, escaped: true })] : [char === SMIL_ESCAPE, Option.liftPredicate({ raw: char, char, escaped: false }, () => char !== SMIL_ESCAPE)],
    );
    const { text, head } = Array.reduce([...Array.getSomes(lexemes), ...(pending ? [{ raw: SMIL_ESCAPE, char: SMIL_ESCAPE, escaped: true }] : [])], { text: '', head: Option.some(TIMING_ITEM) }, (scan: TimingScan, lexeme: Lexeme): TimingScan => {
        const next = Option.liftPredicate(TIMING_ITEM, () => !lexeme.escaped && lexeme.char === ';');
        return Option.match(scan.head, {
            onNone: () => ({ text: scan.text + lexeme.raw, head: next }),
            onSome: (open) =>
                Match.value(lexeme).pipe(
                    Match.when({ escaped: false, char: '.' }, () => {
                        const target = Option.filter(Option.fromUndefinedOr(idMap.get(open.name)), () => Number.isNaN(Number.parseInt(open.name, 10)));
                        const written = Option.match(target, {
                            onNone: () => open.raw,
                            onSome: (mapped) =>
                                Array.fromIterable(mapped)
                                    .map((char) => (SMIL_ESCAPED.has(char) ? `${SMIL_ESCAPE}${char}` : char))
                                    .join(''),
                        });
                        return { text: scan.text + written + lexeme.raw, head: Option.none() };
                    }),
                    Match.when({ escaped: false, char: (char: string) => String.isEmpty(char.trim()) }, () => (String.isEmpty(open.raw) ? { text: scan.text + lexeme.raw, head: scan.head } : { text: scan.text + open.raw + lexeme.raw, head: Option.none() })),
                    Match.when({ escaped: false, char: (char: string) => SMIL_DELIMITERS.has(char) }, () => ({ text: scan.text + open.raw + lexeme.raw, head: next })),
                    Match.orElse(() => ({ text: scan.text, head: Option.some({ raw: open.raw + lexeme.raw, name: open.name + lexeme.char }) })),
                ),
        });
    });
    return text + Option.match(head, { onNone: () => '', onSome: ({ raw }) => raw });
};

const rewriteCssAst = (sheet: CssNode, ctx: RewriteContext): Rewritten<string> => {
    walk(sheet, {
        leave(this: WalkContext, node: CssNode) {
            Match.value(node).pipe(
                Match.when({ type: 'Atrule' }, (atrule) => {
                    const token = keyframeToken(atrule);
                    const renamed = token === null ? undefined : ctx.keyframes.get(readKeyframeName(token));
                    if (token !== null && renamed !== undefined) {
                        writeKeyframeName(token, renamed);
                    }
                }),
                Match.when({ type: 'IdSelector' }, (selector) => {
                    const mapped = ctx.idMap.get(ident.decode(selector.name));
                    Object.assign(selector, mapped === undefined ? {} : { name: ident.encode(mapped) });
                }),
                Match.when({ type: 'Url' }, (urlNode) => {
                    Object.assign(urlNode, { value: rewriteHref(urlNode.value, ctx) });
                }),
                Match.when({ type: 'Declaration' }, (declaration) => {
                    const { basename, custom } = property(declaration.property);
                    if (ctx.keyframes.size > 0 && declaration.value.type === 'Value' && !custom && (basename === 'animation' || basename === 'animation-name')) {
                        const match = lexer.matchDeclaration(declaration);
                        const hasVar = find(declaration.value, (child) => child.type === 'Function' && ident.decode(child.name).toLowerCase() === 'var') !== null;
                        const tokens = match.matched !== null || hasVar ? Iterator.from(declaration.value.children).filter(isKeyframeToken).toArray() : [];
                        Array.filterMap(tokens, (token) => {
                            const renamed = ctx.keyframes.get(readKeyframeName(token));
                            return renamed !== undefined && (match.matched === null ? lexer.matchProperty(declaration.property, token) : match).isType(token, 'keyframes-name') ? Result.succeed([token, renamed] as const) : Result.failVoid;
                        }).forEach(([token, renamed]) => writeKeyframeName(token, renamed));
                    }
                }),
                Match.orElse(() => undefined),
            );
        },
    });
    walk(sheet, {
        visit: 'Rule',
        enter(this: WalkContext, rule) {
            const prelude = rule.prelude.type === 'SelectorList' && this.rule === null && (this.atrule === null || !isKeyframes(this.atrule)) ? rule.prelude : undefined;
            Iterator.from(prelude?.children ?? [])
                .filter(isSelector)
                .toArray()
                .flatMap((selector) => {
                    const nodes = selector.children.toArray();
                    const [first, second] = nodes;
                    const isSymbolId = (node: CssNode | null | undefined) => node?.type === 'IdSelector' && node.name === ctx.symbol;
                    const dropsToHoisted = first !== undefined && (isRootToken(first) || isDefsToken(first) || isSymbolId(first)) && second?.type === 'Combinator' && hasHoistedId(nodes.slice(2), ctx.hoistedIds);
                    return Option.toArray(
                        Match.value({ keep: first === undefined || isSymbolId(first) || hasHoistedId(nodes, ctx.hoistedIds), dropsToHoisted, defsScoped: first !== undefined && isDefsToken(first) && second?.type === 'Combinator', rootScoped: first !== undefined && isRootToken(first) }).pipe(
                            Match.when({ keep: true }, Option.none<Selector>),
                            Match.when({ dropsToHoisted: true }, () => {
                                selector.children.shift();
                                selector.children.shift();
                                return Option.none<Selector>();
                            }),
                            Match.when({ defsScoped: true }, () => {
                                selector.children.shift();
                                prependScope(selector, ctx.hoistedGroup, false);
                                return Option.none<Selector>();
                            }),
                            Match.when({ rootScoped: true }, () => {
                                selector.children.shift();
                                if (!isSymbolId(selector.children.first)) {
                                    prependScope(selector, ctx.symbol, false);
                                }
                                return Option.none<Selector>();
                            }),
                            Match.orElse(() => {
                                const mayMatchHoisted =
                                    ctx.hoistedTags.size > 0 &&
                                    !nodes.some((node) => node.type === 'IdSelector') &&
                                    nodes.some((node) => (node.type === 'TypeSelector' && (node.name === '*' || ctx.hoistedTags.has(node.name.toLowerCase()))) || (node.type === 'ClassSelector' && ctx.hoistedClasses.has(ident.decode(node.name))));
                                const extra = (mayMatchHoisted ? Option.liftPredicate(clone(selector), isSelector) : Option.none<Selector>()).pipe(
                                    Option.map((copy) => {
                                        prependScope(copy, ctx.hoistedGroup, true);
                                        return copy;
                                    }),
                                );
                                prependScope(selector, ctx.symbol, true);
                                return extra;
                            }),
                        ),
                    );
                })
                .forEach((extra) => {
                    prelude?.children.appendData(extra);
                });
        },
    });
    return [generate(sheet), find(sheet, (node) => node.type === 'IdSelector' && node.name === ctx.hoistedGroup) !== null];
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
    .union(new Set(['class', 'clip-path', 'filter', 'mask', 'opacity', 'overflow', 'preserveAspectRatio', 'style', 'xml:lang', 'xml:space']))
    .union(new Set(Record.keys(ARIA_REFERENCES)))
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
                Option.exists(Xml.resolveQName(element, key), ({ namespace, localName }) => namespace === 'http://www.w3.org/1999/xlink' && localName === 'href')
                    ? rewriteHref(value, ctx)
                    : value.replaceAll(URL_SPACE_REF, (match, _quote, id: string) => Option.match(Option.fromUndefinedOr(ctx.idMap.get(id)), { onNone: () => match, onSome: (mapped) => `url(#${mapped})` })),
        });
const rewriteChildren = (children: readonly (Xml.Element | string)[], ctx: RewriteContext, styleAsts: ReadonlyMap<Xml.Element, CssNode>): Rewritten<readonly (Xml.Element | string)[]> => {
    const [rewritten, scoped] = Array.unzip(
        children.map((child): Rewritten<Xml.Element | string> =>
            Match.value(child).pipe(
                Match.when(Predicate.isString, (text) => [text, false] as const),
                Match.orElse((element) => {
                    const [nested, scopesHoisted] = Option.match(Option.fromUndefinedOr(styleAsts.get(element)), {
                        onSome: (sheet): Rewritten<readonly (Xml.Element | string)[]> => {
                            const [text, scopes] = rewriteCssAst(sheet, ctx);
                            return [[text], scopes];
                        },
                        onNone: () => rewriteChildren(element.children, ctx, styleAsts),
                    });
                    return [{ ...element, attributes: Record.map(element.attributes, rewriteAttributeValue(element, ctx)), children: nested }, scopesHoisted] as const;
                }),
            ),
        ),
    );
    return [rewritten, scoped.includes(true)];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpriteSheet };
