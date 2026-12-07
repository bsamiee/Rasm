import { Box } from '@rasm/vector/box';
import { type Atrule, type CssNode, type Declaration, find, generate, type Identifier, ident, keyword, lexer, parse, property, type Selector, type StringNode, walk, type WalkContext } from 'css-tree';
import { Array, Effect, Match, Option, Order, Predicate, Record, Result, Schema, Stream } from 'effect';
import { Xml } from 'effect/encoding';
import { _collections, optimize } from 'svgo';
import { IconographyError } from '#/error';
import type { Master } from '#/master';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SVG_NS = 'http://www.w3.org/2000/svg';
const URL_REF = /url\(\s*(?:(?<quote>['"])#(?<quoted>[^'"]+)\k<quote>|#(?<bare>[^)\s]+))\s*\)/giu;
const SMIL_REF = /(?<=^|[;\s])(?<id>[A-Za-z_][A-Za-z0-9._-]*)\.(?<event>begin|end)\b/gu;
const DEFINITION_ELEMENTS = (_collections.elemsGroups['nonRendering'] ?? new Set<string>()).union(_collections.elemsGroups['paintServer'] ?? new Set<string>()).difference(new Set(['symbol']));
const SYMBOL_ATTRIBUTES = _collections.inheritableAttrs.union(new Set(['class', 'clip-path', 'filter', 'mask', 'opacity', 'overflow', 'preserveAspectRatio', 'style', 'xml:lang', 'xml:space'])).difference(new Set(['color-profile', 'glyph-orientation-horizontal', 'glyph-orientation-vertical', 'transform']));

// --- [MODELS] --------------------------------------------------------------------------

const XmlId = Schema.String.check(Schema.isPattern(/^[A-Za-z_][A-Za-z0-9._-]*$/u));
const SymbolName = Schema.String.check(Schema.isPattern(/^[A-Za-z0-9._-]+$/u));
const Prefix = Schema.Union([Schema.Literal(''), XmlId]);
const decodeXmlId = Schema.decodeOption(XmlId);
const decodeSymbolName = Schema.decodeOption(SymbolName);
const decodePrefix = Schema.decodeOption(Prefix);

class Sprite extends Schema.Class<Sprite, { readonly brand: unique symbol }>('Sprite')({
    svg: Schema.NonEmptyString,
    prefix: Prefix,
    symbols: Schema.Record(SymbolName, Box).check(Schema.isMinProperties(1)),
}) {
    // --- [CONSTRUCTORS]

    static readonly build = Effect.fn('Sprite.build')(function* (masters: Readonly<Record<string, Master>>, options?: { readonly prefix?: string; readonly optimize?: boolean }) {
        const prefix = options?.prefix ?? '';
        if (Option.isNone(decodePrefix(prefix))) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `invalid sprite prefix '${prefix}'` }, 'sprite')();
        }
        const entries = Array.sortWith(Record.toEntries(masters), ([name]) => name, Order.String);
        if (entries.length === 0) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'sprite requires at least one master' }, 'sprite')();
        }
        const validated = yield* Effect.forEach(entries, ([name, master]) => validateSymbolEntry(name, master, prefix));
        const symbolIds = validated.map(({ symbolId }) => symbolId);
        const optimizeFlag = options?.optimize === true;
        const extracted = yield* Effect.forEach(validated, (entry, index) => extractSymbol(entry, index, symbolIds, optimizeFlag));
        const namespaces = yield* collectNamespaces(extracted.flatMap(({ namespaces: ns }) => ns));
        const svg = yield* assembleSprite(
            extracted.flatMap(({ defs }) => defs),
            extracted.map(({ symbol }) => symbol),
            namespaces,
        );
        return Sprite.make({
            svg,
            prefix,
            symbols: Record.fromEntries(validated.map(({ name, master }) => [name, master.viewBox] as const)),
        });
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

    ref(name: string): Option.Option<{ readonly id: string; readonly href: string; readonly viewBox: string }> {
        return Option.map(Record.get(this.symbols, name), (box) => makeRef(this.prefix, name, box));
    }

    refs(): Record.ReadonlyRecord<string, { readonly id: string; readonly href: string; readonly viewBox: string }> {
        return Record.map(this.symbols, (box, name) => makeRef(this.prefix, name, box));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeRef = (prefix: string, name: string, box: Box) => {
    const id = `${prefix}${name}`;
    return { id, href: `#${id}`, viewBox: box.toViewBox() } as const;
};

const validateSymbolEntry = (name: string, master: Master, prefix: string) => {
    if (Option.isNone(decodeSymbolName(name))) {
        return IconographyError.of({ _tag: 'Unsupported', detail: `invalid symbol name '${name}'` }, name)();
    }
    const symbolId = `${prefix}${name}`;
    return Option.isSome(decodeXmlId(symbolId)) ? Effect.succeed({ name, symbolId, master }) : IconographyError.of({ _tag: 'Unsupported', detail: `invalid symbol id '${symbolId}'` }, name)();
};

const collectNamespaces = (entries: readonly (readonly [string, string, string])[]) => {
    const namespaces = new Map<string, string>();
    const conflict = entries.find(([, attr, uri]) => namespaces.getOrInsert(attr, uri) !== uri);
    return conflict === undefined ? Effect.succeed(namespaces) : IconographyError.of({ _tag: 'Unsupported', detail: `conflicting namespace '${conflict[1]}'` }, conflict[0])();
};

const isXmlElement = (child: Xml.Element | string): child is Xml.Element => typeof child !== 'string';

const descendants = (element: Xml.Element): readonly Xml.Element[] => [element, ...element.children.filter(isXmlElement).flatMap(descendants)];

const normalizeSvgElement = (element: Xml.Element): Xml.Element => {
    const isSvg = element.namespace === SVG_NS && element.localName !== undefined;
    const attributes = Record.filterMap(element.attributes, (value, key) => ((key === 'xmlns' || key.startsWith('xmlns:')) && value === SVG_NS ? Result.failVoid : Result.succeed(value)));
    return {
        name: isSvg ? element.localName : element.name,
        ...(element.namespace === undefined ? {} : { namespace: element.namespace }),
        ...(element.localName === undefined ? {} : { localName: element.localName }),
        attributes,
        children: element.children.map((child) => (isXmlElement(child) ? normalizeSvgElement(child) : child)),
    };
};

const rewriteAttributeValue = (key: string, value: string, idMap: ReadonlyMap<string, string>): string | undefined => {
    if (key === 'id') {
        return idMap.get(value);
    }
    if (key === 'href' || key.endsWith(':href')) {
        const trimmed = value.trim();
        const mapped = trimmed.startsWith('#') ? idMap.get(trimmed.slice(1)) : undefined;
        return mapped === undefined ? undefined : `#${mapped}`;
    }
    if (key === 'aria-labelledby' || key === 'aria-describedby') {
        return value.replaceAll(/\S+/gu, (token) => idMap.get(token) ?? token);
    }
    if (key === 'begin' || key === 'end') {
        return value.replaceAll(SMIL_REF, (match, id: string, event: string) => {
            const mapped = idMap.get(id);
            return mapped === undefined ? match : `${mapped}.${event}`;
        });
    }
    return key !== 'style' && /url\(/iu.test(value)
        ? value.replaceAll(URL_REF, (match, _quote, quoted: string | undefined, bare: string | undefined) => {
              const mapped = idMap.get(quoted ?? bare ?? '');
              return mapped === undefined ? match : `url(#${mapped})`;
          })
        : undefined;
};

const isKeyframes = ({ name }: Atrule): boolean => keyword(name).basename === 'keyframes';

const isSelector = (node: CssNode): node is Selector => node.type === 'Selector';

const isKeyframeToken = (node: CssNode | null): node is Identifier | StringNode => node !== null && (node.type === 'Identifier' || node.type === 'String');

const keyframeToken = (rule: Atrule): Identifier | StringNode | null => {
    const token = isKeyframes(rule) && rule.prelude?.type === 'AtrulePrelude' ? rule.prelude.children.first : null;
    return isKeyframeToken(token) ? token : null;
};

const readKeyframeName = (node: Identifier | StringNode): string => (node.type === 'Identifier' ? ident.decode(node.name) : node.value);

const writeKeyframeName = (node: Identifier | StringNode, renamed: string) => {
    Object.assign(node, node.type === 'Identifier' ? { name: ident.encode(renamed) } : { value: renamed });
};

const rewriteAnimation = (declaration: Declaration, names: ReadonlyMap<string, string>) => {
    const { basename, custom } = property(declaration.property);
    const { value } = declaration;
    if (value.type !== 'Value' || custom || (basename !== 'animation' && basename !== 'animation-name')) {
        return;
    }
    const match = lexer.matchDeclaration(declaration);
    if (match.matched === null && find(value, (node) => node.type === 'Function' && ident.decode(node.name).toLowerCase() === 'var') === null) {
        return;
    }
    const targets = Array.filterMap(Iterator.from(value.children).filter(isKeyframeToken).toArray(), (token) => {
        const renamed = names.get(readKeyframeName(token));
        return renamed !== undefined && (match.matched === null ? lexer.matchProperty(declaration.property, token) : match).isType(token, 'keyframes-name') ? Result.succeed([token, renamed] as const) : Result.failVoid;
    });
    for (const [token, renamed] of targets) {
        writeKeyframeName(token, renamed);
    }
};

const scopeSelector = ({ children }: Selector, symbol: string) => {
    const { first } = children;
    if (first === null || (first.type === 'IdSelector' && first.name === symbol)) {
        return;
    }
    if ((first.type === 'TypeSelector' && first.name.toLowerCase() === 'svg') || (first.type === 'PseudoClassSelector' && first.name.toLowerCase() === 'root')) {
        children.shift();
    } else {
        children.prependData({ type: 'Combinator', name: ' ' });
    }
    children.prependData({ type: 'IdSelector', name: symbol });
};

const rewriteCssNode = (context: WalkContext, node: CssNode, symbol: string, ids: ReadonlyMap<string, string>, names: ReadonlyMap<string, string>) => {
    Match.value(node).pipe(
        Match.when({ type: 'Atrule' }, (atrule) => {
            const token = keyframeToken(atrule);
            const renamed = token === null ? undefined : names.get(readKeyframeName(token));
            if (token !== null && renamed !== undefined) {
                writeKeyframeName(token, renamed);
            }
        }),
        Match.when({ type: 'Url' }, (url) => {
            const mapped = url.value.startsWith('#') ? ids.get(url.value.slice(1)) : undefined;
            if (mapped !== undefined) {
                Object.assign(url, { value: `#${mapped}` });
            }
        }),
        Match.when({ type: 'IdSelector' }, (selector) => {
            const mapped = ids.get(ident.decode(selector.name));
            if (mapped !== undefined) {
                Object.assign(selector, { name: ident.encode(mapped) });
            }
        }),
        Match.when({ type: 'Declaration' }, (declaration) => {
            if (names.size > 0) {
                rewriteAnimation(declaration, names);
            }
        }),
        Match.when({ type: 'Rule' }, (rule) => {
            const selectors = rule.prelude.type === 'SelectorList' && context.rule === null && (context.atrule === null || !isKeyframes(context.atrule)) ? Iterator.from(rule.prelude.children).filter(isSelector) : [];
            for (const selector of selectors) {
                scopeSelector(selector, symbol);
            }
        }),
        Match.orElse(() => undefined),
    );
};

const rewriteCssAst = (sheet: CssNode, symbol: string, ids: ReadonlyMap<string, string>, names: ReadonlyMap<string, string>): string => {
    walk(sheet, {
        leave(this: WalkContext, node: CssNode) {
            rewriteCssNode(this, node, symbol, ids, names);
        },
    });
    return generate(sheet);
};

const rewriteElementTree = (element: Xml.Element, symbol: string, ids: ReadonlyMap<string, string>, names: ReadonlyMap<string, string>, styleAsts: ReadonlyMap<Xml.Element, CssNode>): Xml.Element => {
    const attributes = Record.map(element.attributes, (value, key) => (key === 'style' ? rewriteCssAst(parse(value, { context: 'declarationList' }), symbol, ids, names) : (rewriteAttributeValue(key, value, ids) ?? value)));
    const sheet = styleAsts.get(element);
    if (sheet !== undefined) {
        return { ...element, attributes, children: [rewriteCssAst(sheet, symbol, ids, names)] };
    }
    return { ...element, attributes, children: element.children.map((child) => (isXmlElement(child) ? rewriteElementTree(child, symbol, ids, names, styleAsts) : child)) };
};

const partitionRoot = (node: Xml.Element, symbolId: string, viewBox: Box, internalPrefix: string) => {
    const rootId = node.attributes['id'];
    const elements = node.children.filter(isXmlElement).flatMap(descendants);
    const idMap = new Map<string, string>([...Array.filterMap(elements, ({ attributes: { id } }) => (id !== undefined && id.length > 0 ? Result.succeed([id, `${internalPrefix}${id}`] as const) : Result.failVoid)), ...(rootId !== undefined && rootId.length > 0 ? [[rootId, symbolId] as const] : [])]);
    const styleAsts = new Map<Xml.Element, CssNode>(
        Array.filterMap(elements, (element) => {
            if (element.name !== 'style') {
                return Result.failVoid;
            }
            const text = element.children.filter(Predicate.isString).join('');
            return text.length > 0 ? Result.succeed([element, parse(text, { context: 'stylesheet' })] as const) : Result.failVoid;
        }),
    );
    const keyframeNames = new Map<string, string>();
    for (const sheet of styleAsts.values()) {
        walk(sheet, {
            visit: 'Atrule',
            enter(rule) {
                const token = keyframeToken(rule);
                if (token === null) {
                    return;
                }
                const name = readKeyframeName(token);
                keyframeNames.getOrInsert(name, `${internalPrefix}${name}`);
            },
        });
    }
    const encodedSymbol = ident.encode(symbolId);
    const rewrittenChildren = node.children.map((child) => (isXmlElement(child) ? rewriteElementTree(child, encodedSymbol, idMap, keyframeNames, styleAsts) : child));
    const attributes = Record.filterMap(node.attributes, (value, key) => {
        if (!SYMBOL_ATTRIBUTES.has(key)) {
            return Result.failVoid;
        }
        return Result.succeed(key === 'style' ? rewriteCssAst(parse(value, { context: 'declarationList' }), encodedSymbol, idMap, keyframeNames) : (rewriteAttributeValue(key, value, idMap) ?? value));
    });
    const [hoisted, children] = Array.partition(rewrittenChildren, (child) => {
        if (isXmlElement(child) && child.name === 'defs') {
            return Result.succeed({ defs: child.children, namespaces: Record.toEntries(child.attributes).filter(([key]) => key.startsWith('xmlns:')) });
        }
        return isXmlElement(child) && DEFINITION_ELEMENTS.has(child.name) ? Result.succeed({ defs: [child], namespaces: [] }) : Result.fail(child);
    });
    const namespaces = [...Record.toEntries(node.attributes).filter(([key]) => key.startsWith('xmlns:')), ...hoisted.flatMap(({ namespaces: ns }) => ns)];
    const symbol: Xml.Element = {
        name: 'symbol',
        attributes: { id: symbolId, viewBox: viewBox.toViewBox(), ...attributes },
        children,
    };
    return { namespaces, defs: hoisted.flatMap(({ defs }) => defs), symbol };
};

const uniqueInternalPrefix = (index: number, symbolIds: readonly string[], salt = 0): string => {
    const candidate = salt === 0 ? `_s${index}_` : `_s${index}_${salt}_`;
    return symbolIds.some((id) => id.startsWith(candidate)) ? uniqueInternalPrefix(index, symbolIds, salt + 1) : candidate;
};

const extractSymbol = Effect.fnUntraced(function* ({ name, symbolId, master }: { readonly name: string; readonly symbolId: string; readonly master: Master }, index: number, symbolIds: readonly string[], optimizeFlag: boolean) {
    const internalPrefix = uniqueInternalPrefix(index, symbolIds);
    const source = optimizeFlag
        ? yield* Effect.try({
              try: () =>
                  optimize(master.source, {
                      multipass: true,
                      plugins: [{ name: 'preset-default', params: { overrides: { mergeStyles: false, inlineStyles: false, minifyStyles: false, cleanupIds: false, removeUnknownsAndDefaults: { defaultAttrs: false } } } }],
                  }).data,
              catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, name),
          })
        : master.source;
    const root = yield* Stream.make(source).pipe(
        Stream.pipeThroughChannel(Xml.decodeString({ namespaces: 'strict' })),
        Stream.pipeThroughChannel(Xml.elements([`{${SVG_NS}}svg`])),
        Stream.runCollect,
        Effect.mapBoth({ onSuccess: Array.head, onFailure: IconographyError.of({ _tag: 'Unreadable', detail: 'malformed svg' }, name) }),
        Effect.flatMap(Effect.fromOption(IconographyError.of({ _tag: 'Unreadable', detail: 'missing svg root element' }, name))),
    );
    const normalized = normalizeSvgElement(root);
    const partitioned = yield* Effect.try({
        try: () => partitionRoot(normalized, symbolId, master.viewBox, internalPrefix),
        catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid svg style' }, name),
    });
    return { ...partitioned, namespaces: partitioned.namespaces.map(([attr, uri]) => [name, attr, uri] as const) };
});

const assembleSprite = (defs: readonly (Xml.Element | string)[], symbols: readonly Xml.Element[], namespaces: ReadonlyMap<string, string>) => {
    const root: Xml.Element = {
        name: 'svg',
        attributes: {
            xmlns: SVG_NS,
            width: '0',
            height: '0',
            'aria-hidden': 'true',
            style: 'position:absolute;width:0;height:0;overflow:hidden',
            ...Record.fromEntries(namespaces),
        },
        children: [...(defs.length > 0 ? [{ name: 'defs', attributes: {}, children: [...defs] } satisfies Xml.Element] : []), ...symbols],
    };
    return Stream.fromIterable(Xml.toEvents(root)).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString, Effect.mapError(IconographyError.of({ _tag: 'Unreadable', detail: 'invalid sprite xml' }, 'sprite')));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sprite };
