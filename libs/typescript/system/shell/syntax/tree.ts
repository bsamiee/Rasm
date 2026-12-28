import { Array, Data, Function, Iterable, Match, Option } from 'effect';
import { BinTestOperator, type CmdSubst, createSourceIndex, type File, type Node, type ProcSubst, type Redirect, RedirOperator, type Stmt, UnTestOperator, walk, type Word, type WordPart } from 'sh-syntax';
import { Scope } from '#/evaluation/scope';

// --- [VALUES] --------------------------------------------------------------------------

const arithmetic: ReadonlySet<string | undefined> = new Set(['ArithmCmd', 'ArithmExp', 'BinaryArithm', 'CallArithm', 'CStyleLoop', 'FlagsArithm', 'LetClause', 'ParenArithm', 'UnaryArithm'] satisfies readonly Node['type'][]);
const declaring: ReadonlySet<string> = new Set(['export', 'local', 'readonly']);
const subscripts: ReadonlySet<string | null> = new Set(['index', 'offset', 'length', 'subscripts']);

// --- [TYPES] ---------------------------------------------------------------------------

type Link = { readonly node: Node; readonly parent: Node | null; readonly prop: string | null; readonly index: number | null };

class Tree extends Data.Class<{ readonly syntax: File; readonly sourceIndex: ReturnType<typeof createSourceIndex> }> {
    readonly #links = indexLinks(this.syntax);
    readonly #children = Function.memoize((links: ReadonlyMap<Node, Link>) => Map.groupBy(links.values(), ({ parent }) => parent));
    readonly #nodeTypes = Function.memoize((links: ReadonlyMap<Node, Link>) => Map.groupBy(links.keys(), ({ type }) => type));

    static index(source: string, syntax: File): Tree {
        return new Tree({ syntax, sourceIndex: createSourceIndex(source) });
    }

    // --- [SYNTAX]

    static isAsynchronous({ background, disown }: Stmt): boolean {
        return background || disown;
    }

    static literal({ parts: [part, ...others] }: Word): Option.Option<string> {
        return part?.type === 'Lit' && others.length === 0 ? Option.some(part.value) : Option.none();
    }

    static unquoted({ parts }: Word): readonly WordPart[] {
        return parts.flatMap((part) => (part.type === 'DblQuoted' ? part.parts : [part]));
    }

    // --- [STRUCTURE]

