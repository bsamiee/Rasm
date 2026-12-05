import { type Atrule, type CssNode, generate, ident, parse as parseCss, type Selector, walk } from 'css-tree';
import { Array, Effect, Option, Order, Record, Schema } from 'effect';
import { _collections, type CustomPlugin, optimize, type PluginConfig, type XastChild, type XastElement } from 'svgo';
import { IconographyError } from '#/error';
import { Master } from '#/master';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SVG_NS = 'http://www.w3.org/2000/svg';
const KEYFRAMES_RULE = /^(?:-[a-z]+-)?keyframes$/iu;
const URL_REF = /url\(\s*(?:(?<quote>['"])#(?<quoted>[^'"]+)\k<quote>|#(?<bare>[^)\s]+))\s*\)/gu;
const SMIL_REF = /(?<=^|[;\s])(?<id>[A-Za-z_][A-Za-z0-9._-]*)\.(?<event>begin|end)\b/gu;
const ARIA_IDREFS = new Set(['aria-labelledby', 'aria-describedby']);
const SMIL_ATTRS = new Set(['begin', 'end']);
const DEFINITION_ELEMENTS = (_collections.elemsGroups['nonRendering'] ?? new Set<string>()).union(_collections.elemsGroups['paintServer'] ?? new Set<string>()).difference(new Set(['symbol']));
const SYMBOL_ATTRIBUTES = _collections.inheritableAttrs.union(new Set(['class', 'clip-path', 'filter', 'mask', 'opacity', 'overflow', 'preserveAspectRatio', 'style', 'xml:lang', 'xml:space'])).difference(new Set(['color-profile', 'glyph-orientation-horizontal', 'glyph-orientation-vertical', 'transform']));
const SPRITE_SHELL = '<svg xmlns="http://www.w3.org/2000/svg"/>';
const PRESET_DEFAULT: PluginConfig = {
    name: 'preset-default',
    params: { overrides: { inlineStyles: false, cleanupIds: false, removeUnknownsAndDefaults: { defaultAttrs: false } } },
};

// --- [MODELS] --------------------------------------------------------------------------

const XmlId = Schema.String.check(Schema.isPattern(/^[A-Za-z_][A-Za-z0-9._-]*$/u));
const SymbolName = Schema.String.check(Schema.isPattern(/^[A-Za-z0-9._-]+$/u));
const Prefix = Schema.Union([Schema.Literal(''), XmlId]);
const decodeXmlId = Schema.decodeUnknownOption(XmlId);
const decodeSymbolName = Schema.decodeUnknownOption(SymbolName);
const decodePrefix = Schema.decodeUnknownOption(Prefix);

class Sprite extends Schema.Class<Sprite, { readonly brand: unique symbol }>('Sprite')({
    svg: Schema.NonEmptyString,
    prefix: Prefix,
    symbols: Schema.Record(SymbolName, Master.fields.viewBox).check(Schema.isMinProperties(1)),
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
        const validated = yield* Effect.forEach(entries, ([name, master]) => {
            if (Option.isNone(decodeSymbolName(name))) {
                return IconographyError.of({ _tag: 'Unsupported', detail: `invalid symbol name '${name}'` }, name)();
            }
            const symbolId = `${prefix}${name}`;
            if (Option.isNone(decodeXmlId(symbolId))) {
                return IconographyError.of({ _tag: 'Unsupported', detail: `invalid symbol id '${symbolId}'` }, name)();
            }
            return Effect.succeed({ name, symbolId, master });
        });
        const allSymbolIds = validated.map(({ symbolId }) => symbolId);
        const optimizeFlag = options?.optimize === true;
        const extracted = yield* Effect.forEach(validated, (entry, index) => extractSymbol(entry, allocateInternalPrefix(index, allSymbolIds), optimizeFlag));
        const namespaces = yield* mergeNamespaces(extracted);
        const defsNodes = extracted.flatMap(({ defs }) => defs);
        const symbolNodes: readonly XastElement[] = extracted.map(({ symbolId, master, attributes, children }) => ({
            type: 'element',
            name: 'symbol',
            attributes: {
                id: symbolId,
                viewBox: `${master.viewBox.x} ${master.viewBox.y} ${master.viewBox.width} ${master.viewBox.height}`,
                ...attributes,
            },
            children,
        }));
        const svg = yield* assembleSprite(defsNodes, symbolNodes, namespaces);
        return Sprite.make({
            svg,
            prefix,
            symbols: Record.fromEntries(extracted.map(({ name, master }) => [name, master.viewBox] as const)),
        });
    });

    // --- [OPERATIONS]

    id(name: string): Option.Option<string> {
        return Option.as(Record.get(this.symbols, name), `${this.prefix}${name}`);
    }

    href(name: string): Option.Option<string> {
        return Option.map(this.id(name), (symbolId) => `#${symbolId}`);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STYLESHEET]

const collectKeyframes = (ast: CssNode, internalPrefix: string) => {
    const keyframes = new Map<string, string>();
    walk(ast, {
        visit: 'Atrule',
        enter: (node: Atrule) => {
            if (!KEYFRAMES_RULE.test(node.name) || node.prelude?.type !== 'AtrulePrelude') {
                return;
            }
            const { first } = node.prelude.children;
            if (first?.type === 'Identifier') {
                const rawName = ident.decode(first.name);
                const renamed = `${internalPrefix}${rawName}`;
                keyframes.set(rawName, renamed);
                Object.assign(first, { name: ident.encode(renamed) });
            }
        },
    });
    return keyframes;
};

const rewriteAnimationNames = (value: CssNode, keyframes: ReadonlyMap<string, string>) => {
    walk(value, {
        visit: 'Identifier',
        enter: (token) => {
            const renamed = keyframes.get(ident.decode(token.name));
            if (renamed !== undefined) {
                Object.assign(token, { name: ident.encode(renamed) });
            }
        },
    });
};

const scopeSelector = (node: Selector, encodedSymbolId: string) => {
    const { first } = node.children;
    if (first === null) {
        return;
    }
    const isRootTarget = (first.type === 'TypeSelector' && first.name.toLowerCase() === 'svg') || (first.type === 'PseudoClassSelector' && first.name.toLowerCase() === 'root');
    if (isRootTarget) {
        node.children.shift();
        node.children.prependData({ type: 'IdSelector', name: encodedSymbolId });
    } else if (first.type !== 'IdSelector' || first.name !== encodedSymbolId) {
        node.children.prependData({ type: 'Combinator', name: ' ' });
        node.children.prependData({ type: 'IdSelector', name: encodedSymbolId });
    }
};

const rewriteStylesheet = (css: string, symbolId: string, rootOriginalId: string | undefined, internalPrefix: string, idMap: ReadonlyMap<string, string>) => {
    const ast = parseCss(css);
    const encodedSymbolId = ident.encode(symbolId);
    const keyframes = collectKeyframes(ast, internalPrefix);
    walk(ast, function rewriteNode(node) {
        if (node.type === 'Url' && node.value.startsWith('#')) {
            const mapped = idMap.get(node.value.slice(1));
            if (mapped !== undefined) {
                Object.assign(node, { value: `#${mapped}` });
            }
            return;
        }
        if (node.type === 'IdSelector') {
            const raw = ident.decode(node.name);
            const renamed = raw === rootOriginalId ? encodedSymbolId : Option.getOrUndefined(Option.map(Option.fromUndefinedOr(idMap.get(raw)), ident.encode));
            if (renamed !== undefined) {
                Object.assign(node, { name: renamed });
            }
            return;
        }
        if (node.type === 'Declaration' && keyframes.size > 0 && (node.property.toLowerCase() === 'animation' || node.property.toLowerCase() === 'animation-name')) {
            rewriteAnimationNames(node.value, keyframes);
            return;
        }
        if (node.type === 'Selector' && (this.atrule === null || !KEYFRAMES_RULE.test(this.atrule.name))) {
            scopeSelector(node, encodedSymbolId);
        }
    });
    return generate(ast);
};

// --- [SYMBOL_EXTRACTION]

const isXastElement = (child: XastChild): child is XastElement => child.type === 'element';

const allocateInternalPrefix = (index: number, symbolIds: readonly string[]) => {
    let candidate = `_s${index}_`;
    let salt = 0;
    while (symbolIds.some((symbolId) => symbolId.startsWith(candidate))) {
        salt += 1;
        candidate = `_s${index}_${salt}_`;
    }
    return candidate;
};

const mergeNamespaces = Effect.fnUntraced(function* (extracted: readonly { readonly name: string; readonly namespaces: readonly (readonly [string, string])[] }[]) {
    const namespaces = new Map<string, string>();
    for (const { name, namespaces: entries } of extracted) {
        const conflict = entries.find(([attr, uri]) => {
            const existing = namespaces.get(attr);
            return existing !== undefined && existing !== uri;
        });
        if (conflict !== undefined) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `conflicting namespace '${conflict[0]}'` }, name)();
        }
        for (const [attr, uri] of entries) {
            namespaces.set(attr, uri);
        }
    }
    return namespaces;
});

const stripElementPrefix = (child: XastElement, nsPrefix: string) => {
    const localXmlns = child.attributes['xmlns'];
    if (localXmlns !== undefined && localXmlns !== SVG_NS) {
        return;
    }
    if (child.name.startsWith(nsPrefix)) {
        Object.assign(child, { name: child.name.slice(nsPrefix.length) });
    }
    stripSvgPrefix(child.children, nsPrefix);
};

const stripSvgPrefix = (children: readonly XastChild[], nsPrefix: string) => {
    for (const child of children.filter(isXastElement)) {
        stripElementPrefix(child, nsPrefix);
    }
};

const normalizeNamespacesPlugin: CustomPlugin = {
    name: 'normalizeNamespaces',
    fn: (_root, _params, info) =>
        info.multipassCount > 0
            ? null
            : {
                  element: {
                      exit: (node, parentNode) => {
                          if (parentNode.type !== 'root' || !node.name.endsWith(':svg')) {
                              return;
                          }
                          const prefix = node.name.slice(0, node.name.indexOf(':'));
                          const nsAttr = `xmlns:${prefix}`;
                          if (node.attributes[nsAttr] !== SVG_NS) {
                              return;
                          }
                          Object.assign(node, { name: 'svg' });
                          Reflect.deleteProperty(node.attributes, nsAttr);
                          Object.assign(node.attributes, { xmlns: SVG_NS });
                          stripSvgPrefix(node.children, `${prefix}:`);
                      },
                  },
              },
};

const collectIds = (children: readonly XastChild[], internalPrefix: string, idMap: Map<string, string>) => {
    for (const child of children.filter(isXastElement)) {
        const rawId = child.attributes['id'];
        if (rawId !== undefined && rawId.length > 0 && !idMap.has(rawId)) {
            idMap.set(rawId, `${internalPrefix}${rawId}`);
        }
        collectIds(child.children, internalPrefix, idMap);
    }
};

const rewriteUrlRefs = (value: string, idMap: ReadonlyMap<string, string>) =>
    value.replaceAll(URL_REF, (match, _quote, quoted: string | undefined, bare: string | undefined) => {
        const target = quoted ?? bare;
        const mapped = target === undefined ? undefined : idMap.get(target);
        return mapped === undefined ? match : `url(#${mapped})`;
    });

const rewriteAttributeValue = (key: string, value: string, idMap: ReadonlyMap<string, string>): string | undefined => {
    if (key === 'id') {
        return idMap.get(value);
    }
    if (key === 'href' || key.endsWith(':href')) {
        const trimmed = value.trim();
        const mapped = trimmed.startsWith('#') ? idMap.get(trimmed.slice(1)) : undefined;
        return mapped === undefined ? undefined : `#${mapped}`;
    }
    if (ARIA_IDREFS.has(key)) {
        return value
            .split(/\s+/u)
            .map((token) => idMap.get(token) ?? token)
            .join(' ');
    }
    if (SMIL_ATTRS.has(key)) {
        return value.replaceAll(SMIL_REF, (match, id: string | undefined, event: string | undefined) => {
            const mapped = id === undefined ? undefined : idMap.get(id);
            return mapped === undefined || event === undefined ? match : `${mapped}.${event}`;
        });
    }
    return value.includes('url(') ? rewriteUrlRefs(value, idMap) : undefined;
};

const rewriteElementAttributes = (attributes: Record<string, string>, idMap: ReadonlyMap<string, string>) => {
    for (const [key, value] of Record.toEntries(attributes)) {
        const rewritten = rewriteAttributeValue(key, value, idMap);
        if (rewritten !== undefined) {
            Object.assign(attributes, { [key]: rewritten });
        }
    }
};

const rewriteStyleChildren = (children: readonly XastChild[], symbolId: string, rootOriginalId: string | undefined, internalPrefix: string, idMap: ReadonlyMap<string, string>) => {
    for (const textNode of children) {
        if (textNode.type === 'text' || textNode.type === 'cdata') {
            Object.assign(textNode, { value: rewriteStylesheet(textNode.value, symbolId, rootOriginalId, internalPrefix, idMap) });
        }
    }
};

const rewriteTree = (children: readonly XastChild[], symbolId: string, rootOriginalId: string | undefined, internalPrefix: string, idMap: ReadonlyMap<string, string>) => {
    for (const child of children.filter(isXastElement)) {
        rewriteElementAttributes(child.attributes, idMap);
        if (child.name === 'style') {
            rewriteStyleChildren(child.children, symbolId, rootOriginalId, internalPrefix, idMap);
        } else {
            rewriteTree(child.children, symbolId, rootOriginalId, internalPrefix, idMap);
        }
    }
};

const partitionRoot = (node: XastElement, symbolId: string, internalPrefix: string) => {
    const idMap = new Map<string, string>();
    collectIds(node.children, internalPrefix, idMap);
    rewriteTree(node.children, symbolId, node.attributes['id'], internalPrefix, idMap);
    const attributes: Record<string, string> = {};
    const namespaces: [string, string][] = [];
    for (const [key, value] of Record.toEntries(node.attributes)) {
        if (key.startsWith('xmlns:')) {
            namespaces.push([key, value]);
        } else if (SYMBOL_ATTRIBUTES.has(key)) {
            attributes[key] = value.includes('url(') ? rewriteUrlRefs(value, idMap) : value;
        }
    }
    const defs: XastChild[] = [];
    const children: XastChild[] = [];
    for (const child of node.children) {
        if (isXastElement(child) && child.name === 'defs') {
            namespaces.push(...Record.toEntries(child.attributes).filter(([key]) => key.startsWith('xmlns:')));
            defs.push(...child.children);
        } else if (isXastElement(child) && DEFINITION_ELEMENTS.has(child.name)) {
            defs.push(child);
        } else {
            children.push(child);
        }
    }
    return { attributes, namespaces, defs, children } as const;
};

const extractSymbol = ({ name, symbolId, master }: { readonly name: string; readonly symbolId: string; readonly master: Master }, internalPrefix: string, optimizeFlag: boolean) =>
    Effect.try({
        try: () => {
            const state: { captured: ReturnType<typeof partitionRoot> | undefined } = { captured: undefined };
            const capture: CustomPlugin = {
                name: 'extractSymbol',
                fn: () => ({
                    element: {
                        exit: (node, parentNode) => {
                            if (parentNode.type === 'root' && node.name === 'svg') {
                                state.captured = partitionRoot(node, symbolId, internalPrefix);
                            }
                        },
                    },
                }),
            };
            if (optimizeFlag) {
                const prepared = optimize(master.source, { multipass: true, plugins: [normalizeNamespacesPlugin, PRESET_DEFAULT] }).data;
                optimize(prepared, { plugins: [capture] });
            } else {
                optimize(master.source, { plugins: [normalizeNamespacesPlugin, capture] });
            }
            if (state.captured === undefined) {
                throw new Error('missing svg root element');
            }
            return { name, symbolId, master, ...state.captured };
        },
        catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, name),
    });

const assembleSprite = (defs: readonly XastChild[], symbols: readonly XastElement[], namespaces: ReadonlyMap<string, string>) =>
    Effect.try({
        try: () => {
            const assemble: CustomPlugin = {
                name: 'assembleSprite',
                fn: () => ({
                    element: {
                        exit: (node, parentNode) => {
                            if (parentNode.type !== 'root' || node.name !== 'svg') {
                                return;
                            }
                            Object.assign(node.attributes, {
                                width: '0',
                                height: '0',
                                'aria-hidden': 'true',
                                style: 'position:absolute;width:0;height:0;overflow:hidden',
                                ...Object.fromEntries(namespaces),
                            });
                            if (defs.length > 0) {
                                node.children.push({ type: 'element', name: 'defs', attributes: {}, children: [...defs] });
                            }
                            node.children.push(...symbols);
                        },
                    },
                }),
            };
            return optimize(SPRITE_SHELL, { plugins: [assemble] }).data;
        },
        catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, 'sprite'),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sprite };
