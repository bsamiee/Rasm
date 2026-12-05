import { type CssNode, generate, ident, parse, walk } from 'css-tree';

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEYFRAMES_RULE = /^(?:-[a-z]+-)?keyframes$/iu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const rewriteStylesheet = (css: string, symbolId: string, rootOriginalId: string | undefined, internalPrefix: string, idMap: ReadonlyMap<string, string>) => {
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { rewriteStylesheet };
