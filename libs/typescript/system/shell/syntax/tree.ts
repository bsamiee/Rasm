import { Array, Data, Function, Match, Number, Option, Struct } from 'effect';
import { BinTestOperator, type CmdSubst, createSourceIndex, type File, type Node, type ProcSubst, type Redirect, RedirOperator, type Stmt, UnTestOperator, walk, type Word, type WordPart } from 'sh-syntax';
import { Scope } from '#/evaluation/scope';

// --- [VALUES] --------------------------------------------------------------------------

const arithmetic: ReadonlySet<string | undefined> = new Set(['ArithmCmd', 'ArithmExp', 'BinaryArithm', 'CallArithm', 'CStyleLoop', 'FlagsArithm', 'LetClause', 'ParenArithm', 'UnaryArithm'] satisfies readonly Node['type'][]);
const declaring: ReadonlySet<string> = new Set(['export', 'local', 'readonly']);
const subscripts: ReadonlySet<string | null> = new Set(['index', 'offset', 'length', 'subscripts']);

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

    static literal({ parts: [part, ...others] }: Word): Option.Option<string> {
        return part?.type === 'Lit' && others.length === 0 ? Option.some(part.value) : Option.none();
    }

    static unquoted({ parts }: Word): readonly WordPart[] {
        return parts.flatMap((part) => (part.type === 'DblQuoted' ? part.parts : [part]));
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
        return Array.unfold(this.links.get(node), (link) => (link === undefined ? Option.none() : Option.some([link, link.parent === null ? undefined : this.links.get(link.parent)] as const))).toReversed();
    }

    reach(node: Node): readonly Link[] {
        return Array.fromNullishOr(this.links.get(node)).flatMap(reach);
    }

    readonly reads = Function.memoize((node: Node): { readonly names: readonly string[]; readonly substitutions: readonly (CmdSubst | ProcSubst)[] } => {
        const nodes = this.reach(node);
        const names = nodes.flatMap((link) => {
            const isArithmetic = link.node.type === 'Word' && (arithmetic.has(link.parent?.type) || subscripts.has(link.prop));
            const arithmeticNames = isArithmetic ? Tree.unquoted(link.node).flatMap((part) => (part.type === 'Lit' || part.type === 'SglQuoted' ? (part.value.match(/[A-Z_a-z]\w*/gv) ?? []) : [])) : [];
            const appended = link.node.type === 'Assign' && link.node.append ? Array.fromNullishOr(link.node.name?.value) : arithmeticNames;
            return link.node.type === 'ParamExp' ? Array.fromNullishOr(link.node.param?.value) : appended;
        });
        return { names, substitutions: nodes.flatMap((link) => (isSubstitution(link.node) ? [link.node] : [])) };
    });

    siblings(stmt: Stmt): Option.Option<readonly Stmt[]> {
        return Option.map(
            Option.filter(Option.fromUndefinedOr(this.links.get(stmt)), ({ index }) => index !== null),
            (link) => this.#childrenOf(link.parent).flatMap(({ node, prop }) => (node.type === 'Stmt' && prop === link.prop ? [node] : [])),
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
        const inner = this.#childrenOf(node).map((link) => ({ end: link.node.end, visibleEnd: link.node.type === 'Comment' || (node.type === 'Redirect' && link.node === node.hdoc) ? Number.ReducerMax.initialValue : this.#ends(link.node) }));
        const own = inner.some(({ end, visibleEnd }) => end === node.end && visibleEnd !== end) ? Number.ReducerMax.combineAll(inner.map(Struct.get('visibleEnd'))) : node.end;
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

const isSubstitution = (node: Node): node is CmdSubst | ProcSubst => node.type === 'CmdSubst' || node.type === 'ProcSubst';
const isDeclaring = ([name]: readonly Word[]) => name?.parts[0]?.type === 'Lit' && declaring.has(name.parts[0].value);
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
const reach = (link: Link): readonly Link[] => (isSubstitution(link.node) ? [link] : [link, ...link.children.flatMap(reach)]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tree };
