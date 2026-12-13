import { Array, Data, Effect, Equal, Function, Match, Number, Option, Order, pipe, Predicate, Record, Redacted, Reducer, Result, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { type Assign, BinTestOperator, type File, type Lit, type Node, type Redirect, RedirOperator, type SglQuoted, type Stmt, UnTestOperator, type Word, type WordPart } from 'sh-syntax';
import { Arguments } from '#/analysis/arguments';
import { ShellError } from '#/errors';
import { Expansion } from '#/evaluation/expansion';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Scope } from '#/evaluation/scope';
import type { Usage } from '#/programs/usage';
import type { Dialect } from '#/syntax/dialect';
import { Script } from '#/syntax/script';
import { Tree } from '#/syntax/tree';

// --- [TYPES] ---------------------------------------------------------------------------

type Joint = ';' | '&' | '&&' | '||' | '|' | '|&';
type Refusal = Extract<ShellError['reason'], { readonly _tag: 'Construction' }>['kind'] & Extract<ShellError['reason'], { readonly _tag: 'Edit' }>['kind'];
type Fragment = Pick<Script, 'source' | 'redacted'>;
type Replacement = Script | Array.NonEmptyReadonlyArray<CommandLine.Word>;
type Programs = (program: string) => Effect.Effect<Option.Option<Usage>, ShellError>;
type Change = { readonly start: number; readonly end: number; readonly fragment: Fragment };
type Rejected = { readonly _tag: 'Rejected'; readonly kind: Refusal; readonly offset: number; readonly cause?: unknown };
type Refused = Omit<Rejected, '_tag' | 'offset'>;
type Edit = Effect.Effect<Array.NonEmptyReadonlyArray<Change>, Rejected | ShellError>;
type Unit = { readonly start: number; readonly end: number; readonly container: Lit | SglQuoted; readonly text: string };

// --- [CONSTANTS] -----------------------------------------------------------------------

const positionError = (): Refused => ({ kind: 'Position' });
const hole = '\0';
const escaping = /(?<!\\)(?:\\\\)*[\\$]$/u;
const verbatim = /(?<plain>[\s\S])/gu;
const emptyFragment: Fragment = { source: '', redacted: [] };
const emptiable: ReadonlySet<Node['type']> = new Set(['File', 'CmdSubst', 'ProcSubst', 'CaseItem']);
const evaluators: ReadonlySet<number> = new Set([BinTestOperator.TsEql, BinTestOperator.TsNeq, BinTestOperator.TsLeq, BinTestOperator.TsGeq, BinTestOperator.TsLss, BinTestOperator.TsGtr, UnTestOperator.TsVarSet, UnTestOperator.TsRefVar]);
const joints: Record.ReadonlyRecord<Joint, { readonly text: string; readonly separates: boolean; readonly pipes: boolean }> = {
    ';': { text: '; ', separates: true, pipes: false },
    '&': { text: ' & ', separates: true, pipes: false },
    '&&': { text: ' && ', separates: false, pipes: false },
    '||': { text: ' || ', separates: false, pipes: false },
    '|': { text: ' | ', separates: false, pipes: true },
    '|&': { text: ' |& ', separates: false, pipes: true },
};
const backslash = Record.map({ Unquoted: String.raw`\s\S`, Double: '$`"\\\\', Heredoc: '$`\\\\' }, (set) => {
    const escapable = new RegExp(`[${set}]`, 'gu');
    return { escape: (text: string) => text.replaceAll(escapable, String.raw`\$&`), units: new RegExp(String.raw`\\\n|\\(?<escaped>[${set}])|(?<plain>[\s\S])`, 'gu') };
});

// --- [MODELS] --------------------------------------------------------------------------

type Quoting = Data.TaggedEnum<{ Unquoted: { readonly whole: boolean; readonly command: boolean }; Double: object; Single: object; Heredoc: { readonly expands: boolean } }>;
const Quoting = Data.taggedEnum<Quoting>();
type Content = Data.TaggedEnum<{ Words: { readonly words: readonly CommandLine.Word[]; readonly listed: boolean }; Source: { readonly fragment: Fragment; readonly command: boolean } }>;
const Content = Data.taggedEnum<Content>();

class Editor {
    readonly script: Script;
    readonly #programs: Programs;

    constructor(script: Script, programs: Programs) {
        this.script = script;
        this.#programs = programs;
    }

    // --- [CONSTRUCTION]

