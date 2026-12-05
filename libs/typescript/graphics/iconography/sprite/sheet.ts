import { Array, Effect, Option, Order, Record, Result, Schema } from 'effect';
import { _collections, type CustomPlugin, optimize, type XastChild, type XastElement } from 'svgo';
import { IconographyError } from '#/error';
import { Master } from '#/master';
import { rewriteStylesheets } from '#/sprite/stylesheet';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SVG_NS = 'http://www.w3.org/2000/svg';
const URL_REF = /url\(\s*(?:(?<quote>['"])#(?<quoted>[^'"]+)\k<quote>|#(?<bare>[^)\s]+))\s*\)/gu;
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
            return Option.isSome(decodeXmlId(symbolId)) ? Effect.succeed({ name, symbolId, master }) : IconographyError.of({ _tag: 'Unsupported', detail: `invalid symbol id '${symbolId}'` }, name)();
        });
        const symbolIds = validated.map(({ symbolId }) => symbolId);
        const optimizeFlag = options?.optimize === true;
        const extracted = yield* Effect.forEach(validated, (entry, index) => extractSymbol(entry, index, symbolIds, optimizeFlag));
        const namespaces = new Map<string, string>();
        for (const [name, attr, uri] of extracted.flatMap(({ namespaces: ns }) => ns)) {
            if (namespaces.getOrInsert(attr, uri) !== uri) {
                return yield* IconographyError.of({ _tag: 'Unsupported', detail: `conflicting namespace '${attr}'` }, name)();
            }
        }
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isXastElement = (child: XastChild): child is XastElement => child.type === 'element';

const descendants = (children: readonly XastChild[]): readonly XastElement[] => children.filter(isXastElement).flatMap((child) => [child, ...descendants(child.children)]);

const stripSvgPrefix = (children: readonly XastChild[], nsPrefix: string) => {
    for (const child of children.filter((node): node is XastElement => isXastElement(node) && (node.attributes['xmlns'] === undefined || node.attributes['xmlns'] === SVG_NS))) {
        if (child.name.startsWith(nsPrefix)) {
            child.name = child.name.slice(nsPrefix.length);
        }
        stripSvgPrefix(child.children, nsPrefix);
    }
};

const normalizeNamespacesPlugin: CustomPlugin = {
    name: 'normalizeNamespaces',
    fn: (root, _params, info) => {
        if (info.multipassCount > 0) {
            return;
        }
        const node = root.children.find(isXastElement);
        if (node === undefined || !node.name.endsWith(':svg')) {
            return;
        }
        const prefix = node.name.slice(0, -4);
        const nsAttr = `xmlns:${prefix}`;
        if (node.attributes[nsAttr] !== SVG_NS) {
            return;
        }
        node.name = 'svg';
        Reflect.deleteProperty(node.attributes, nsAttr);
        node.attributes['xmlns'] = SVG_NS;
        stripSvgPrefix(node.children, `${prefix}:`);
    },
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
    return key !== 'style' && value.includes('url(')
        ? value.replaceAll(URL_REF, (match, _quote, quoted: string | undefined, bare: string | undefined) => {
              const mapped = idMap.get(quoted ?? bare ?? '');
              return mapped === undefined ? match : `url(#${mapped})`;
          })
        : undefined;
};

const partitionRoot = (node: XastElement, symbolId: string, viewBox: Master['viewBox'], internalPrefix: string) => {
    const elements = descendants(node.children);
    const rootId = node.attributes['id'];
    const idMap = new Map(rootId !== undefined && rootId.length > 0 ? [[rootId, symbolId]] : []);
    for (const element of elements) {
        const { id } = element.attributes;
        if (id !== undefined && id.length > 0) {
            idMap.getOrInsert(id, `${internalPrefix}${id}`);
        }
    }
    for (const element of elements) {
        element.attributes = Record.map(element.attributes, (value, key) => rewriteAttributeValue(key, value, idMap) ?? value);
    }
    const inlineStyles = Array.filterMap([node, ...elements], (element) => {
        const { style } = element.attributes;
        return style === undefined
            ? Result.failVoid
            : Result.succeed({
                  source: style,
                  context: 'declarationList' as const,
                  replace: (value: string) => {
                      Object.assign(element.attributes, { style: value });
                  },
              });
    });
    const sheetStyles = Array.filterMap(elements, (element) => {
        if (element.name !== 'style') {
            return Result.failVoid;
        }
        const [chunks, other] = Array.partition(element.children, (child) => (child.type === 'text' || child.type === 'cdata' ? Result.succeed(child.value) : Result.fail(child)));
        return Array.isArrayNonEmpty(chunks)
            ? Result.succeed({
                  source: chunks.join(''),
                  context: 'stylesheet' as const,
                  replace: (value: string) => {
                      Object.assign(element, { children: [{ type: 'text', value }, ...other] satisfies XastChild[] });
                  },
              })
            : Result.failVoid;
    });
    rewriteStylesheets([...inlineStyles, ...sheetStyles], symbolId, internalPrefix, idMap);
    const attributes = Record.filterMap(node.attributes, (value, key) => (SYMBOL_ATTRIBUTES.has(key) ? Result.succeed(rewriteAttributeValue(key, value, idMap) ?? value) : Result.failVoid));
    const [hoisted, children] = Array.partition(node.children, (child) => {
        if (isXastElement(child) && child.name === 'defs') {
            return Result.succeed({ defs: child.children, namespaces: Record.toEntries(child.attributes).filter(([key]) => key.startsWith('xmlns:')) });
        }
        return isXastElement(child) && DEFINITION_ELEMENTS.has(child.name) ? Result.succeed({ defs: [child], namespaces: [] }) : Result.fail(child);
    });
    const namespaces = [...Record.toEntries(node.attributes).filter(([key]) => key.startsWith('xmlns:')), ...hoisted.flatMap(({ namespaces: ns }) => ns)];
    const symbol: XastElement = {
        type: 'element',
        name: 'symbol',
        attributes: { id: symbolId, viewBox: `${viewBox.x} ${viewBox.y} ${viewBox.width} ${viewBox.height}`, ...attributes },
        children,
    };
    return { namespaces, defs: hoisted.flatMap(({ defs }) => defs), symbol };
};

const extractSymbol = ({ name, symbolId, master }: { readonly name: string; readonly symbolId: string; readonly master: Master }, index: number, symbolIds: readonly string[], optimizeFlag: boolean) => {
    let internalPrefix = `_s${index}_`;
    let salt = 0;
    while (symbolIds.some((id) => id.startsWith(internalPrefix))) {
        salt += 1;
        internalPrefix = `_s${index}_${salt}_`;
    }
    return Effect.try({
        try: () => {
            const captured: ReturnType<typeof partitionRoot>[] = [];
            const capture: CustomPlugin = {
                name: 'extractSymbol',
                fn: (root) => {
                    const svg = root.children.find(isXastElement);
                    if (svg?.name === 'svg') {
                        captured.push(partitionRoot(svg, symbolId, master.viewBox, internalPrefix));
                    }
                },
            };
            const source = optimizeFlag
                ? optimize(master.source, {
                      multipass: true,
                      plugins: [
                          normalizeNamespacesPlugin,
                          {
                              name: 'preset-default',
                              params: { overrides: { mergeStyles: false, inlineStyles: false, minifyStyles: false, cleanupIds: false, removeUnknownsAndDefaults: { defaultAttrs: false } } },
                          },
                      ],
                  }).data
                : master.source;
            optimize(source, { plugins: optimizeFlag ? [capture] : [normalizeNamespacesPlugin, capture] });
            const [result] = captured;
            if (result === undefined) {
                throw new Error('missing svg root element');
            }
            return { ...result, namespaces: result.namespaces.map(([attr, uri]) => [name, attr, uri] as const) };
        },
        catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, name),
    });
};

const assembleSprite = (defs: readonly XastChild[], symbols: readonly XastElement[], namespaces: ReadonlyMap<string, string>) =>
    Effect.try({
        try: () =>
            optimize('<svg/>', {
                plugins: [
                    {
                        name: 'assembleSprite',
                        fn: (root) => {
                            Object.assign(root, {
                                children: [
                                    {
                                        type: 'element',
                                        name: 'svg',
                                        attributes: {
                                            xmlns: SVG_NS,
                                            width: '0',
                                            height: '0',
                                            'aria-hidden': 'true',
                                            style: 'position:absolute;width:0;height:0;overflow:hidden',
                                            ...Object.fromEntries(namespaces),
                                        },
                                        children: [...(defs.length > 0 ? [{ type: 'element', name: 'defs', attributes: {}, children: [...defs] } satisfies XastElement] : []), ...symbols],
                                    } satisfies XastElement,
                                ],
                            });
                        },
                    },
                ],
            }).data,
        catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, 'sprite'),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sprite };
