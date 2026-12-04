import { Array, Equal, Match, Option, pipe } from 'effect';
import { BinTestOperator, createSourceIndex, type File, type Node, type Redirect, RedirOperator, type Stmt, walk, type Word } from 'sh-syntax';

// --- [MODELS] --------------------------------------------------------------------------

class Tree {
    readonly syntax: File;
    readonly located: (offset: number) => number;
    readonly links: ReadonlyMap<Node, { readonly node: Node; readonly parent: Node | null; readonly prop: string | null; readonly index: number | null }>;
    readonly ends: ReadonlyMap<Node, number>;
    readonly heredocs: readonly Redirect[];
    readonly #children: ReadonlyMap<Node | null, readonly { readonly node: Node; readonly parent: Node | null; readonly prop: string | null; readonly index: number | null }[]>;

    private constructor(at: {
        readonly syntax: File;
        readonly located: (offset: number) => number;
        readonly links: ReadonlyMap<Node, { readonly node: Node; readonly parent: Node | null; readonly prop: string | null; readonly index: number | null }>;
        readonly children: ReadonlyMap<Node | null, readonly { readonly node: Node; readonly parent: Node | null; readonly prop: string | null; readonly index: number | null }[]>;
        readonly ends: ReadonlyMap<Node, number>;
        readonly heredocs: readonly Redirect[];
    }) {
        this.syntax = at.syntax;
        this.located = at.located;
        this.links = at.links;
        this.#children = at.children;
        this.ends = at.ends;
        this.heredocs = at.heredocs;
    }

    // --- [STRUCTURE]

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

    path(node: Node): readonly { readonly node: Node; readonly parent: Node | null; readonly prop: string | null; readonly index: number | null }[] {
        const linkOf = (held: Node | null) => (held === null ? Option.none() : Option.fromUndefinedOr(this.links.get(held)));
        return Array.unfold(
            linkOf(node),
            Option.map((link) => [link, linkOf(link.parent)] as const),
        ).toReversed();
    }

    siblings(stmt: Stmt): Option.Option<readonly Stmt[]> {
        return pipe(
            Option.fromUndefinedOr(this.links.get(stmt)),
            Option.filter(({ index }) => index !== null),
            Option.map(({ parent, prop }) => (this.#children.get(parent) ?? []).flatMap(({ node, prop: held, index }) => (node.type === 'Stmt' && held === prop && index !== null ? [node] : []))),
        );
    }

    heredoc(word: Word): Option.Option<{ readonly redirect: Redirect; readonly expands: boolean; readonly strips: boolean }> {
        return pipe(
            Option.fromUndefinedOr(this.links.get(word)),
            Option.filter(({ prop }) => prop === 'hdoc'),
            Option.flatMap(({ parent }) => (parent?.type === 'Redirect' ? Option.some(parent) : Option.none())),
            Option.map((redirect) => ({ redirect, expands: redirect.word?.parts.every((part) => part.type === 'Lit' && !part.value.includes('\\')) ?? false, strips: redirect.op === RedirOperator.DashHdoc })),
        );
    }

    role(word: Word) {
        return Option.match(this.heredoc(word), {
            onSome: ({ expands }) => (expands ? ('Heredoc' as const) : ('VerbatimHeredoc' as const)),
            onNone: () => {
                const link = this.links.get(word);
                return Match.value({ parent: link?.parent ?? null, prop: link?.prop ?? null }).pipe(
                    Match.when({ parent: { type: 'Redirect', op: Match.is(RedirOperator.Hdoc, RedirOperator.DashHdoc, RedirOperator.WordHdoc) } }, () => 'Operand' as const),
                    Match.when({ parent: { type: 'Redirect' } }, () => 'Redirect' as const),
                    Match.when({ parent: { type: 'Assign' }, prop: 'value' }, () => 'Assignment' as const),
                    Match.when({ parent: { type: 'CaseItem' } }, () => 'Pattern' as const),
                    Match.when({ parent: { type: 'BinaryTest', op: Match.is(BinTestOperator.TsMatch, BinTestOperator.TsMatchShort, BinTestOperator.TsNoMatch) }, prop: 'y' }, () => 'Pattern' as const),
                    Match.when({ parent: { type: Match.is('CaseClause', 'BinaryTest', 'UnaryTest', 'TestClause', 'ParenTest') } }, () => 'Operand' as const),
                    Match.orElse(() => 'Argument' as const),
                );
            },
        });
    }

    // --- [POSITIONS]

    start(node: Node): number {
        return this.located(node.start);
    }

    end(node: Node): number {
        return Match.value(node).pipe(
            Match.when({ type: 'Lit' }, (literal) => (Option.exists(this.parent(literal), (parent) => parent.type === 'Word' && Option.isSome(this.heredoc(parent))) ? this.located(literal.start) + literal.value.length : this.located(literal.end))),
            Match.when({ type: 'Word' }, (word) => Option.match(Array.last(word.parts), { onNone: () => this.located(word.end), onSome: (part) => this.end(part) })),
            Match.orElse(() => this.located(node.end)),
        );
    }

    visible(node: Node): number {
        return this.located(this.ends.get(node) ?? node.end);
    }

    body(stmt: Stmt): number {
        return this.located(Math.max(stmt.start, ...[...Array.fromNullishOr(stmt.cmd), ...stmt.redirs].map((node) => this.ends.get(node) ?? node.end)));
    }

    // --- [CONSTRUCTION]

    static index(source: string, syntax: File): Tree {
        const visits: { readonly node: Node; readonly parent: Node | null; readonly prop: string | null; readonly index: number | null }[] = [];
        walk(syntax, (node, parent, prop, at) => {
            visits.push({ node: Equal.byReferenceUnsafe(node), parent, prop, index: at });
        });
        const children = Map.groupBy(visits, ({ parent }) => parent);
        const ends = visits.reduceRight((held, { node }) => {
            const inner = children.get(node) ?? [];
            const shown = inner.flatMap((child) => (child.prop === 'hdoc' || child.node.type === 'Comment' ? [] : Array.fromNullishOr(held.get(child.node))));
            const extended = inner.some((child) => child.node.end === node.end && (child.prop === 'hdoc' || child.node.type === 'Comment' || (held.get(child.node) ?? child.node.end) !== child.node.end));
            const own = extended ? Math.max(-1, ...shown) : node.end;
            return held.set(node, node.type === 'Stmt' && node.semicolon.line > 0 ? Math.max(own, node.semicolon.offset + 1) : own);
        }, new Map<Node, number>());
        const heredocs = visits.flatMap(({ node }) => (node.type === 'Redirect' && node.hdoc !== null ? [node] : []));
        return Equal.byReferenceUnsafe(new Tree({ syntax, located: createSourceIndex(source), links: new Map(visits.map((link) => [link.node, link])), children, ends, heredocs }));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tree };