    static readonly interpolate = Effect.fnUntraced(function* (
        at: { readonly parse: (source: string) => Effect.Effect<File, ShellError>; readonly programs: Programs; readonly dialect: Dialect; readonly origin: Option.Option<Script> },
        strings: TemplateStringsArray,
        holes: readonly (CommandLine.TemplateExpression | Word | WordPart)[],
    ): Effect.fn.Return<Fragment, ShellError> {
        yield* Array.findFirstIndex(strings, Predicate.isUndefined).pipe(
            Option.map((invalid) => ShellError.of({ _tag: 'Construction', hole: invalid, kind: 'Escape' }, `text ${invalid}`)),
            Effect.transposeOption,
        );
        const base = marker(strings);
        const pattern = new RegExp(String.raw`\+${base}(\d+)_`, 'gu');
        const marked = strings.reduce((written, part, order) => `${written}+${base}${order - 1}_${part}`);
        const syntax = yield* Effect.catchReason(at.parse(marked), 'ShellError', 'Syntax', (reason, error) => ShellError.of({ ...reason, offset: Option.map(reason.offset, (found) => marked.slice(0, found).replaceAll(pattern, '').length) }, error.subject, error.cause));
        const tree = Tree.index(marked, syntax);
        const contents = holes.map(
            Match.type<CommandLine.TemplateExpression | Word | WordPart>().pipe(
                Match.withReturnType<Result.Result<Content, Refused>>(),
                Match.when({ type: Match.string }, (node) =>
                    at.origin.pipe(
                        Option.match({
                            onNone: Option.none,
                            onSome: (script) => {
                                const path = script.tree.path(node);
                                const held = path[path.length - (node.type === 'Word' ? 1 : 2)]?.node;
                                const quoted = path.slice(0, -1).some((link) => link.node.type === 'CmdSubst' && link.node.backquotes);
                                return held?.type === 'Word' && script.tree.role(held) === 'Argument' && !quoted ? Option.some(Content.Source({ fragment: sliceFragment(script, script.tree.start(node), script.tree.located(node.end)), command: false })) : Option.none();
                            },
                        }),
                        Result.fromOption((): Refused => ({ kind: 'Value' })),
                    ),
                ),
                Match.orElse((expression) => Result.succeed(Content.Words({ words: Array.ensure(expression).map((item) => (Predicate.isString(item) || Redacted.isRedacted(item) ? item : `${item}`)), listed: Array.isArray(expression) }))),
            ),
        );
        const raw = contents.map(Result.match({ onFailure: () => [''], onSuccess: Content.$match({ Words: ({ words }) => words.map(reveal), Source: ({ fragment }) => [fragment.source] }) }));
        const whole = new RegExp(`^(?:${pattern.source})$`, 'u');
        const marks = tree.links
            .keys()
            .flatMap((leaf) => (leaf.type === 'Lit' || leaf.type === 'SglQuoted' ? leaf.value.matchAll(pattern).map(([found, order = '']) => ({ order: Number.Number(order), found, leaf })) : []))
            .toArray();
        const sites = yield* Effect.forEach(marks, ({ order, found, leaf }) =>
            Effect.map(
                evaluated(
                    {
                        tree,
                        programs: at.programs,
                        texts: (word) =>
                            Option.match(Expansion.text(Expansion.expand(word, at.dialect).expansion), {
                                onNone: () => [Option.none()],
                                onSome: (written) =>
                                    Option.match(Option.fromNullishOr(whole.exec(written)?.[1]), {
                                        onSome: (held) => (raw[Number.Number(held)] ?? []).map(Option.some),
                                        onNone: () => [Option.some(written.replaceAll(pattern, (_, held: string) => raw[Number.Number(held)]?.join(' ') ?? ''))],
                                    }),
                            }),
                    },
                    leaf,
                ),
                (code) => ({
                    order,
                    quoting: code ? Option.none() : quotingAt({ tree, dialect: at.dialect }, leaf, { shape: (word) => shapeOf(word).replace(found, hole), preceding: strings[order] ?? '' }),
                    words: tree.path(leaf).flatMap(({ node }) => (node.type === 'Word' ? [{ order, word: node }] : [])),
                }),
            ),
        );
        const quotings = new Map(sites.map(({ order, quoting }) => [order, quoting]));
        const fragments = yield* Effect.forEach(contents, (content, order) =>
            Result.flatMap(content, (held) => quote(Option.flatten(Option.fromUndefinedOr(quotings.get(order))), held, at.dialect)).pipe(
                Effect.fromResult,
                Effect.mapError(({ kind, cause }) => ShellError.of({ _tag: 'Construction', hole: order, kind }, `hole ${order}`, cause)),
            ),
        );
        const words = Array.dedupeWith(
            sites.flatMap((site) => site.words),
            (left, right) => left.word === right.word,
        );
        const changes = marked
            .matchAll(pattern)
            .flatMap((found) => {
                const fragment = fragments[Number.Number(found[1])];
                return fragment === undefined ? [] : [{ start: found.index, end: found.index + found[0].length, fragment }];
            })
            .toArray();
        yield* Effect.transposeOption(Array.findFirst(words, ({ order, word }) => Option.map(breaks({ tree, dialect: at.dialect, source: marked }, word, changes), (kind) => ShellError.of({ _tag: 'Construction', hole: order, kind }, `hole ${order}`))));
        return concatFragments.combineAll(strings.flatMap((text, order) => [fragmentOf(text), ...Array.fromNullishOr(fragments[order])]));
    });

    // --- [WORDS]

    replace(target: Word | WordPart | readonly [Word, Word], content: Replacement): Edit {
        const { tree, dialect } = this.script;
        const [first, last] = isSpan(target) ? target : [target, target];
        const start = tree.start(first);
        const end = tree.end(last);
        const stmt = Array.findLast(tree.path(first), ({ node }) => (node.type === 'Stmt' ? Option.some(node) : Option.none()));
        const firstLink = tree.links.get(first);
        const lastLink = tree.links.get(last);
        const adjacent = firstLink !== undefined && firstLink.parent !== null && (first === last || (lastLink !== undefined && firstLink.parent === lastLink.parent && firstLink.prop === lastLink.prop && firstLink.index !== null && lastLink.index !== null && firstLink.index <= lastLink.index));
        return Effect.gen({ self: this }, function* () {
            const { held, spelled } = yield* refuse(start)(adjacent ? contentOf(content) : Result.fail(positionError()));
            const quoting = yield* this.#quoting([first, last], () => spelled);
            return yield* refuse(start)(
                Result.gen(this, function* () {
                    const fragment = yield* quote(quoting, held, dialect);
                    const redirects = Option.match(stmt, { onNone: Array.empty<Redirect>, onSome: ({ redirs }) => redirs.filter((redirect) => tree.start(redirect) > start && tree.start(redirect) < end) });
                    const crossed = redirects.map((redirect) => wrapFragment(sliceFragment(this.script, tree.start(redirect), tree.visible(redirect)), ' ', ''));
                    return yield* this.#kept(tree.path(first), Array.of({ start, end, fragment: concatFragments.combineAll([fragment, ...crossed]) }));
                }),
            );
        });
    }

