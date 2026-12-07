import { Box } from '@rasm/vector/box';
import { type Atrule, type CssNode, type Declaration, find, generate, type Identifier, ident, keyword, lexer, parse, property, type Selector, type StringNode, walk, type WalkContext } from 'css-tree';
import { Array, Boolean, Effect, Function, Match, Option, Order, Predicate, Record, Result, Schema, Stream } from 'effect';
import { Xml } from 'effect/encoding';
import { _collections, type CustomPlugin, optimize, type PluginConfig } from 'svgo';
import { IconographyError } from '#/error';
import type { Master } from '#/master';
import { SpriteRef } from '#/sprite-ref';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SVG_NS = 'http://www.w3.org/2000/svg';
const URL_SPACE_REF = /url\(\s*(?<quote>['"])?\s*#(?<id>[^'"\s)]+)\s*\k<quote>?\s*\)/giu;
const DEFINITION_ELEMENTS = (_collections.elemsGroups['nonRendering'] ?? new Set<string>()).union(_collections.elemsGroups['paintServer'] ?? new Set<string>()).difference(new Set(['symbol']));
const SYMBOL_ATTRIBUTES = _collections.inheritableAttrs.union(new Set(['class', 'clip-path', 'filter', 'mask', 'opacity', 'overflow', 'preserveAspectRatio', 'style', 'xml:lang', 'xml:space'])).difference(new Set(['color-profile', 'glyph-orientation-horizontal', 'glyph-orientation-vertical', 'transform']));
const ARIA_ID_ATTRS = ['aria-labelledby', 'aria-describedby'] as const;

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
        const entries = yield* Effect.filterOrFail(Effect.succeed(Array.sortWith(Record.toEntries(masters), ([name]) => name, Order.String)), Array.isReadonlyArrayNonEmpty, IconographyError.of({ _tag: 'Unsupported', detail: 'sprite requires at least one master' }, 'sprite'));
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

    ref(name: string): Option.Option<SpriteRef> {
        return Option.map(Record.get(this.symbols, name), (box) => SpriteRef.of(this.prefix, name, box));
    }

    refs(): Record.ReadonlyRecord<string, SpriteRef> {
        return Record.map(this.symbols, (box, name) => SpriteRef.of(this.prefix, name, box));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const validateSymbolEntry = (name: string, master: Master, prefix: string) =>
    Option.match(decodeSymbolName(name), {
        onNone: IconographyError.of({ _tag: 'Unsupported', detail: `invalid symbol name '${name}'` }, name),
        onSome: () => {
            const symbolId = `${prefix}${name}`;
            return Option.match(decodeXmlId(symbolId), {
                onNone: IconographyError.of({ _tag: 'Unsupported', detail: `invalid symbol id '${symbolId}'` }, name),
                onSome: () => Effect.succeed({ name, symbolId, master } as const),
            });
        },
    });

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

const normalizeUrlRefsPlugin = (internalPrefix: string): CustomPlugin => ({
    name: 'normalizeSpriteRefs',
    fn: () => {
        const knownIds = new Set<string>();
        const ariaNodes: Xml.Element['attributes'][] = [];
        return {
            element: {
                enter: (node) => {
                    const { id } = node.attributes;
                    Boolean.match(id !== undefined && id.length > 0, {
                        onFalse: Function.constVoid,
                        onTrue: () => {
                            knownIds.add(id ?? '');
                        },
                    });
                    Record.toEntries(node.attributes).forEach(([key, value]) => {
                        Boolean.match(key !== 'style' && value.includes('url('), {
                            onFalse: Function.constVoid,
                            onTrue: () => {
                                const compacted = value.replaceAll(URL_SPACE_REF, (_match, _quote, target: string) => `url(#${target})`);
                                Object.assign(node.attributes, { [key]: compacted });
                            },
                        });
                    });
                    Boolean.match(
                        ARIA_ID_ATTRS.some((attr) => node.attributes[attr] !== undefined),
                        {
                            onFalse: Function.constVoid,
                            onTrue: () => {
                                ariaNodes.push(node.attributes);
                            },
                        },
                    );
                },
            },
            root: {
                exit: () => {
                    ariaNodes.forEach((attrs) => {
                        ARIA_ID_ATTRS.forEach((attr) => {
                            const value = attrs[attr];
                            Boolean.match(value !== undefined, {
                                onFalse: Function.constVoid,
                                onTrue: () => {
                                    const rewritten = (value ?? '').replaceAll(/\S+/gu, (token) => (knownIds.has(token) && !token.startsWith(internalPrefix) ? `${internalPrefix}${token}` : token));
                                    Object.assign(attrs, { [attr]: rewritten });
                                },
                            });
                        });
                    });
                },
            },
        };
    },
});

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
    Boolean.match(value.type === 'Value' && !custom && (basename === 'animation' || basename === 'animation-name'), {
        onFalse: Function.constVoid,
        onTrue: () => {
            const match = lexer.matchDeclaration(declaration);
            const hasVar = value.type === 'Value' && find(value, (node) => node.type === 'Function' && ident.decode(node.name).toLowerCase() === 'var') !== null;
            Boolean.match(match.matched !== null || hasVar, {
                onFalse: Function.constVoid,
                onTrue: () => {
                    const tokens = value.type === 'Value' ? Iterator.from(value.children).filter(isKeyframeToken).toArray() : [];
                    Array.filterMap(tokens, (token) => {
                        const renamed = names.get(readKeyframeName(token));
                        return renamed !== undefined && (match.matched === null ? lexer.matchProperty(declaration.property, token) : match).isType(token, 'keyframes-name') ? Result.succeed([token, renamed] as const) : Result.failVoid;
                    }).forEach(([token, renamed]) => {
                        writeKeyframeName(token, renamed);
                    });
                },
            });
        },
    });
};

const scopeSelector = ({ children }: Selector, symbol: string) => {
    const { first } = children;
    Boolean.match(first === null || (first.type === 'IdSelector' && first.name === symbol), {
        onTrue: Function.constVoid,
        onFalse: () => {
            const replacesRoot = first !== null && ((first.type === 'TypeSelector' && first.name.toLowerCase() === 'svg') || (first.type === 'PseudoClassSelector' && first.name.toLowerCase() === 'root'));
            Boolean.match(replacesRoot, {
                onTrue: () => {
                    children.shift();
                },
                onFalse: () => {
                    children.prependData({ type: 'Combinator', name: ' ' });
                },
            });
            children.prependData({ type: 'IdSelector', name: symbol });
        },
    });
};

const rewriteCssNode = (context: WalkContext, node: CssNode, symbol: string, prefixedRootId: Option.Option<string>, names: ReadonlyMap<string, string>) => {
    Match.value(node).pipe(
        Match.when({ type: 'Atrule' }, (atrule) => {
            Option.fromNullishOr(keyframeToken(atrule)).pipe(
                Option.flatMap((token) => Option.fromUndefinedOr(names.get(readKeyframeName(token))).pipe(Option.map((renamed) => [token, renamed] as const))),
                Option.match({
                    onNone: Function.constVoid,
                    onSome: ([token, renamed]) => writeKeyframeName(token, renamed),
                }),
            );
        }),
        Match.when({ type: 'IdSelector' }, (selector) => {
            Option.match(prefixedRootId, {
                onNone: Function.constVoid,
                onSome: (rootId) =>
                    Boolean.match(ident.decode(selector.name) === rootId, {
                        onFalse: Function.constVoid,
                        onTrue: () => {
                            Object.assign(selector, { name: symbol });
                        },
                    }),
            });
        }),
        Match.when({ type: 'Declaration' }, (declaration) => {
            Boolean.match(names.size > 0, {
                onFalse: Function.constVoid,
                onTrue: () => rewriteAnimation(declaration, names),
            });
        }),
        Match.when({ type: 'Rule' }, (rule) => {
            const selectors = rule.prelude.type === 'SelectorList' && context.rule === null && (context.atrule === null || !isKeyframes(context.atrule)) ? Iterator.from(rule.prelude.children).filter(isSelector).toArray() : [];
            selectors.forEach((selector) => {
                scopeSelector(selector, symbol);
            });
        }),
        Match.orElse(() => undefined),
    );
};

const rewriteCssAst = (sheet: CssNode, symbol: string, prefixedRootId: Option.Option<string>, names: ReadonlyMap<string, string>): string => {
    walk(sheet, {
        leave(this: WalkContext, node: CssNode) {
            rewriteCssNode(this, node, symbol, prefixedRootId, names);
        },
    });
    return generate(sheet);
};

const rewriteElementTree = (element: Xml.Element, symbol: string, prefixedRootId: Option.Option<string>, names: ReadonlyMap<string, string>, styleAsts: ReadonlyMap<Xml.Element, CssNode>): Xml.Element => {
    const attributes = Record.map(element.attributes, (value, key) => (key === 'style' ? rewriteCssAst(parse(value, { context: 'declarationList' }), symbol, prefixedRootId, names) : value));
    return Option.match(Option.fromUndefinedOr(styleAsts.get(element)), {
        onSome: (sheet) => ({ ...element, attributes, children: [rewriteCssAst(sheet, symbol, prefixedRootId, names)] }),
        onNone: () => ({ ...element, attributes, children: element.children.map((child) => (isXmlElement(child) ? rewriteElementTree(child, symbol, prefixedRootId, names, styleAsts) : child)) }),
    });
};

const partitionRoot = (node: Xml.Element, symbolId: string, viewBox: Box, internalPrefix: string) => {
    const prefixedRootId = Option.filter(Option.fromUndefinedOr(node.attributes['id']), (id) => id.length > 0);
    const elements = node.children.filter(isXmlElement).flatMap(descendants);
    const styleAsts = new Map<Xml.Element, CssNode>(
        Array.filterMap(elements, (element) =>
            Boolean.match(element.name === 'style', {
                onFalse: () => Result.failVoid,
                onTrue: () => {
                    const text = element.children.filter(Predicate.isString).join('');
                    return text.length > 0 ? Result.succeed([element, parse(text, { context: 'stylesheet' })] as const) : Result.failVoid;
                },
            }),
        ),
    );
    const keyframeNames = new Map<string, string>();
    [...styleAsts.values()].forEach((sheet) => {
        walk(sheet, {
            visit: 'Atrule',
            enter(rule) {
                Option.match(Option.fromNullishOr(keyframeToken(rule)), {
                    onNone: Function.constVoid,
                    onSome: (token) => {
                        const name = readKeyframeName(token);
                        keyframeNames.getOrInsert(name, `${internalPrefix}${name}`);
                    },
                });
            },
        });
    });
    const encodedSymbol = ident.encode(symbolId);
    const rewrittenChildren = node.children.map((child) => (isXmlElement(child) ? rewriteElementTree(child, encodedSymbol, prefixedRootId, keyframeNames, styleAsts) : child));
    const attributes = Record.filterMap(node.attributes, (value, key) =>
        Boolean.match(SYMBOL_ATTRIBUTES.has(key), {
            onFalse: () => Result.failVoid,
            onTrue: () => Result.succeed(key === 'style' ? rewriteCssAst(parse(value, { context: 'declarationList' }), encodedSymbol, prefixedRootId, keyframeNames) : value),
        }),
    );
    const [hoisted, children] = Array.partition(rewrittenChildren, (child) =>
        Boolean.match(isXmlElement(child) && child.name === 'defs', {
            onTrue: () => {
                const defsElement = isXmlElement(child) ? child : node;
                return Result.succeed({ defs: defsElement.children, namespaces: Record.toEntries(defsElement.attributes).filter(([key]) => key.startsWith('xmlns:')) });
            },
            onFalse: () => (isXmlElement(child) && DEFINITION_ELEMENTS.has(child.name) ? Result.succeed({ defs: [child], namespaces: [] }) : Result.fail(child)),
        }),
    );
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

const extractSymbol = Effect.fnUntraced(function* ({ name, symbolId, master }: Effect.Success<ReturnType<typeof validateSymbolEntry>>, index: number, symbolIds: readonly string[], optimizeFlag: boolean) {
    const internalPrefix = uniqueInternalPrefix(index, symbolIds);
    const presetPlugin: PluginConfig = { name: 'preset-default', params: { overrides: { mergeStyles: false, inlineStyles: false, minifyStyles: false, cleanupIds: false, removeUnknownsAndDefaults: { defaultAttrs: false } } } };
    const prefixPlugin: PluginConfig = { name: 'prefixIds', params: { prefix: internalPrefix, delim: '', prefixIds: true, prefixClassNames: false } };
    const plugins: PluginConfig[] = [...(optimizeFlag ? [presetPlugin] : []), normalizeUrlRefsPlugin(internalPrefix), prefixPlugin];
    const source = yield* Effect.try({
        try: () => optimize(master.source, { multipass: optimizeFlag, plugins }).data,
        catch: IconographyError.of({ _tag: 'Render', tool: 'svgo' }, name),
    });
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
