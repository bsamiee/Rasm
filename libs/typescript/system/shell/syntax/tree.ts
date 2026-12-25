import { Array, Data, Function, Match, Number, Option, Struct } from 'effect';
import { BinTestOperator, createSourceIndex, type File, type Node, type Redirect, RedirOperator, type Stmt, walk, type Word, type WordPart } from 'sh-syntax';

// --- [TYPES] ---------------------------------------------------------------------------

type Link = { readonly node: Node; readonly parent: Node | null; readonly prop: string | null; readonly index: number | null; readonly children: Link[] };

class Tree extends Data.Class<{ readonly syntax: File; readonly sourceIndex: (offset: number) => number; readonly links: ReadonlyMap<Node, Link> }> {
    static index(source: string, syntax: File): Tree {
        const links = new Map<Node, Link>();
        walk(syntax, (node, parent, prop, index) => {
            const link = { node, parent, prop, index, children: [] };
            links.set(node, link);
            if (parent !== null) links.get(parent)?.children.push(link);
        });
        return new Tree({ syntax, sourceIndex: createSourceIndex(source), links });
    }

    static isAsynchronous({ background, disown }: Stmt): boolean {
        return background || disown;
    }

    // --- [STRUCTURE]

    get heredocs(): readonly Redirect[] {
        return this.nodes('Redirect').filter(({ hdoc }) => hdoc !== null);
    }

    nodes<T extends Node['type']>(type: T): readonly Extract<Node, { readonly type: T }>[] {
        return this.links
            .keys()
            .filter((node): node is Extract<Node, { readonly type: T }> => node.type === type)
            .toArray();
    }

    parent(node: Node): Option.Option<Node> {
        return Option.fromNullishOr(this.links.get(node)?.parent);
    }

    path(node: Node): readonly Link[] {
        return Array.unfold(this.links.get(node), (held) => Option.map(Option.fromUndefinedOr(held), (link) => [link, link.parent === null ? undefined : this.links.get(link.parent)] as const)).toReversed();
    }

    reach(node: Node): readonly Link[] {
        const link = this.links.get(node);
        return link === undefined ? [] : reach(link);
    }

    siblings(stmt: Stmt): Option.Option<readonly Stmt[]> {
        return Option.fromUndefinedOr(this.links.get(stmt)).pipe(
            Option.filter(({ index }) => index !== null),
            Option.map(({ parent, prop: held }) => this.#childrenOf(parent).flatMap(({ node, prop }) => (node.type === 'Stmt' && prop === held ? [node] : []))),
        );
    }

    #childrenOf(node: Node | null): readonly Link[] {
        return node === null ? [] : (this.links.get(node)?.children ?? []);
    }

    heredoc(word: Word): Option.Option<{ readonly redirect: Redirect; readonly expands: boolean; readonly strips: boolean }> {
        const redirect = this.links.get(word)?.parent;
        return redirect?.type === 'Redirect' && redirect.hdoc === word ? Option.some({ redirect, expands: redirect.word?.parts.every((part) => part.type === 'Lit' && !part.value.includes('\\')) ?? false, strips: redirect.op === RedirOperator.DashHdoc }) : Option.none();
    }

    role(word: Word): ReturnType<typeof roleIn> | 'Heredoc' | 'VerbatimHeredoc' {
        return Option.match(this.heredoc(word), { onSome: ({ expands }) => (expands ? 'Heredoc' : 'VerbatimHeredoc'), onNone: () => roleIn(this.links.get(word)) });
    }

    // --- [POSITIONS]

    readonly #ends = Function.memoize((node: Node): number => {
        const inner = this.#childrenOf(node).map((link) => ({ end: link.node.end, shown: link.node.type === 'Comment' || (node.type === 'Redirect' && link.node === node.hdoc) ? Number.ReducerMax.initialValue : this.#ends(link.node) }));
        const own = inner.some(({ end, shown }) => end === node.end && shown !== end) ? Number.ReducerMax.combineAll(inner.map(Struct.get('shown'))) : node.end;
        return node.type === 'Stmt' && node.semicolon.line > 0 ? Math.max(own, node.semicolon.offset + 1) : own;
    });

    start(node: Node): number {
        return this.sourceIndex(node.start);
    }

    end(node: Node): number {
        return Match.value(node).pipe(
            Match.when({ type: 'Word', parts: Array.isArrayNonEmpty<WordPart> }, ({ parts }) => this.end(Array.lastNonEmpty(parts))),
            Match.when({ type: 'Lit' }, (literal) => (Option.exists(this.parent(literal), (parent) => parent.type === 'Word' && Option.isSome(this.heredoc(parent))) ? this.sourceIndex(literal.start) + literal.value.length : this.sourceIndex(literal.end))),
            Match.orElse(() => this.sourceIndex(node.end)),
        );
    }

    visibleEnd(node: Node): number {
        return this.sourceIndex(this.#ends(node));
    }

    bodyEnd(stmt: Stmt): number {
        return this.sourceIndex(stmt.redirs.reduce((end, redirection) => Math.max(end, this.#ends(redirection)), stmt.cmd === null ? stmt.start : Math.max(stmt.start, this.#ends(stmt.cmd))));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const roleIn = Match.type<Pick<Link, 'parent' | 'prop'> | undefined>().pipe(
    Match.withReturnType<'Argument' | 'Assignment' | 'Operand' | 'Pattern' | 'Redirect'>(),
    Match.whenOr({ parent: { type: 'CaseItem' } }, { parent: { type: 'BinaryTest', op: Match.is(BinTestOperator.TsMatch, BinTestOperator.TsMatchShort, BinTestOperator.TsNoMatch) }, prop: 'y' }, () => 'Pattern'),
    Match.whenOr({ parent: { type: 'Redirect', op: Match.is(RedirOperator.Hdoc, RedirOperator.DashHdoc, RedirOperator.WordHdoc) } }, { parent: { type: Match.is('CaseClause', 'BinaryTest', 'UnaryTest', 'TestClause', 'ParenTest') } }, () => 'Operand'),
    Match.when({ parent: { type: 'Redirect' } }, () => 'Redirect'),
    Match.when({ parent: { type: 'Assign' } }, () => 'Assignment'),
    Match.orElse(() => 'Argument'),
);
const reach = (link: Link): readonly Link[] => (link.node.type === 'CmdSubst' || link.node.type === 'ProcSubst' ? [link] : [link, ...link.children.flatMap(reach)]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tree };