    before(word: Word, content: Replacement): Edit {
        const { tree } = this.script;
        const at = tree.start(word);
        return Effect.flatMap(this.#argument(word, content, { at, placed: (own, spelled) => [...spelled, own] }), (fragment) => refuse(at)(this.#kept(tree.path(word).slice(0, -1), Array.of(insert(at, wrapFragment(fragment, '', ' '))))));
    }

    after(word: Word, content: Replacement): Edit {
        const { tree } = this.script;
        const at = tree.end(word);
        return Effect.flatMap(this.#argument(word, content, { at, placed: (own, spelled) => [own, ...spelled] }), (fragment) => refuse(at)(this.#kept(tree.path(word).slice(0, -1), Array.of(insert(at, wrapFragment(fragment, ' ', ''))))));
    }

    assign(stmt: Stmt, name: string, value: CommandLine.Word): Edit {
        const { tree, dialect } = this.script;
        const head = stmt.cmd?.type === 'CallExpr' ? Array.head(stmt.cmd.args) : Option.none();
        return refuse(tree.start(stmt))(
            Result.gen(this, function* () {
                const word = yield* Result.fromOption(head, positionError);
                const named = yield* Result.liftPredicate(
                    name,
                    (given) => Scope.identifier.test(given),
                    (): Refused => ({ kind: 'Value' }),
                );
                const fragment = yield* quote(Option.some(Quoting.Unquoted({ whole: false, command: false })), Content.Words({ words: [value], listed: false }), dialect);
                return yield* this.#kept(tree.path(word).slice(0, -1), Array.of(insert(tree.start(word), wrapFragment(fragment, `${named}=`, ' '))));
            }),
        );
    }

    #quoting(run: readonly [Word | WordPart, Word | WordPart], placed: (own: Option.Option<string>) => readonly Option.Option<string>[]): Effect.Effect<Option.Option<Quoting>, ShellError> {
        const { tree, source } = this.script;
        const [target, last] = run;
        const parent = Option.getOrNull(tree.parent(target));
        const quoting = target.type === 'Word' || parent === null ? quotingAt(this.script, target, { shape: () => hole, preceding: '' }) : quotingAt(this.script, parent, { shape: (word) => shapeOf(word, target), preceding: source.slice(tree.start(parent), tree.start(target)) });
        return Effect.map(
            evaluated(
                {
                    tree,
                    programs: this.#programs,
                    texts: (word) =>
                        Match.value({ own: this.script.text(word), anchor: word === target, covered: tree.start(word) > tree.start(target) && tree.end(word) <= tree.end(last) }).pipe(
                            Match.withReturnType<readonly Option.Option<string>[]>(),
                            Match.when({ anchor: true }, ({ own }) => placed(own)),
                            Match.when({ covered: true }, () => []),
                            Match.orElse(({ own }) => [own]),
                        ),
                },
                target,
            ),
            (code) => (code ? Option.none() : quoting),
        );
    }

    #argument(word: Word, content: Replacement, side: { readonly at: number; readonly placed: (own: Option.Option<string>, spelled: readonly Option.Option<string>[]) => readonly Option.Option<string>[] }): Effect.Effect<Fragment, Rejected | ShellError> {
        return Effect.gen({ self: this }, function* () {
            const { held, spelled } = yield* refuse(side.at)(contentOf(content));
            const quoting = yield* this.#quoting([word, word], (own) => side.placed(own, spelled));
            return yield* refuse(side.at)(
                quote(
                    Option.filter(quoting, (found) => found._tag === 'Unquoted' && found.whole),
                    held,
                    this.script.dialect,
                ),
            );
        });
    }

