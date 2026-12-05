import { type CssNode, generate, ident, parse, walk } from 'css-tree';
import { Array, Effect, Option, Order, Record, Schema } from 'effect';
import { type CustomPlugin, optimize, type PluginConfig, type XastChild, type XastElement } from 'svgo';
import { IconographyError } from '#/error';
import { Master } from '#/source/master';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SVG_NS = 'http://www.w3.org/2000/svg';
const XML_ID = /^[A-Za-z_][A-Za-z0-9._-]*$/u;
const NAME_CHARS = /^[A-Za-z0-9._-]+$/u;
const URL_REF = /url\(\s*(?:(?<quote>['"])#(?<quoted>[^'"]+)\k<quote>|#(?<bare>[^)\s]+))\s*\)/gu;
const SMIL_REF = /(?<=^|[;\s])(?<id>[A-Za-z_][A-Za-z0-9._-]*)\.(?<event>begin|end)\b/gu;
const KEYFRAMES_RULE = /^(?:-[a-z]+-)?keyframes$/iu;
const ARIA_IDREFS = new Set(['aria-labelledby', 'aria-describedby']);
const SMIL_ATTRS = new Set(['begin', 'end']);
const DEFINITION_ELEMENTS = new Set(['clipPath', 'filter', 'hatch', 'linearGradient', 'marker', 'mask', 'meshGradient', 'pattern', 'radialGradient', 'solidColor']);
const SYMBOL_ATTRIBUTES = new Set([
    'class',
    'clip-path',
    'clip-rule',
    'color',
    'color-interpolation',
    'color-interpolation-filters',
    'color-rendering',
    'cursor',
    'direction',
    'dominant-baseline',
    'fill',
    'fill-opacity',
    'fill-rule',
    'filter',
    'font',
    'font-family',
    'font-size',
    'font-size-adjust',
    'font-stretch',
    'font-style',
    'font-variant',
    'font-weight',
    'image-rendering',
    'letter-spacing',
    'marker',
    'marker-end',
    'marker-mid',
    'marker-start',
    'mask',
    'opacity',
    'overflow',
    'paint-order',
    'pointer-events',
    'preserveAspectRatio',
    'shape-rendering',
    'stroke',
    'stroke-dasharray',
    'stroke-dashoffset',
    'stroke-linecap',
    'stroke-linejoin',
    'stroke-miterlimit',
    'stroke-opacity',
    'stroke-width',
    'style',
    'text-anchor',
    'text-rendering',
    'visibility',
    'word-spacing',
    'writing-mode',
    'xml:lang',
    'xml:space',
]);
const SPRITE_SHELL = '<svg xmlns="http://www.w3.org/2000/svg"/>';
const PRESET_DEFAULT: PluginConfig = {
    name: 'preset-default',
    params: { overrides: { inlineStyles: false, cleanupIds: false, removeUnknownsAndDefaults: { defaultAttrs: false } } },
};

// --- [MODELS] --------------------------------------------------------------------------

const XmlId = Schema.String.check(Schema.isPattern(XML_ID));
const SymbolName = Schema.String.check(Schema.isPattern(NAME_CHARS));
const SymbolMeta = Schema.Struct({
    id: XmlId,
    viewBox: Master.fields.viewBox,
});
const SpriteFields = Schema.Struct({
    svg: Schema.NonEmptyString,
    prefix: Schema.Union([Schema.Literal(''), XmlId]),
    symbols: Schema.Record(SymbolName, SymbolMeta).check(Schema.isMinProperties(1)),
}).check(
    Schema.makeFilter(({ prefix, symbols }) => Record.toEntries(symbols).every(([name, { id }]) => id === `${prefix}${name}`), {
        expected: 'symbol ids matching prefix + name',
    }),
);

class Sprite extends Schema.Class<Sprite, { readonly brand: unique symbol }>('Sprite')(SpriteFields) {
    // --- [CONSTRUCTORS]

    static readonly build = Effect.fn('Sprite.build')(function* (masters: Readonly<Record<string, Master>>, options?: { readonly prefix?: string; readonly optimize?: boolean }) {
        const prefix = options?.prefix ?? '';
        if (prefix.length > 0 && !XML_ID.test(prefix)) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `invalid sprite prefix '${prefix}'` }, 'sprite')();
        }
        const entries = Array.sortWith(Record.toEntries(masters), ([name]) => name, Order.String);
        if (entries.length === 0) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'sprite requires at least one master' }, 'sprite')();
        }
        const validated = yield* Effect.forEach(entries, ([name, master]) => {
            if (!NAME_CHARS.test(name)) {
                return IconographyError.of({ _tag: 'Unsupported', detail: `invalid symbol name '${name}'` }, name)();
            }
            const symbolId = `${prefix}${name}`;
            if (!XML_ID.test(symbolId)) {
                return IconographyError.of({ _tag: 'Unsupported', detail: `invalid symbol id '${symbolId}'` }, name)();
            }
            return Effect.succeed({ name, symbolId, master });
        });
        const allSymbolIds = validated.map(({ symbolId }) => symbolId);
        const optimizeFlag = options?.optimize === true;
        const extracted = yield* Effect.forEach(validated, ({ name, symbolId, master }, index) => extractSymbol(master, symbolId, allocateInternalPrefix(index, allSymbolIds), optimizeFlag, name).pipe(Effect.map((result) => ({ name, symbolId, master, ...result }))));
        const namespaces = new Map<string, string>();
        for (const item of extracted) {
            for (const [attr, uri] of item.namespaces) {
                const existing = namespaces.get(attr);
                if (existing !== undefined && existing !== uri) {
                    return yield* IconographyError.of({ _tag: 'Unsupported', detail: `conflicting namespace '${attr}'` }, item.name)();
                }
                namespaces.set(attr, uri);
            }
        }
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
            symbols: Record.fromEntries(extracted.map(({ name, symbolId, master }) => [name, { id: symbolId, viewBox: master.viewBox }] as const)),
        });
    });

    // --- [OPERATIONS]

    id(name: string): Option.Option<string> {
        return Option.map(Record.get(this.symbols, name), ({ id }) => id);
    }

    href(name: string): Option.Option<string> {
        return Option.map(this.id(name), (symbolId) => `#${symbolId}`);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const allocateInternalPrefix = (index: number, symbolIds: readonly string[]) => {
    let candidate = `_s${index}_`;
    let salt = 0;
    while (symbolIds.some((symbolId) => symbolId.startsWith(candidate))) {
        salt += 1;
        candidate = `_s${index}_${salt}_`;
    }
    return candidate;
};

const stripSvgPrefix = (children: readonly XastChild[], nsPrefix: string) => {
    for (const child of children) {
        if (child.type === 'element') {
            const localXmlns = child.attributes['xmlns'];
            if (localXmlns === undefined || localXmlns === SVG_NS) {
                if (child.name.startsWith(nsPrefix)) {
                    Object.assign(child, { name: child.name.slice(nsPrefix.length) });
                }
                stripSvgPrefix(child.children, nsPrefix);
            }
        }
    }
};

const normalizeNamespaces = (svg: string) => {
    const plugin: CustomPlugin = {
        name: 'normalizeNamespaces',
        fn: () => ({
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
        }),
    };
    return optimize(svg, { plugins: [plugin] }).data;
};

const collectIds = (children: readonly XastChild[], internalPrefix: string, idMap: Map<string, string>) => {
    for (const child of children) {
        if (child.type === 'element') {
            const rawId = child.attributes['id'];
            if (rawId !== undefined && rawId.length > 0 && !idMap.has(rawId)) {
                idMap.set(rawId, `${internalPrefix}${rawId}`);
            }
            collectIds(child.children, internalPrefix, idMap);
        }
    }
};

const rewriteUrlRefs = (value: string, idMap: ReadonlyMap<string, string>) =>
    value.replaceAll(URL_REF, (match, _quote, quoted: string | undefined, bare: string | undefined) => {
        const target = quoted ?? bare;
        if (target === undefined) {
            return match;
        }
        const mapped = idMap.get(target);
        return mapped === undefined ? match : `url(#${mapped})`;
    });

const rewriteStyleCss = (css: string, symbolId: string, rootOriginalId: string | undefined, internalPrefix: string, idMap: ReadonlyMap<string, string>) => {
    const ast = parse(css);
    const encodedSymbolId = ident.encode(symbolId);
    const keyframes = new Map<string, string>();
    walk(ast, {
        visit: 'Atrule',
        enter: (node) => {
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
    let keyframesDepth = 0;
    walk(ast, {
        enter: (node: CssNode) => {
            if (node.type === 'Atrule' && KEYFRAMES_RULE.test(node.name)) {
                keyframesDepth += 1;
                return;
            }
            if (node.type === 'Url' && node.value.startsWith('#')) {
                const mapped = idMap.get(node.value.slice(1));
                if (mapped !== undefined) {
                    Object.assign(node, { value: `#${mapped}` });
                }
                return;
            }
            if (node.type === 'IdSelector') {
                const raw = ident.decode(node.name);
                if (raw === rootOriginalId) {
                    Object.assign(node, { name: encodedSymbolId });
                } else {
                    const mapped = idMap.get(raw);
                    if (mapped !== undefined) {
                        Object.assign(node, { name: ident.encode(mapped) });
                    }
                }
                return;
            }
            if (node.type === 'Declaration' && keyframes.size > 0 && (node.property.toLowerCase() === 'animation' || node.property.toLowerCase() === 'animation-name')) {
                walk(node.value, {
                    visit: 'Identifier',
                    enter: (token) => {
                        const renamed = keyframes.get(ident.decode(token.name));
                        if (renamed !== undefined) {
                            Object.assign(token, { name: ident.encode(renamed) });
                        }
                    },
                });
                return;
            }
            if (node.type === 'Selector' && keyframesDepth === 0) {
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
            }
        },
        leave: (node: CssNode) => {
            if (node.type === 'Atrule' && KEYFRAMES_RULE.test(node.name)) {
                keyframesDepth -= 1;
            }
        },
    });
    return generate(ast);
};

const rewriteElementAttributes = (attributes: Record<string, string>, idMap: ReadonlyMap<string, string>) => {
    for (const [key, value] of Record.toEntries(attributes)) {
        if (key === 'id') {
            const mapped = idMap.get(value);
            if (mapped !== undefined) {
                Object.assign(attributes, { id: mapped });
            }
        } else if (key === 'href' || key.endsWith(':href')) {
            const trimmed = value.trim();
            if (trimmed.startsWith('#')) {
                const mapped = idMap.get(trimmed.slice(1));
                if (mapped !== undefined) {
                    Object.assign(attributes, { [key]: `#${mapped}` });
                }
            }
        } else if (ARIA_IDREFS.has(key)) {
            const rewritten = value
                .split(/\s+/u)
                .map((token) => idMap.get(token) ?? token)
                .join(' ');
            Object.assign(attributes, { [key]: rewritten });
        } else if (SMIL_ATTRS.has(key)) {
            const rewritten = value.replaceAll(SMIL_REF, (match, id: string | undefined, event: string | undefined) => {
                const mapped = id === undefined ? undefined : idMap.get(id);
                return mapped === undefined || event === undefined ? match : `${mapped}.${event}`;
            });
            Object.assign(attributes, { [key]: rewritten });
        } else if (value.includes('url(')) {
            Object.assign(attributes, { [key]: rewriteUrlRefs(value, idMap) });
        }
    }
};

const rewriteTree = (children: readonly XastChild[], symbolId: string, rootOriginalId: string | undefined, internalPrefix: string, idMap: ReadonlyMap<string, string>) => {
    for (const child of children.filter((item): item is XastElement => item.type === 'element')) {
        rewriteElementAttributes(child.attributes, idMap);
        if (child.name === 'style') {
            for (const textNode of child.children) {
                if (textNode.type === 'text' || textNode.type === 'cdata') {
                    Object.assign(textNode, { value: rewriteStyleCss(textNode.value, symbolId, rootOriginalId, internalPrefix, idMap) });
                }
            }
        } else {
            rewriteTree(child.children, symbolId, rootOriginalId, internalPrefix, idMap);
        }
    }
};

const extractSymbol = (master: Master, symbolId: string, internalPrefix: string, optimizeFlag: boolean, subject: string) =>
    Effect.try({
        try: () => {
            const normalized = normalizeNamespaces(master.source);
            const prepared = optimizeFlag ? optimize(normalized, { multipass: true, plugins: [PRESET_DEFAULT] }).data : normalized;
            const state: {
                captured:
                    | {
                          readonly attributes: Record<string, string>;
                          readonly namespaces: readonly (readonly [string, string])[];
                          readonly defs: readonly XastChild[];
                          readonly children: XastChild[];
                      }
                    | undefined;
            } = { captured: undefined };
            const capture: CustomPlugin = {
                name: 'extractSymbol',
                fn: () => ({
                    element: {
                        exit: (node, parentNode) => {
                            if (parentNode.type !== 'root' || node.name !== 'svg') {
                                return;
                            }
                            const idMap = new Map<string, string>();
                            collectIds(node.children, internalPrefix, idMap);
                            const rootOriginalId = node.attributes['id'];
                            rewriteTree(node.children, symbolId, rootOriginalId, internalPrefix, idMap);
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
                                if (child.type === 'element' && child.name === 'defs') {
                                    for (const [key, value] of Record.toEntries(child.attributes)) {
                                        if (key.startsWith('xmlns:')) {
                                            namespaces.push([key, value]);
                                        }
                                    }
                                    defs.push(...child.children);
                                } else if (child.type === 'element' && DEFINITION_ELEMENTS.has(child.name)) {
                                    defs.push(child);
                                } else {
                                    children.push(child);
                                }
                            }
                            state.captured = { attributes, namespaces, defs, children };
                        },
                    },
                }),
            };
            optimize(prepared, { plugins: [capture] });
            if (state.captured === undefined) {
                throw new Error('missing svg root element');
            }
            return state.captured;
        },
        catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, subject),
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
