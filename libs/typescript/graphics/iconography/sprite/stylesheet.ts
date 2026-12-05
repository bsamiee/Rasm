import { type Atrule, type CssNode, type Declaration, find, generate, type Identifier, ident, keyword, lexer, parse, property, type Selector, type StringNode, walk, type WalkContext } from 'css-tree';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isKeyframes = ({ name }: Atrule) => keyword(name).basename === 'keyframes';

const isKeyframeToken = (node: CssNode | null): node is Identifier | StringNode => node !== null && (node.type === 'Identifier' || node.type === 'String');

const readKeyframeName = (node: Identifier | StringNode) => (node.type === 'Identifier' ? ident.decode(node.name) : node.value);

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
    for (const token of Iterator.from(value.children).filter(isKeyframeToken)) {
        const renamed = names.get(readKeyframeName(token));
        if (renamed !== undefined && (match.matched === null ? lexer.matchProperty(declaration.property, token) : match).isType(token, 'keyframes-name')) {
            writeKeyframeName(token, renamed);
        }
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

const rewriteStylesheets = (styles: readonly { readonly source: string; readonly context: 'stylesheet' | 'declarationList'; readonly replace: (source: string) => void }[], symbolId: string, prefix: string, ids: ReadonlyMap<string, string>) => {
    const parsed = styles.map(({ source, context, replace }) => ({ sheet: parse(source, { context }), replace }));
    const names = new Map<string, string>();
    for (const { sheet } of parsed.values().filter((entry) => entry.sheet.type === 'StyleSheet')) {
        walk(sheet, {
            visit: 'Atrule',
            enter(rule) {
                const token = isKeyframes(rule) && rule.prelude?.type === 'AtrulePrelude' ? rule.prelude.children.first : null;
                if (isKeyframeToken(token)) {
                    const name = readKeyframeName(token);
                    const renamed = `${prefix}${name}`;
                    names.set(name, renamed);
                    writeKeyframeName(token, renamed);
                }
            },
        });
    }
    const symbol = ident.encode(symbolId);
    for (const { sheet, replace } of parsed) {
        walk(sheet, {
            leave(this: WalkContext, node: CssNode) {
                if (node.type === 'Url' && node.value.startsWith('#')) {
                    const id = ids.get(node.value.slice(1));
                    if (id !== undefined) {
                        Object.assign(node, { value: `#${id}` });
                    }
                } else if (node.type === 'IdSelector') {
                    const id = ids.get(ident.decode(node.name));
                    if (id !== undefined) {
                        Object.assign(node, { name: ident.encode(id) });
                    }
                } else if (node.type === 'Declaration' && names.size > 0) {
                    rewriteAnimation(node, names);
                } else if (node.type === 'Rule' && node.prelude.type === 'SelectorList' && this.rule === null && (this.atrule === null || !isKeyframes(this.atrule))) {
                    for (const selector of Iterator.from(node.prelude.children).filter((child): child is Selector => child.type === 'Selector')) {
                        scopeSelector(selector, symbol);
                    }
                }
            },
        });
        replace(generate(sheet));
    }
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { rewriteStylesheets };
