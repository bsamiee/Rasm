import { isTokenIdent, tokenize } from '@csstools/css-tokenizer';
import { Array, Option } from 'effect';
import type { AnyNode, AtRule, ChildNode, Container, Declaration, Root, Rule } from 'postcss';

// --- [TYPES] ---------------------------------------------------------------------------

type Styled = AtRule | Declaration | Rule;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAt =
    (...names: readonly string[]) =>
    (node: AnyNode): node is AtRule =>
        node.type === 'atrule' && names.includes(node.name.toLowerCase());

const Nodes = {
    // --- [KINDS]

    isAt,
    isConditional: isAt('container', 'media', 'starting-style', 'supports'),
    isKeyframes: (node: AnyNode): node is AtRule => node.type === 'atrule' && /^(?:-[a-z]+-)?keyframes$/iv.test(node.name),
    offset: ({ source }: AnyNode): number => source?.start?.offset ?? 0,
    unescape: (name: string): string => {
        const [token] = name.includes('\\') ? tokenize({ css: name }) : [];
        return isTokenIdent(token) ? token[4].value : name;
    },

    // --- [CONTENTS]

    descendants: (container: Container): readonly ChildNode[] => (container.nodes ?? []).flatMap((child) => ('nodes' in child ? [child, ...Nodes.descendants(child)] : [child])),
    declarations: (container: Container): readonly Declaration[] => (container.nodes ?? []).filter((child) => child.type === 'decl'),
    isFlat: ({ nodes = [] }: Container): boolean => nodes.every(({ type }) => type === 'decl' || type === 'comment'),

    // --- [ANCESTRY]

    ancestors: (node: Styled): readonly (AtRule | Root | Rule)[] => Array.unfold(node.parent, (current) => Option.map(Option.fromNullishOr(current), (held) => [held, held.type === 'root' ? undefined : held.parent] as const)),
    owner: (node: Styled): Option.Option<Rule> => Array.findFirst(Nodes.ancestors(node), (ancestor) => ancestor.type === 'rule'),
    guards: (node: Styled): readonly AtRule[] => Nodes.ancestors(node).filter((ancestor) => ancestor.type === 'atrule'),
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
        const matching = properties.length === 0 ? declarations : declarations.filter((decl) => properties.includes(Nodes.property(decl)) || Nodes.property(decl) === 'all');
        return matching.findLast(({ important }) => important) ?? matching.at(-1);
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Nodes };
