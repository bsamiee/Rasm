import { type Atrule, type CssNode, type Declaration, find, generate, ident, keyword, lexer, parse, property, type Selector, walk, type WalkContext } from 'css-tree';

// --- [TYPES] ---------------------------------------------------------------------------

interface Style {
    readonly source: string;
    readonly context: 'stylesheet' | 'declarationList';
    readonly replace: (source: string) => void;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isKeyframes = ({ name }: Atrule) => keyword(name).basename === 'keyframes';

const renameKeyframes = (sheets: readonly CssNode[], prefix: string) => {
    const names = new Map<string, string>();
    for (const sheet of sheets) {
        walk(sheet, {
            visit: 'Atrule',
            enter(rule) {
                if (!isKeyframes(rule) || rule.prelude?.type !== 'AtrulePrelude') {
                    return;
                }
                const { first } = rule.prelude.children;
                if (first?.type === 'Identifier') {
                    const name = ident.decode(first.name);
                    const renamed = `${prefix}${name}`;
                    names.set(name, renamed);
                    Object.assign(first, { name: ident.encode(renamed) });
                } else if (first?.type === 'String') {
                    const renamed = `${prefix}${first.value}`;
                    names.set(first.value, renamed);
                    Object.assign(first, { value: renamed });
                }
            },
        });
    }
    return names;
};

const rewriteAnimation = (declaration: Declaration, names: ReadonlyMap<string, string>) => {
    const { basename, custom } = property(declaration.property);
    const { value } = declaration;
    if (names.size === 0 || value.type !== 'Value' || custom || (basename !== 'animation' && basename !== 'animation-name')) {
        return;
    }
    const match = lexer.matchDeclaration(declaration);
    const hasVariable = match.matched === null && find(value, (node) => node.type === 'Function' && ident.decode(node.name).toLowerCase() === 'var') !== null;
    for (const token of value.children.toArray().filter((node) => node.type === 'Identifier' || node.type === 'String')) {
        const renamed = names.get(token.type === 'Identifier' ? ident.decode(token.name) : token.value);
        if (renamed !== undefined && (hasVariable ? lexer.matchProperty(declaration.property, token) : match).isType(token, 'keyframes-name')) {
            Object.assign(token, token.type === 'Identifier' ? { name: ident.encode(renamed) } : { value: renamed });
        }
    }
};

const scopeSelector = ({ children }: Selector, symbol: string) => {
    const { first } = children;
    if (first === null || (first.type === 'IdSelector' && first.name === symbol)) {
        return;
    }
    const root = (first.type === 'TypeSelector' && first.name.toLowerCase() === 'svg') || (first.type === 'PseudoClassSelector' && first.name.toLowerCase() === 'root');
    if (root) {
        children.shift();
    } else {
        children.prependData({ type: 'Combinator', name: ' ' });
    }
    children.prependData({ type: 'IdSelector', name: symbol });
};

const rewriteStylesheets = (styles: readonly Style[], symbolId: string, prefix: string, ids: ReadonlyMap<string, string>) => {
    const parsed = styles.map(({ source, context, replace }) => ({ sheet: parse(source, { context }), replace }));
    const names = renameKeyframes(
        parsed.map(({ sheet }) => sheet),
        prefix,
    );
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
                } else if (node.type === 'Declaration') {
                    rewriteAnimation(node, names);
                } else if (node.type === 'Rule' && node.prelude.type === 'SelectorList' && this.rule === null && (this.atrule === null || !isKeyframes(this.atrule))) {
                    for (const selector of node.prelude.children) {
                        if (selector.type === 'Selector') {
                            scopeSelector(selector, symbol);
                        }
                    }
                }
            },
        });
        replace(generate(sheet));
    }
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { rewriteStylesheets };