    nodes(): readonly Node[];
    nodes<T extends Node['type']>(...types: readonly [T, ...T[]]): readonly Extract<Node, { readonly type: T }>[];
    nodes(...types: readonly Node['type'][]): readonly Node[] {
        return types.length === 0 ? Array.fromIterable(this.#links.keys()) : types.flatMap((type) => this.#nodeTypes(this.#links).get(type) ?? []);
    }

    link(node: Node): Link | undefined {
        return this.#links.get(node);
    }

    parent(node: Node): Option.Option<Node> {
        return Option.fromNullishOr(this.link(node)?.parent);
    }

    path(node: Node): readonly Link[] {
        return Array.unfold(this.link(node), (link) => Option.map(Option.fromUndefinedOr(link), (local) => [local, local.parent === null ? undefined : this.link(local.parent)] as const)).reverse();
    }

    reach(node: Node): readonly Link[] {
        const visit = (link: Link): Iterable<Link> => Iterable.prepend(isSubstitution(link.node) ? [] : Iterable.flatMap(this.#childrenOf(link.node), visit), link);
        return Array.fromIterable(Iterable.flatMap(Array.fromNullishOr(this.link(node)), visit));
    }

    readonly reads = Function.memoize((node: Node): { readonly names: readonly string[]; readonly substitutions: readonly (CmdSubst | ProcSubst)[] } => {
        const nodes = this.reach(node);
        return { names: nodes.flatMap(readNames), substitutions: nodes.flatMap((link) => (isSubstitution(link.node) ? [link.node] : [])) };
    });

    siblings(stmt: Stmt): Option.Option<readonly Stmt[]> {
        return Option.map(
            Option.filter(Option.fromUndefinedOr(this.link(stmt)), ({ index }) => index !== null),
            (link) => this.#childrenOf(link.parent).flatMap(({ node, prop }) => (node.type === 'Stmt' && prop === link.prop ? [node] : [])),
        );
    }

    #childrenOf(node: Node | null): readonly Link[] {
        return this.#children(this.#links).get(node) ?? [];
    }

    // --- [WORDS]

    get heredocs(): readonly Redirect[] {
        return this.nodes('Redirect').filter(({ op }) => op === RedirOperator.Hdoc || op === RedirOperator.DashHdoc);
    }

    heredoc(word: Word): Option.Option<{ readonly redirect: Redirect; readonly expands: boolean; readonly strips: boolean }> {
        const redirect = this.link(word)?.parent;
        return redirect?.type === 'Redirect' && redirect.hdoc === word ? Option.some({ redirect, expands: redirect.word?.parts.every((part) => part.type === 'Lit' && !part.value.includes('\\')) ?? false, strips: redirect.op === RedirOperator.DashHdoc }) : Option.none();
    }

    role(word: Word): ReturnType<typeof roleIn> | 'Heredoc' | 'VerbatimHeredoc' {
        return Option.match(this.heredoc(word), { onSome: ({ expands }) => (expands ? 'Heredoc' : 'VerbatimHeredoc'), onNone: () => roleIn(this.link(word)) });
    }

    // --- [POSITIONS]

    readonly #ends = Function.memoize((node: Node): number => {
        const [inner, extendsPastBody] = this.#childrenOf(node).reduce<readonly [number, boolean]>(
            ([end, deferred], link) => {
                const visible = link.node.type === 'Comment' || link.prop === 'hdoc' ? node.start : this.#ends(link.node);
                return [Math.max(end, visible), deferred || (link.node.end === node.end && visible !== link.node.end)];
            },
            [node.start, false],
        );
        const own = extendsPastBody ? inner : node.end;
        const width = node.type === 'Stmt' && (node.coprocess || node.disown) ? 2 : 1;
        return node.type === 'Stmt' && node.semicolon.line > 0 ? Math.max(own, node.semicolon.offset + width) : own;
    });

    start(node: Node): number {
        return this.sourceIndex(node.start);
    }

    end(node: Node): number {
        const part = node.type === 'Word' ? (node.parts.at(-1) ?? node) : node;
        const parent = this.link(part)?.parent;
        const redirect = parent?.type === 'Word' ? this.link(parent)?.parent : undefined;
        return part.type === 'Lit' && redirect?.type === 'Redirect' && redirect.hdoc === parent ? this.start(part) + part.value.length : this.sourceIndex(part.end);
    }

    visibleEnd(node: Node): number {
        return this.sourceIndex(this.#ends(node));
    }

    bodyEnd(stmt: Stmt): number {
        return this.sourceIndex(stmt.redirs.reduce((end, redirection) => Math.max(end, this.#ends(redirection)), stmt.cmd === null ? stmt.start : Math.max(stmt.start, this.#ends(stmt.cmd))));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STRUCTURE]

const indexLinks = (syntax: File) => {
    const links = new Map<Node, Link>();
    walk(syntax, (node, parent, prop, index) => {
        links.set(node, { node, parent, prop, index });
    });
    return links;
};
const isSubstitution = (node: Node): node is CmdSubst | ProcSubst => node.type === 'CmdSubst' || node.type === 'ProcSubst';

// --- [REFERENCES]

const readNames = Match.type<Link>().pipe(
    Match.withReturnType<readonly string[]>(),
    Match.when({ node: { type: 'ParamExp' } }, ({ node }) => Array.fromNullishOr(node.param?.value)),
    Match.when({ node: { type: 'Assign', append: true } }, ({ node }) => Array.fromNullishOr(node.name?.value)),
    Match.when({ node: { type: 'Word' } }, ({ node, parent, prop }) => (arithmetic.has(parent?.type) || subscripts.has(prop) ? Tree.unquoted(node).flatMap((part) => (part.type === 'Lit' || part.type === 'SglQuoted' ? (part.value.match(/[A-Z_a-z]\w*/gv) ?? []) : [])) : [])),
    Match.orElse(() => []),
);

// --- [ROLES]

const isDeclaring = ([command]: readonly Word[]) => command !== undefined && Option.exists(Tree.literal(command), (name) => declaring.has(name));
const isAssigning = (node: Node) => node.type === 'Word' && node.parts[0]?.type === 'Lit' && Scope.assignment.test(node.parts[0].value);
const roleIn = Match.type<Pick<Link, 'node' | 'parent' | 'prop'> | undefined>().pipe(
    Match.withReturnType<'Argument' | 'Assignment' | 'Declared' | 'Evaluated' | 'Operand' | 'Pattern' | 'Redirect' | 'Regex'>(),
    Match.when({ parent: { type: 'Assign' }, prop: 'value' }, ({ parent }) => (parent.naked ? 'Declared' : 'Assignment')),
    Match.when({ parent: { type: 'CallExpr', args: isDeclaring }, node: isAssigning }, () => 'Assignment'),
    Match.whenOr({ parent: { type: 'ArrayElem' }, prop: 'value' }, { parent: { type: 'WordIter' }, prop: 'items' }, { parent: { type: 'CallExpr' } }, () => 'Argument'),
    Match.whenOr({ parent: { type: 'CaseItem' } }, { parent: { type: 'BinaryTest', op: Match.is(BinTestOperator.TsMatch, BinTestOperator.TsMatchShort, BinTestOperator.TsNoMatch) }, prop: 'y' }, () => 'Pattern'),
    Match.when({ parent: { type: 'BinaryTest', op: BinTestOperator.TsReMatch }, prop: 'y' }, () => 'Regex'),
    Match.whenOr(
        { parent: { type: 'BinaryTest', op: Match.is(BinTestOperator.TsEql, BinTestOperator.TsNeq, BinTestOperator.TsLeq, BinTestOperator.TsGeq, BinTestOperator.TsLss, BinTestOperator.TsGtr) } },
        { parent: { type: 'UnaryTest', op: Match.is(UnTestOperator.TsVarSet, UnTestOperator.TsRefVar) } },
        { parent: { type: 'Redirect', op: Match.is(RedirOperator.Hdoc, RedirOperator.DashHdoc) } },
        () => 'Evaluated',
    ),
    Match.whenOr({ parent: { type: 'Redirect', op: RedirOperator.WordHdoc } }, { parent: { type: Match.is('CaseClause', 'BinaryTest', 'UnaryTest', 'TestClause', 'ParenTest') } }, () => 'Operand'),
    Match.when({ parent: { type: 'Redirect' } }, () => 'Redirect'),
    Match.when(undefined, () => 'Argument'),
    Match.orElse(() => 'Evaluated'),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tree };