    #kept<A extends readonly Change[]>(path: ReturnType<Tree['path']>, changes: A): Result.Result<A, Refused> {
        const broken = Array.findFirst(path, ({ node }) => (node.type === 'Word' ? breaks(this.script, node, changes) : Option.none()));
        return Option.match(broken, { onNone: () => Result.succeed(changes), onSome: (kind) => Result.fail({ kind }) });
    }

    // --- [COMMANDS]

    remove(target: Word | readonly [Word, Word] | Redirect | Stmt | Assign): Edit {
        return isSpan(target) || target.type !== 'Stmt' ? this.#excise(target) : this.#drop(target);
    }

    command(stmt: Stmt, script: Script): Edit {
        const { tree } = this.script;
        const start = tree.start(stmt);
        const end = tree.body(stmt);
        const fragment = group(script, Option.isSome(tree.siblings(stmt)));
        return this.#place(stmt, [start], Array.prepend(this.#bodies(stmt, end), { start, end, fragment }));
    }

    precede(script: Script, joint: Joint, stmt: Stmt): Edit {
        const { tree } = this.script;
        const { text, separates, pipes } = joints[joint];
        const start = tree.start(stmt);
        const fragment = group(script, separates);
        const bare = Option.isSome(tree.siblings(stmt)) || (pipes && !stmt.negated);
        return this.#place(stmt, [start], bare ? Array.of(insert(start, wrapFragment(fragment, '', text))) : Array.make(insert(start, wrapFragment(fragment, '{ ', text)), insert(tree.visible(stmt), fragmentOf('; }'))));
    }

    follow(stmt: Stmt, joint: Joint, script: Script): Edit {
        const { tree } = this.script;
        const { text, separates, pipes } = joints[joint];
        const fragment = group(script, separates);
        const changes = Match.value({ list: Option.isSome(tree.siblings(stmt)), background: separates && stmt.background, piped: pipes && !stmt.negated }).pipe(
            Match.when({ list: true, background: true }, () => Array.of(insert(tree.visible(stmt), wrapFragment(fragment, ' ', '')))),
            Match.when({ list: true }, () => Array.of(insert(tree.body(stmt), wrapFragment(fragment, text, '')))),
            Match.when({ piped: true }, () => Array.of(insert(tree.visible(stmt), wrapFragment(fragment, text, '')))),
            Match.orElse(() => Array.make(insert(tree.start(stmt), fragmentOf('{ ')), insert(tree.visible(stmt), wrapFragment(fragment, text, '; }')))),
        );
        return this.#place(stmt, changes.map(Struct.get('start')), changes);
    }

    #bodies(node: Node, after: number): readonly Change[] {
        const { tree, source } = this.script;
        const inside = tree.heredocs.filter((redirect) => redirect.start >= node.start && tree.start(redirect) < tree.visible(node));
        return inside.flatMap(({ hdoc }) => {
            const [from, to] = hdoc === null ? [-1, -1] : [tree.start(hdoc), tree.located(hdoc.end)];
            const lineEnd = to + (source[to] === '\n' ? 1 : 0);
            return from >= after ? [{ start: from, end: lineEnd, fragment: emptyFragment }] : [];
        });
    }

    #place(stmt: Stmt, at: readonly number[], changes: Array.NonEmptyReadonlyArray<Change>): Edit {
        const { tree } = this.script;
        const joined = Option.isSome(tree.siblings(stmt)) || Option.exists(tree.parent(stmt), ({ type }) => type === 'BinaryCmd');
        const displacesBody = changes.some(({ fragment }) => fragment.source.includes('\n')) && at.some((point) => tree.heredocs.some(({ start, hdoc }) => tree.located(start) < point && hdoc !== null && tree.start(hdoc) > point));
        return refuse(tree.start(stmt))(joined && !displacesBody ? Result.succeed(changes) : Result.fail(positionError()));
    }

    #excise(target: Word | readonly [Word, Word] | Redirect | Assign): Edit {
        const { tree, dialect } = this.script;
        const [first, last] = isSpan(target) ? target : [target, target];
        const stmt = Array.findLast(tree.path(first).slice(0, -1), ({ node }) => (node.type === 'Stmt' ? Option.some(node) : Option.none()));
        return refuse(tree.start(first))(
            Result.gen(this, function* () {
                const { cmd, redirs } = yield* Result.fromOption(stmt, positionError);
                const args = cmd?.type === 'CallExpr' ? cmd.args : [];
                const elements = Array.sortWith([...(cmd?.type === 'CallExpr' ? [...cmd.assigns, ...cmd.args] : Array.fromNullishOr(cmd)), ...redirs], Struct.get('start'), Number.Order);
                const from = elements.indexOf(first);
                const to = elements.indexOf(last);
                const removed: readonly Node[] = elements.slice(from, to + 1);
                const remaining = args.filter((word) => !removed.includes(word));
                const run = !isSpan(target) || removed.every((node) => node.type === 'Word' && args.includes(node));
                yield* Result.liftPredicate(removed, (nodes) => Number.between(from, { minimum: 0, maximum: to }) && run && elements.length > nodes.length && (args.length === 0 || remaining.length > 0), positionError);
                const head = Option.exists(Array.head(args), (program) => removed.includes(program)) ? Array.head(remaining) : Option.none();
                const leading = Option.some(Quoting.Unquoted({ whole: true, command: true }));
                const respelled: readonly Change[] = yield* Option.match(head, {
                    onNone: () => Result.succeed<readonly Change[]>([]),
                    onSome: (firstWord) =>
                        Option.match(Expansion.text(Expansion.expand(firstWord, dialect).expansion), {
                            onNone: () => (firstWord.parts[0]?.type === 'Lit' ? Result.fail(positionError()) : Result.succeed<readonly Change[]>([])),
                            onSome: (literal) => Result.map(quote(leading, Content.Words({ words: [literal], listed: true }), dialect), (fragment) => [{ start: tree.start(firstWord), end: tree.end(firstWord), fragment }]),
                        }),
                });
                const before = elements[from - 1];
                const after = elements[to + 1];
                const start = before === undefined ? tree.start(first) : tree.visible(before);
                const end = before === undefined && after !== undefined ? tree.start(after) : tree.visible(last);
                return Array.prepend([...respelled, ...removed.flatMap((node) => this.#bodies(node, end))], { start, end, fragment: emptyFragment });
            }),
        );
    }

    #drop(stmt: Stmt): Edit {
        const { tree, source } = this.script;
        const link = tree.links.get(stmt);
        const start = tree.start(stmt);
        const end = tree.visible(stmt);
        const cut = (low: number, high: number, replacement = '') => Result.succeed(Array.prepend(this.#bodies(stmt, high), { start: low, end: high, fragment: fragmentOf(replacement) }));
        const parent = link?.parent;
        return refuse(start)(
            Match.value({ parent, prop: link?.prop }).pipe(
                Match.when({ parent: { type: 'BinaryCmd' }, prop: 'x' }, (binary) => cut(start, Option.match(Option.fromNullOr(binary.parent.y), { onNone: () => end, onSome: (rhs) => tree.start(rhs) }))),
                Match.when({ parent: { type: 'BinaryCmd' }, prop: 'y' }, (binary) => cut(Option.match(Option.fromNullOr(binary.parent.x), { onNone: () => start, onSome: (lhs) => tree.visible(lhs) }), end)),
                Match.orElse(() => {
                    const listed = tree.siblings(stmt);
                    const comments = stmt.comments.map((comment) => [tree.start(comment), tree.located(comment.end)] as const);
                    const from = Math.min(start, ...comments.map(([low]) => low));
                    const to = Math.max(end, ...comments.map(([, high]) => high));
                    const opening = from === 0 ? 0 : source.lastIndexOf('\n', from - 1) + 1;
                    const nextNewline = source.indexOf('\n', to);
                    const closing = nextNewline === -1 ? source.length : nextNewline;
                    const all = Option.getOrElse(listed, Array.empty<Stmt>);
                    const adjoins = (low: number, high: number) => !source.slice(low, high).includes('\n');
                    const next = Option.map(Array.get(all, all.indexOf(stmt) + 1), (held) => tree.start(held)).pipe(Option.filter((found) => adjoins(to, found)));
                    const previous = Option.map(Array.get(all, all.indexOf(stmt) - 1), (held) => tree.visible(held)).pipe(Option.filter((found) => adjoins(found, from)));
                    return Match.value({ listed: Option.isSome(listed), sole: all.length === 1, loop: parent?.type === 'WhileClause' && link?.prop === 'cond', filled: !emptiable.has(parent?.type ?? 'File'), owned: source.slice(opening, from).trim() === '' && source.slice(to, closing).trim() === '' }).pipe(
                        Match.when({ listed: false }, () => Result.fail(positionError())),
                        Match.when({ sole: true, loop: true }, () => Result.fail(positionError())),
                        Match.when({ sole: true, filled: true }, () => cut(start, tree.body(stmt), ':')),
                        Match.when({ owned: true }, () => cut(opening, Math.min(closing + 1, source.length))),
                        Match.orElse(() =>
                            cut(
                                Option.match(next, { onSome: () => from, onNone: () => Option.getOrElse(previous, () => from) }),
                                Option.getOrElse(next, () => to),
                            ),
                        ),
                    );
                }),
            ),
        );
    }

    // --- [NESTING]

    nested(word: Word, inner: Edit): Edit {
        const { tree, dialect } = this.script;
        return Effect.flatMap(inner, (changes) =>
            refuse(tree.start(word))(
                Result.gen(this, function* () {
                    const literal = Option.isSome(tree.heredoc(word)) || Option.isSome(Expansion.text(Expansion.expand(word, dialect).expansion));
                    const units = yield* Result.fromOption(literal ? this.#units(word) : Option.none(), positionError);
                    const outer = yield* Result.all(changes.map((change) => this.#requote(word, units, change)));
                    return yield* Result.fromOption(Option.liftPredicate(outer.flat(), Array.isArrayNonEmpty), positionError);
                }),
            ),
        );
    }

    #units(word: Word): Option.Option<readonly Unit[]> {
        const { tree, source } = this.script;
        const strips = Option.exists(tree.heredoc(word), (heredoc) => heredoc.strips);
        const containers = word.parts.flatMap((part): readonly Option.Option<Lit | SglQuoted>[] =>
            Match.value(part).pipe(
                Match.when({ type: 'DblQuoted' }, ({ parts }) => parts.map((inner) => (inner.type === 'Lit' ? Option.some(inner) : Option.none()))),
                Match.when({ type: Match.is('Lit', 'SglQuoted') }, (held) => [Option.some(held)]),
                Match.orElse(() => [Option.none()]),
            ),
        );
        return Option.all(
            containers.map(
                Option.flatMap((container) =>
                    Option.map(quotingAt(this.script, container, { shape: () => '', preceding: '' }), (quoting) => {
                        const origin = tree.start(container) + (container.type === 'SglQuoted' ? 1 : 0);
                        return container.value
                            .matchAll(grammarOf(quoting))
                            .map((found) => ({ start: origin + found.index, end: origin + found.index + found[0].length, container, text: found.groups?.['escaped'] ?? found.groups?.['plain'] ?? '' }))
                            .toArray();
                    }),
                ),
            ),
        ).pipe(
            Option.map((found) => {
                const [, kept] = Array.mapAccum(found.flat(), true, (opening, unit) => (strips && opening && unit.text === '\t' ? [true, { ...unit, text: '' }] : [source[unit.end - 1] === '\n', unit]));
                return kept.flatMap((unit) => unit.text.split('').map((text) => ({ ...unit, text })));
            }),
        );
    }

    #requote(word: Word, units: readonly Unit[], change: Change): Result.Result<readonly Change[], Refused> {
        const { tree, source, dialect } = this.script;
        const anchor = Option.map(Array.get(units, change.start), ({ start, container }) => ({ point: start, container })).pipe(Option.orElse(() => Option.map(Array.last(units), ({ end, container }) => ({ point: end, container }))));
        return Result.gen(this, function* () {
            const { point, container } = yield* Result.fromOption(anchor, positionError);
            const offset = point - tree.start(container);
            const split = `${container.value.slice(0, offset)}${hole}${container.value.slice(offset)}`;
            const quoting = quotingAt(this.script, container, { shape: (held) => (container.type === 'Lit' ? shapeOf(held, container, split) : shapeOf(held)), preceding: source.slice(tree.start(container), point) });
            const cuts = pipe([0, ...change.fragment.redacted.flatMap(({ start, end }) => [start, end]), change.fragment.source.length], Array.sort(Number.Order), Array.dedupe);
            const pieces = yield* Result.all(
                Array.window(cuts, 2).map(([from, to]) => {
                    const piece = sliceFragment(change.fragment, from, to);
                    const shown = Option.match(Array.head(piece.redacted), { onNone: () => piece.source, onSome: (span) => Redacted.make(piece.source, { label: span.shown.label }) });
                    return quote(quoting, Content.Words({ words: [shown], listed: false }), dialect);
                }),
            );
            const fragment = concatFragments.combineAll(pieces);
            const covered = units.slice(change.start, change.end);
            const runs = Array.isReadonlyArrayNonEmpty(covered) ? Array.groupWith(covered, (left, right) => left.container === right.container) : [];
            const changes = Array.match(runs, {
                onEmpty: () => [insert(point, fragment)],
                onNonEmpty: Array.map((run, at) => ({ start: Array.headNonEmpty(run).start, end: Array.lastNonEmpty(run).end, fragment: at === 0 ? fragment : emptyFragment })),
            });
            return yield* this.#kept(tree.path(word), changes);
        });
    }

    // --- [APPLICATION]

    apply(...edits: readonly Edit[]): Effect.Effect<Fragment, ShellError> {
        const text = this.script;
        return Effect.gen(function* () {
            const settled = yield* Effect.forEach(edits, (edit, order) =>
                edit.pipe(
                    Effect.map(Array.map((change) => ({ ...change, order }))),
                    Effect.catchTag('Rejected', ({ kind, offset, cause }) => ShellError.of({ _tag: 'Edit', offset, kind }, `edit ${order}`, cause)),
                ),
            );
            const changes = pipe(
                settled.flat(),
                Array.dedupeWith((left, right) => left.start === right.start && left.end === right.end && Equal.equals(left.fragment, right.fragment)),
                Array.sortWith((change) => [change.start, change.end] as const, Order.Tuple([Number.Order, Number.Order])),
            );
            yield* Array.findFirst(Array.window(changes, 2), ([left, right]) => right.start < left.end).pipe(
                Option.map(([left, right]) => ShellError.of({ _tag: 'Edit', offset: right.start, kind: 'Overlap' }, `edit ${right.order} over edit ${left.order}`)),
                Effect.transposeOption,
            );
            const [rest, pieces] = Array.mapAccum(changes, 0, (at, { start, end, fragment }) => {
                const target = sliceFragment(text, start, end);
                return [
                    end,
                    [
                        sliceFragment(text, at, start),
                        Array.isReadonlyArrayEmpty(target.redacted) || Array.isReadonlyArrayNonEmpty(fragment.redacted) ? fragment : { source: fragment.source, redacted: fragment.source === '' ? [] : Array.take(target.redacted, 1).map(({ shown }) => ({ start: 0, end: fragment.source.length, shown })) },
                    ],
                ];
            });
            return concatFragments.combineAll([...pieces.flat(), sliceFragment(text, rest, text.source.length)]);
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FRAGMENTS]

const isEmptyFragment = (fragment: Fragment): boolean => fragment.source === '' && Array.isReadonlyArrayEmpty(fragment.redacted);
const concatFragments = Reducer.make<Fragment>(
    (left, right) =>
        Match.value([left, right] as const).pipe(
            Match.when([isEmptyFragment, Match.any], ([, second]) => second),
            Match.when([Match.any, isEmptyFragment], ([first]) => first),
            Match.orElse(([first, second]) => ({
                source: `${first.source}${second.source}`,
                redacted: [...first.redacted, ...second.redacted.map((span) => ({ ...span, start: span.start + first.source.length, end: span.end + first.source.length }))],
            })),
        ),
    emptyFragment,
);
const fragmentOf = (source: string, word: CommandLine.Word = source): Fragment => ({
    source,
    redacted: Redacted.isRedacted(word) ? [{ start: 0, end: source.length, shown: word }] : [],
});
const sliceFragment = (fragment: Fragment, start: number, end: number): Fragment => ({
    source: fragment.source.slice(start, end),
    redacted: fragment.redacted.map((span) => ({ ...span, start: Math.max(span.start, start) - start, end: Math.min(span.end, end) - start })).filter((span) => span.start < span.end),
});
const wrapFragment = (fragment: Fragment, prefix: string, suffix: string): Fragment => concatFragments.combineAll([fragmentOf(prefix), fragment, fragmentOf(suffix)]);

// --- [QUOTING]

const reveal = (word: CommandLine.Word) => (Redacted.isRedacted(word) ? Redacted.value(word) : word);
const shapeOf = (word: Word, target?: WordPart, text = hole) => word.parts.map((part) => Option.getOrElse(part === target ? Option.some(text) : Option.none(), () => (part.type === 'Lit' ? part.value : '\u0001'))).join('');
const grammarOf = Quoting.$match({
    Unquoted: () => backslash.Unquoted.units,
    Double: () => backslash.Double.units,
    Single: () => verbatim,
    Heredoc: ({ expands }) => (expands ? backslash.Heredoc.units : verbatim),
});
const breaks = (script: Pick<Script, 'tree' | 'dialect' | 'source'>, word: Word, changes: readonly Change[]): Option.Option<Refusal> => {
    const { tree, dialect, source } = script;
    const build = (node: Node) => {
        const from = tree.start(node);
        const to = tree.end(node);
        const [last, spans] = Array.mapAccum(
            changes.filter(({ start, end }) => start >= from && end <= to),
            { at: from, built: '' },
            ({ at, built }, { start, end, fragment }) => {
                const head = `${built}${source.slice(at, start)}`;
                return [{ at: end, built: `${head}${fragment.source}` }, [head.length, head.length + fragment.source.length] as const];
            },
        );
        return { body: `${last.built}${source.slice(last.at, to)}`, spans };
    };
    return Option.match(tree.heredoc(word), {
        onNone: () =>
            dialect.exposed(word.parts).some(({ quoted }) => {
                const { body, spans } = build(quoted);
                const opening = body.indexOf('{');
                const closing = body.lastIndexOf('}');
                return spans.length > 0 && opening !== -1 && closing > opening && /,|\.\./u.test(body.slice(opening + 1, closing));
            })
                ? Option.some('Braces' as const)
                : Option.none(),
        onSome: ({ redirect, strips }) => {
            const { body, spans } = build(word);
            const text = strips ? body.replace(/(?<=\n|^)\t+$/u, '') : body;
            const lines = new Set(Array.dropRight(text.split('\n'), 1).map((line) => (strips ? line.replace(/^\t+/u, '') : line)));
            const tabbed = spans.some(([from, to]) => text.slice(from, to + 1).includes('\n\t') || (text[from] === '\t' && /^\t*$/u.test(text.slice(from === 0 ? 0 : text.lastIndexOf('\n', from - 1) + 1, from))));
            const delimiter = Option.flatMap(Option.fromNullOr(redirect.word), (closing) => Expansion.text(Expansion.expand(closing, dialect).expansion));
            const closed = tree.located(word.end) === tree.end(word) || text === '' || text.endsWith('\n');
            return !closed || (strips && tabbed) || !Option.exists(delimiter, (closing) => !lines.has(closing)) ? Option.some('Delimiter' as const) : Option.none();
        },
    });
};
const quotingAt = (script: Pick<Script, 'tree' | 'dialect'>, node: Node, site: { readonly shape: (word: Word) => string; readonly preceding: string }): Option.Option<Quoting> => {
    const { tree, dialect } = script;
    const path = tree.path(node);
    const leaf = path.at(-1)?.node;
    const parent = path.at(-2)?.node;
    const held = Array.findLast(path, (link) => (link.node.type === 'Word' && link.parent !== null ? Option.some({ ...link, node: link.node, parent: link.parent }) : Option.none()));
    const shaped = Option.match(held, { onNone: () => '', onSome: (link) => site.shape(link.node) });
    const context = (whole: boolean, command = false) =>
        Match.value({ leaf: leaf?.type, parent: parent?.type }).pipe(
            Match.when({ leaf: 'SglQuoted' }, () => Quoting.Single()),
            Match.whenOr({ leaf: 'DblQuoted' }, { parent: 'DblQuoted' }, () => Quoting.Double()),
            Match.orElse(() => Quoting.Unquoted({ whole, command: whole && command })),
        );
    const placed = Option.flatMap(held, (link) =>
        Match.value(link).pipe(
            Match.when({ parent: { type: 'Redirect' }, prop: 'hdoc' }, () => Option.map(tree.heredoc(link.node), ({ expands }) => Quoting.Heredoc({ expands }))),
            Match.when({ parent: { type: 'Redirect', op: Match.is(RedirOperator.Hdoc, RedirOperator.DashHdoc) } }, () => Option.none()),
            Match.when({ parent: { type: Match.is('CallExpr', 'WordIter', 'ArrayElem') }, prop: Match.is('args', 'items', 'value') }, () => Option.some(context(shaped === hole, link.parent.type === 'CallExpr' && link.index === 0))),
            Match.when({ parent: { type: 'Assign', naked: false }, prop: 'value' }, () => Option.some(context(false))),
            Match.when({ parent: { type: Match.is('BinaryTest', 'UnaryTest'), op: (op: number) => evaluators.has(op) } }, () => Option.none()),
            Match.when({ parent: { type: 'BinaryTest', op: BinTestOperator.TsReMatch }, prop: 'y' }, () => (dialect.options.literalRegex ? Option.some(context(false)) : Option.none())),
            Match.when({ parent: { type: Match.is('Assign', 'WordIter', 'ArrayElem', 'RepeatClause', 'CoprocClause', 'ArithmExp', 'ArithmCmd', 'LetClause', 'CStyleLoop', 'BinaryArithm', 'UnaryArithm', 'ParenArithm', 'CallArithm', 'FlagsArithm', 'ParamExp') } }, () => Option.none()),
            Match.orElse(() => Option.some(context(false))),
        ),
    );
    const braced = !dialect.options.literalBraces && shaped.matchAll(/\{[^{},]*\}/gu).some(([pair]) => pair.includes(hole));
    const escapes = escaping.test(site.preceding);
    const refused = (leaf?.type === 'SglQuoted' && leaf.dollar) || (leaf?.type === 'Lit' && parent?.type !== 'Word' && parent?.type !== 'DblQuoted') || path.some((link) => link.node.type === 'CmdSubst' && link.node.backquotes);
    const sound = Quoting.$match({ Unquoted: () => !braced && !escapes, Double: () => !escapes, Single: Function.constTrue, Heredoc: ({ expands }) => !expands || !escapes });
    return Option.filter(placed, (quoting) => !refused && sound(quoting));
};
const quote = (quoting: Option.Option<Quoting>, content: Content, dialect: Dialect): Result.Result<Fragment, Refused> =>
    Content.$match(content, {
        Source: ({ fragment, command }) => (Option.exists(quoting, (held) => held._tag === 'Unquoted' && held.whole && (command || !held.command)) ? Result.succeed(fragment) : Result.fail({ kind: 'Position' as const })),
        Words: ({ words, listed }) =>
            Result.gen(function* () {
                const commands = Option.exists(quoting, (held) => held._tag === 'Unquoted' && held.command);
                const spelled = yield* Result.mapError(Result.all(words.map((word, at) => (commands && at === 0 ? CommandLine.join([word]) : CommandLine.quote(word)))), (cause): Refused => ({ kind: 'Value', cause }));
                const fitted = yield* Option.filter(quoting, (held) => !listed || (held._tag === 'Unquoted' && held.whole)).pipe(Result.fromOption(() => ({ kind: 'Position' as const })));
                const raw = words.map(reveal);
                const texts = Quoting.$match(fitted, {
                    Unquoted: ({ whole, command }) => Array.zip(spelled, raw).map(([text, plain], at) => (text === plain && (!whole || Option.isSome(dialect.alias(text, command && at === 0))) ? `'${text}'` : text)),
                    Double: () => raw.map(backslash.Double.escape),
                    Single: () => raw.map((text) => text.replaceAll("'", String.raw`'\''`)),
                    Heredoc: ({ expands }) => (expands ? raw.map(backslash.Heredoc.escape) : raw),
                });
                return concatFragments.combineAll(
                    Array.intersperse(
                        Array.zipWith(texts, words, (text, word) => fragmentOf(text, word)),
                        fragmentOf(' '),
                    ),
                );
            }),
    });

// --- [EVALUATION]

const evaluates = Effect.fnUntraced(function* (programs: Programs, words: readonly Arguments['code'][number][], target: Word): Effect.fn.Return<boolean, ShellError> {
    const program = Option.flatMap(Array.head(words), (held) => held.text).pipe(Option.map((name) => name.slice(name.lastIndexOf('/') + 1)));
    const { code, commands, flags } = Arguments.parse(Option.flatten(yield* program.pipe(Option.map(programs), Effect.transposeOption)), words, Field.known('/'));
    const holds = ({ node }: Arguments['code'][number]) => Option.exists(node, (word) => word === target);
    const attached = flags.some(({ spelled, values }) => holds(spelled) && values.some((value) => code.includes(value)));
    return code.some(holds) || attached || Option.isSome(yield* Effect.findFirst(commands.filter(Array.some(holds)), (list) => evaluates(programs, list, target)));
});
const evaluated = Effect.fnUntraced(function* (at: { readonly tree: Tree; readonly programs: Programs; readonly texts: (word: Word) => readonly Option.Option<string>[] }, node: Node): Effect.fn.Return<boolean, ShellError> {
    const path = at.tree.path(node);
    const calls = Array.window(path, 2).flatMap(([outer, inner], depth) => {
        const target = Array.findFirst(path.slice(depth + 1), (link) => (link.node.type === 'Word' ? Option.some(link.node) : Option.none()));
        const words =
            inner.prop === 'args'
                ? Match.value(outer.node).pipe(
                      Match.withReturnType<readonly Arguments['code'][number][]>(),
                      Match.discriminators('type')({
                          CallExpr: ({ args }) => args.flatMap((word) => at.texts(word).map((text) => spell(text, Option.some(word)))),
                          DeclClause: ({ variant, args }) => [
                              spell(Option.fromNullishOr(variant?.value), Option.none()),
                              ...args.map(({ name, value }, index) =>
                                  spell(
                                      Option.fromNullOr(value).pipe(
                                          Option.flatMap((word) => Option.flatten(Array.head(at.texts(word)))),
                                          Option.map((text) => (name === null ? text : `${name.value}=${text}`)),
                                      ),
                                      index === inner.index ? target : Option.fromNullOr(value),
                                  ),
                              ),
                          ],
                      }),
                      Match.orElse(() => []),
                  )
                : [];
        return Array.isReadonlyArrayNonEmpty(words)
            ? target.pipe(
                  Option.map((word) => ({ words, target: word })),
                  Option.toArray,
              )
            : [];
    });
    return Option.isSome(yield* Effect.findFirst(calls, ({ words, target }) => evaluates(at.programs, words, target)));
});
const spell = (text: Option.Option<string>, node: Option.Option<Word>) => Arguments.word({ field: Option.match(text, { onNone: () => Field.unknown(Origin.Unsupported()), onSome: Field.known }), exact: true, node });

// --- [TEMPLATE]

const marker = (strings: readonly string[], base = 'hole'): string => (strings.some((part) => part.includes(base)) ? marker(strings, `${base}_`) : base);

// --- [EDITS]

const isSpan = (target: Node | readonly [Word, Word]): target is readonly [Word, Word] => Array.isArray(target);
const refuse =
    (offset: number) =>
    <A>(outcome: Result.Result<A, Refused>): Effect.Effect<A, Rejected> =>
        outcome.pipe(
            Result.mapError((refused): Rejected => ({ _tag: 'Rejected', ...refused, offset })),
            Effect.fromResult,
        );
const insert = (at: number, fragment: Fragment): Change => ({ start: at, end: at, fragment });
const contentOf = (content: Replacement): Result.Result<{ readonly held: Content; readonly spelled: readonly Option.Option<string>[] }, Refused> =>
    content instanceof Script
        ? Option.filter(Array.head(content.tree.syntax.stmts), (stmt) => content.tree.syntax.stmts.length === 1 && stmt.redirs.length === 0 && stmt.comments.length === 0 && !stmt.background && !stmt.negated && !stmt.coprocess).pipe(
              Option.flatMap(({ cmd }) => (cmd?.type === 'CallExpr' && cmd.assigns.length === 0 && Array.isReadonlyArrayNonEmpty(cmd.args) ? Option.some(cmd.args) : Option.none())),
              Option.match({
                  onNone: () => Result.fail(positionError()),
                  onSome: (words) => Result.succeed({ held: Content.Source({ fragment: sliceFragment(content, content.tree.located(Array.headNonEmpty(words).start), content.tree.located(Array.lastNonEmpty(words).end)), command: true }), spelled: words.map((word) => content.text(word)) }),
              }),
          )
        : Result.succeed({ held: Content.Words({ words: content, listed: content.length !== 1 }), spelled: content.map((word) => Option.some(reveal(word))) });
const group = (script: Script, list: boolean): Fragment => {
    const { tree } = script;
    const lined = tree.heredocs.length > 0 || tree.has('Comment');
    const single = Option.filter(Array.head(tree.syntax.stmts), (stmt) => tree.syntax.stmts.length === 1 && !lined && !stmt.background && !stmt.coprocess && (list || (!stmt.negated && stmt.cmd?.type !== 'BinaryCmd')));
    const closed = Option.exists(Array.last(tree.syntax.stmts), (last) => last.background || last.semicolon.line > 0);
    const closing = closed ? ' }' : '; }';
    return Option.match(single, {
        onSome: (stmt) => sliceFragment(script, tree.start(stmt), tree.body(stmt)),
        onNone: () => (lined ? wrapFragment(script, '{ ', '\n}') : wrapFragment(sliceFragment(script, 0, script.source.trimEnd().length), '{ ', closing)),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Editor };
