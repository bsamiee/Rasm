import { isTokenIdent, tokenize } from '@csstools/css-tokenizer';
import type { AnyNode, AtRule, ChildNode, Container, Declaration, Root, Rule } from 'postcss';

// --- [TYPES] ---------------------------------------------------------------------------

type Styled = AtRule | Declaration | Rule;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isType =
    <T extends AnyNode['type']>(type: T) =>
    (node: AnyNode | undefined): node is Extract<AnyNode, { type: T }> =>
        node?.type === type;

const isAtRule = isType('atrule');
const isAt =
    (...names: readonly string[]) =>
    (node: AnyNode): node is AtRule =>
        isAtRule(node) && names.includes(node.name.toLowerCase());

const Nodes = {
    // --- [KINDS]

    isAt,
    isAtRule,
    isComment: isType('comment'),
    isDeclaration: isType('decl'),
    isRoot: isType('root'),
    isRule: isType('rule'),
    isConditional: isAt('container', 'media', 'starting-style', 'supports'),
    isKeyframes: (node: AnyNode): node is AtRule => isAtRule(node) && /^(?:-[a-z]+-)?keyframes$/iv.test(node.name),
    offset: ({ source }: AnyNode): number => source?.start?.offset ?? 0,
    unescape: (name: string): string => {
        const [token] = name.includes('\\') ? tokenize({ css: name }) : [];
        return isTokenIdent(token) ? token[4].value : name;
    },

    // --- [CONTENTS]

    descendants: ({ nodes = [] }: Container): readonly ChildNode[] => nodes.flatMap((child) => ('nodes' in child ? [child, ...Nodes.descendants(child)] : [child])),
    nestedDeclarations: (container: Container): readonly Declaration[] => Nodes.descendants(container).filter(Nodes.isDeclaration),
    declarations: ({ nodes = [] }: Container): readonly Declaration[] => nodes.filter(Nodes.isDeclaration),
    isFlat: ({ nodes = [] }: Container): boolean => nodes.every((child) => Nodes.isDeclaration(child) || Nodes.isComment(child)),

    // --- [ANCESTRY]

    ancestors: ({ parent }: Styled | Root): readonly (AtRule | Root | Rule)[] => (parent === undefined || parent.type === 'document' ? [] : [parent, ...Nodes.ancestors(parent)]),
    owner: ({ parent }: Styled): Rule | undefined => {
        const rule = Nodes.isRule(parent) ? parent : undefined;
        return Nodes.isAtRule(parent) ? Nodes.owner(parent) : rule;
    },
    guards: (node: Styled): readonly AtRule[] => Nodes.ancestors(node).filter(Nodes.isAtRule),
    isGuarded: (guards: readonly AtRule[], by: AtRule): boolean => guards.some((guard) => guard === by || (Nodes.isConditional(by) && guard.name.toLowerCase() === by.name.toLowerCase() && guard.params === by.params)),
    covers: (outer: Styled, inner: Styled): boolean => {
        const wide = Nodes.guards(outer);
        const narrow = Nodes.guards(inner);
        return wide.every((guard) => Nodes.isGuarded(narrow, guard)) && narrow.every((guard) => Nodes.isGuarded(wide, guard) || Nodes.isConditional(guard));
    },

    // --- [DECLARATIONS]

    property: ({ prop }: Declaration): string => {
        const name = Nodes.unescape(prop);
        return name.startsWith('--') ? name : name.toLowerCase();
    },
    isCustom: (decl: Declaration): boolean => Nodes.property(decl).startsWith('--'),
    winner: (declarations: readonly Declaration[], ...properties: readonly string[]): Declaration | undefined => {
        const candidates = properties.some((property) => property.startsWith('--')) ? properties : [...properties, 'all'];
        const matching = declarations.filter((decl) => candidates.includes(Nodes.property(decl)));
        return matching.findLast(({ important }) => important) ?? matching.at(-1);
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Nodes };
