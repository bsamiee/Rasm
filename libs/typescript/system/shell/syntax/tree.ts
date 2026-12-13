import { Array, Data, Equal, Function, Match, Number, Option, Struct } from 'effect';
import { BinTestOperator, createSourceIndex, type File, type Node, type Redirect, RedirOperator, type Stmt, walk, type Word, type WordPart } from 'sh-syntax';

// --- [TYPES] ---------------------------------------------------------------------------

type Link = { readonly node: Node; readonly parent: Node | null; readonly prop: string | null; readonly index: number | null };

// --- [MODELS] --------------------------------------------------------------------------

class Tree extends Data.Class<{
    readonly syntax: File;
    readonly located: (offset: number) => number;
    readonly links: ReadonlyMap<Node, Link>;
}> {
    // --- [STRUCTURE]

    readonly heredocs: readonly Redirect[] = this.nodes('Redirect').filter(({ hdoc }) => hdoc !== null);
    readonly #children = Map.groupBy(this.links.values(), ({ parent }) => parent);

    has(type: Node['type']): boolean {
        return this.links.keys().some((node) => node.type === type);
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

    siblings(stmt: Stmt): Option.Option<readonly Stmt[]> {
        return Option.fromUndefinedOr(this.links.get(stmt)).pipe(
            Option.filter(({ index }) => index !== null),
            Option.map((link) => (this.#children.get(link.parent) ?? []).flatMap(({ node, prop }) => (node.type === 'Stmt' && prop === link.prop ? [node] : []))),
        );
    }

    heredoc(word: Word): Option.Option<{ readonly redirect: Redirect; readonly expands: boolean; readonly strips: boolean }> {
        return this.parent(word).pipe(
            Option.filter((parent): parent is Redirect => parent.type === 'Redirect' && parent.hdoc === word),
            Option.map((redirect) => ({ redirect, expands: redirect.word?.parts.every((part) => part.type === 'Lit' && !part.value.includes('\\')) ?? false, strips: redirect.op === RedirOperator.DashHdoc })),
        );
    }

    role(word: Word) {
        const held = (node: Node) => node === word;
        return Option.match(this.heredoc(word), {
            onSome: ({ expands }) => (expands ? ('Heredoc' as const) : ('VerbatimHeredoc' as const)),
            onNone: () =>
                Match.value(this.links.get(word)?.parent).pipe(
                    Match.whenOr({ type: 'CaseItem' }, { type: 'BinaryTest', op: Match.is(BinTestOperator.TsMatch, BinTestOperator.TsMatchShort, BinTestOperator.TsNoMatch), y: held }, () => 'Pattern' as const),
                    Match.whenOr({ type: 'Redirect', op: Match.is(RedirOperator.Hdoc, RedirOperator.DashHdoc, RedirOperator.WordHdoc) }, { type: Match.is('CaseClause', 'BinaryTest', 'UnaryTest', 'TestClause', 'ParenTest') }, () => 'Operand' as const),
                    Match.when({ type: 'Redirect' }, () => 'Redirect' as const),
                    Match.when({ type: 'Assign', value: held }, () => 'Assignment' as const),
                    Match.orElse(() => 'Argument' as const),
                ),
        });
    }

    // --- [POSITIONS]

    readonly #ends = Function.memoize((node: Node): number => {
        const inner = (this.#children.get(node) ?? []).map((link) => ({ end: link.node.end, shown: link.node.type === 'Comment' || (node.type === 'Redirect' && link.node === node.hdoc) ? Number.ReducerMax.initialValue : this.#ends(link.node) }));
        const own = inner.some(({ end, shown }) => end === node.end && shown !== end) ? Number.ReducerMax.combineAll(inner.map(Struct.get('shown'))) : node.end;
        return node.type === 'Stmt' && node.semicolon.line > 0 ? Math.max(own, node.semicolon.offset + 1) : own;
    });

    start(node: Node): number {
        return this.located(node.start);
    }

    end(node: Node): number {
        return Match.value(node).pipe(
            Match.when({ type: 'Word', parts: Array.isArrayNonEmpty<WordPart> }, ({ parts }) => this.end(Array.lastNonEmpty(parts))),
            Match.when({ type: 'Lit' }, (literal) => (Option.exists(this.parent(literal), (parent) => parent.type === 'Word' && Option.isSome(this.heredoc(parent))) ? this.located(literal.start) + literal.value.length : this.located(literal.end))),
            Match.orElse(() => this.located(node.end)),
        );
    }

    visible(node: Node): number {
        return this.located(this.#ends(node));
    }

    body(stmt: Stmt): number {
        return this.located(stmt.redirs.reduce((end, redirection) => Math.max(end, this.#ends(redirection)), stmt.cmd === null ? stmt.start : Math.max(stmt.start, this.#ends(stmt.cmd))));
    }

    // --- [CONSTRUCTION]

    static index(source: string, syntax: File): Tree {
        const links = new Map<Node, Link>();
        walk(syntax, (node, parent, prop, index) => {
            links.set(Equal.byReferenceUnsafe(node), { node, parent, prop, index });
        });
        return Equal.byReferenceUnsafe(new Tree({ syntax, located: createSourceIndex(source), links }));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tree };
