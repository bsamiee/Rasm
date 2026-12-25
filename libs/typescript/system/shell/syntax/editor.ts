import { Array, Data, Effect, Function, Match, Number, Option, Order, pipe, Predicate, Record, Redacted, Result, String, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { type Assign, BinCmdOperator, BinTestOperator, type Lit, type Node, type Redirect, RedirOperator, type SglQuoted, type Stmt, UnTestOperator, type Word, type WordPart } from 'sh-syntax';
import { Arguments } from '#/analysis/arguments';
import { ShellError } from '#/errors';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Scope } from '#/evaluation/scope';
import type { Usage } from '#/programs/usage';
import type { Dialect } from '#/syntax/dialect';
import { Script } from '#/syntax/script';
import { Tree } from '#/syntax/tree';

// --- [VALUES] --------------------------------------------------------------------------

const emptiable: ReadonlySet<Node['type']> = new Set(['File', 'CmdSubst', 'ProcSubst', 'CaseItem']);
const evaluators: ReadonlySet<number> = new Set([BinTestOperator.TsEql, BinTestOperator.TsNeq, BinTestOperator.TsLeq, BinTestOperator.TsGeq, BinTestOperator.TsLss, BinTestOperator.TsGtr, UnTestOperator.TsVarSet, UnTestOperator.TsRefVar]);
const controlOperators = Record.map({ ';': { separates: true, pipes: false }, '&': { separates: true, pipes: false }, '&&': { separates: false, pipes: false }, '||': { separates: false, pipes: false }, '|': { separates: false, pipes: true }, '|&': { separates: false, pipes: true } }, (operator, token) => ({
    ...operator,
    text: `${token === ';' ? '' : ' '}${token} `,
}));
const escaping = (set: string) => ({ escapes: true, units: new RegExp(globalThis.String.raw`\\\n|\\(?<escaped>[${set}])|(?<plain>[\s\S])`, 'gu'), write: String.replaceAll(new RegExp(`[${set}]`, 'gu'), globalThis.String.raw`\$&`) });
const verbatim = { escapes: false, units: /(?<plain>[\s\S])/gv };
const styles = { Unquoted: escaping(globalThis.String.raw`\s\S`), Double: escaping('$`"\\\\'), Heredoc: escaping('$`\\\\'), Single: { ...verbatim, write: String.replaceAll("'", globalThis.String.raw`'\''`) }, Verbatim: { ...verbatim, write: Function.identity<string> } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type ControlOperator = keyof typeof controlOperators;
type Refusal = Extract<ShellError['reason'], { readonly _tag: 'Interpolation' }>['kind'] & Extract<ShellError['reason'], { readonly _tag: 'Edit' }>['kind'];
type Refused = { readonly kind: Refusal; readonly cause?: unknown };
type Fragment = Pick<Script, 'source' | 'redacted'>;
type Replacement = Script | Array.NonEmptyReadonlyArray<CommandLine.Word>;
type Expression = CommandLine.TemplateExpression | Word | WordPart;
type Programs = (program: string) => Effect.Effect<Option.Option<Usage>, ShellError>;
type Change = { readonly start: number; readonly end: number; readonly fragment: Fragment };
type Edit = Effect.Effect<Array.NonEmptyReadonlyArray<Change>, ShellError>;
type Unit = Pick<Change, 'start' | 'end'> & { readonly container: Lit | SglQuoted; readonly text: string };
type Quoting = { readonly style: keyof typeof styles; readonly whole: boolean; readonly command: boolean };
type Texts = (word: Word) => readonly Option.Option<string>[];
type Content = Data.TaggedEnum<{ Words: { readonly words: readonly CommandLine.Word[]; readonly listed: boolean }; Source: { readonly fragment: Fragment; readonly command: boolean } }>;
const Content = Data.taggedEnum<Content>();

class Editor {
    readonly script: Script;
    readonly #programs: Programs;

    constructor(script: Script, programs: Programs) {
        this.script = script;
        this.#programs = programs;
    }

    static readonly interpolate = Effect.fnUntraced(function* (at: { readonly read: (source: string) => Effect.Effect<Script, ShellError>; readonly programs: Programs; readonly origin: Option.Option<Script> }, strings: TemplateStringsArray, expressions: readonly Expression[]): Effect.fn.Return<Fragment, ShellError> {
        const invalid = strings.findIndex(Predicate.isUndefined);
        yield* invalid === -1 ? Effect.void : ShellError.of({ _tag: 'Interpolation', expression: invalid, kind: 'Escape' }, `text ${invalid}`);
        const base = unusedIn(strings);
        const marks = new RegExp(globalThis.String.raw`\+${base}(?<expression>\d+)_`, 'gu');
        const marked = strings.reduce((written, part, order) => `${written}+${base}${order - 1}_${part}`);
        const script = yield* Effect.catchReason(at.read(marked), 'ShellError', 'Syntax', (reason, error) => ShellError.of({ ...reason, offset: Option.map(reason.offset, (found) => marked.slice(0, found).replaceAll(marks, '').length) }, error.subject, error.cause));
        const contents = expressions.map((expression) => contentOf(expression, at.origin));
        const raw = contents.map(Result.match({ onFailure: () => [''], onSuccess: Content.$match({ Words: ({ words }) => words.map(reveal), Source: ({ fragment }) => [fragment.source] }) }));
        const texts: Texts = (word) =>
            Option.match(script.expand(word).text, {
                onNone: () => [Option.none()],
                onSome: (written) => {
                    const [only, ...others] = written.matchAll(marks);
                    return only !== undefined && others.length === 0 && only[0] === written ? (raw[expressionOf(only)] ?? []).map(Option.some) : [Option.some(written.replaceAll(marks, (_, expression: string) => raw[Number.Number(expression)]?.join(' ') ?? ''))];
                },
            });
        const editor = new Editor(script, at.programs);
        const leaves = [...script.tree.nodes('Lit'), ...script.tree.nodes('SglQuoted')];
        const sites = marked
            .matchAll(marks)
            .map((found) => ({ expression: expressionOf(found), start: found.index, end: found.index + found[0].length }))
            .map((site) => ({ ...site, leaf: leaves.filter((leaf) => script.tree.start(leaf) <= site.start && site.end <= script.tree.sourceIndex(leaf.end)) }))
            .toArray();
        const refuse = (expression: number) => Effect.mapError(({ kind, cause }: Refused) => ShellError.of({ _tag: 'Interpolation', expression, kind }, `expression ${expression}`, cause));
        const changes = yield* Effect.forEach(sites, ({ expression, start, end, leaf: [leaf] }) => {
            const quoting = leaf === undefined ? Effect.succeedNone : editor.#quoting(leaf, [start, end], texts);
            const content = contents[expression] ?? Result.fail<Refused>({ kind: 'Value' });
            return Effect.flatMap(quoting, (held) =>
                content.pipe(
                    Result.flatMap((written) => quote(held, written, script.dialect)),
                    Result.map((fragment) => ({ start, end, fragment })),
                    Effect.fromResult,
                    refuse(expression),
                ),
            );
        });
        yield* Effect.forEach(sites, ({ expression, leaf: [leaf] }) => editor.#kept(leaf === undefined ? [] : script.tree.path(leaf), changes).pipe(Effect.fromResult, refuse(expression)), { discard: true });
        return splice({ source: marked, redacted: [] }, changes);
    });

    // --- [WORDS]

    replace(target: Word | WordPart | readonly [Word, Word], content: Replacement): Edit {
        const { tree } = this.script;
        const [first, last] = spanOf(target);
        const start = tree.start(first);
        const end = tree.end(last);
        const from = tree.links.get(first);
        const to = tree.links.get(last);
        const isRun = from !== undefined && from.parent !== null && (first === last || (from.parent === to?.parent && from.prop === to.prop && from.index !== null && to.index !== null && from.index <= to.index));
        return Effect.gen({ self: this }, function* () {
            const { held, spelled } = yield* this.#refuse(first, isRun ? replacementOf(content) : misplaced);
            const around = (word: Word) => (tree.start(word) > start && tree.end(word) <= end ? [] : [this.script.expand(word).text]);
            const quoting = yield* this.#quoting(first, [start, end], (word) => (word === first ? spelled : around(word)));
            const redirects = this.#statement(first)
                .flatMap(({ redirs }) => redirs)
                .filter((redirect) => tree.start(redirect) > start && tree.start(redirect) < end);
            const crossed = redirects.map((redirect) => wrap(slice(this.script, tree.start(redirect), tree.visibleEnd(redirect)), ' ', ''));
            const changes = Result.flatMap(quote(quoting, held, this.script.dialect), (fragment) => this.#kept(tree.path(first), [{ start, end, fragment: join([fragment, ...crossed]) }]));
            return yield* this.#refuse(first, changes);
        });
    }

    before(word: Word, content: Replacement): Edit {
        return this.#beside(word, content, true);
    }

    after(word: Word, content: Replacement): Edit {
        return this.#beside(word, content, false);
    }

    assign(stmt: Stmt, name: string, value: CommandLine.Word): Edit {
        const { tree, dialect } = this.script;
        const [head] = stmt.cmd?.type === 'CallExpr' ? stmt.cmd.args : [];
        const written = Result.flatMap(Scope.identifier.test(name) ? Result.succeed(name) : Result.fail<Refused>({ kind: 'Value' }), () => quote(Option.some({ style: 'Unquoted', whole: false, command: false }), Content.Words({ words: [value], listed: false }), dialect));
        return this.#refuse(stmt, head === undefined ? misplaced : Result.flatMap(written, (fragment) => this.#kept(tree.path(head).slice(0, -1), [insert(tree.start(head), wrap(fragment, `${name}=`, ' '))])));
    }

    #beside(word: Word, content: Replacement, isBefore: boolean): Edit {
        const { tree, dialect } = this.script;
        const at = isBefore ? tree.start(word) : tree.end(word);
        return Effect.gen({ self: this }, function* () {
            const { held, spelled } = yield* this.#refuse(word, replacementOf(content));
            const own = this.script.expand(word).text;
            const quoting = yield* this.#quoting(word, [tree.start(word), tree.end(word)], (near) => (near === word ? [...(isBefore ? spelled : []), own, ...(isBefore ? [] : spelled)] : [this.script.expand(near).text]));
            const written = quote(
                Option.filter(quoting, ({ whole }) => whole),
                held,
                dialect,
            );
            return yield* this.#refuse(
                word,
                Result.flatMap(written, (fragment) => this.#kept(tree.path(word).slice(0, -1), [insert(at, isBefore ? wrap(fragment, '', ' ') : wrap(fragment, ' ', ''))])),
            );
        });
    }

    #quoting(node: Word | WordPart, range: readonly [from: number, to: number], texts: Texts): Effect.Effect<Option.Option<Quoting>, ShellError> {
        return Effect.map(evaluated(this.script, this.#programs, texts, node), (isCode) => (isCode ? Option.none() : quotingAt(this.script, node, range)));
    }

    #kept<const A extends readonly Change[]>(path: ReturnType<Script['tree']['path']>, changes: A): Result.Result<A, Refused> {
        const broken = Array.findFirst(path, ({ node }) => (node.type === 'Word' ? breaks(this.script, node, changes) : Option.none()));
        return Option.match(broken, { onNone: () => Result.succeed(changes), onSome: (kind) => Result.fail({ kind }) });
    }

    #refuse<A>(node: Node, outcome: Result.Result<A, Refused>): Effect.Effect<A, ShellError> {
        const offset = this.script.tree.start(node);
        return outcome.pipe(
            Effect.fromResult,
            Effect.mapError(({ kind, cause }) => ShellError.of({ _tag: 'Edit', offset, kind }, `edit at ${offset}`, cause)),
        );
    }

    #statement(node: Node): readonly Stmt[] {
        return this.script.tree
            .path(node)
            .flatMap((link) => (link.node.type === 'Stmt' && link.node !== node ? [link.node] : []))
            .slice(-1);
    }

    // --- [COMMANDS]

    remove(target: Word | readonly [Word, Word] | Redirect | Stmt | Assign): Edit {
        return isSpan(target) || target.type !== 'Stmt' ? this.#excise(target) : this.#drop(target);
    }

    replaceCommand(stmt: Stmt, script: Script): Edit {
        const { tree } = this.script;
        const start = tree.start(stmt);
        const end = tree.bodyEnd(stmt);
        return this.#place(stmt, [{ start, end, fragment: group(script, Option.isSome(tree.siblings(stmt))) }, ...this.#bodies(stmt, end)], [start]);
    }

    precede(script: Script, operator: ControlOperator, stmt: Stmt): Edit {
        return this.#join(stmt, operator, script, true);
    }

    follow(stmt: Stmt, operator: ControlOperator, script: Script): Edit {
        return this.#join(stmt, operator, script, false);
    }

    #join(stmt: Stmt, operator: ControlOperator, script: Script, isBefore: boolean): Edit {
        const { tree } = this.script;
        const { text, separates, pipes } = controlOperators[operator];
        const isList = stmt.cmd?.type === 'BinaryCmd' && (stmt.cmd.op === BinCmdOperator.AndStmt || stmt.cmd.op === BinCmdOperator.OrStmt);
        const isDetached = !isBefore && separates && Tree.isAsynchronous(stmt);
        const [opened, closed] = (pipes && stmt.negated) || (isList && (isBefore ? !separates : pipes)) ? ['{ ', '; }'] : ['', ''];
        const [opening, closing] = pipes || Option.isSome(tree.siblings(stmt)) ? ['', ''] : ['{ ', '; }'];
        const fragment = group(script, separates);
        const before = isBefore ? wrap(fragment, opening, `${text}${opened}`) : textOf(`${opening}${opened}`);
        const after = isBefore ? textOf(`${closed}${closing}`) : wrap(fragment, `${closed}${isDetached ? ' ' : text}`, isDetached ? ';' : closing);
        const head = insert(tree.start(stmt), before);
        const tail = insert(isDetached ? tree.visibleEnd(stmt) : tree.bodyEnd(stmt), after);
        const others = [isBefore ? tail : head].filter((change) => change.fragment.source !== '');
        const changes = isBefore ? Array.prepend(others, head) : Array.append(others, tail);
        return this.#place(stmt, changes, changes.map(Struct.get('start')));
    }

    #bodies(node: Node, after: number): readonly Change[] {
        const { tree, source } = this.script;
        return tree.heredocs.flatMap(({ start, hdoc }) => {
            const [from, to] = hdoc === null ? [-1, -1] : [tree.start(hdoc), tree.sourceIndex(hdoc.end)];
            return start >= node.start && tree.sourceIndex(start) < tree.visibleEnd(node) && from >= after ? [{ start: from, end: to + (source[to] === '\n' ? 1 : 0), fragment: textOf('') }] : [];
        });
    }

    #place(stmt: Stmt, changes: Array.NonEmptyReadonlyArray<Change>, points: readonly number[]): Edit {
        const { tree } = this.script;
        const isJoined = Option.isSome(tree.siblings(stmt)) || Option.exists(tree.parent(stmt), ({ type }) => type === 'BinaryCmd');
        const isPending = changes.some(({ fragment }) => fragment.source.includes('\n')) && points.some((point) => tree.heredocs.some(({ start, hdoc }) => tree.sourceIndex(start) < point && hdoc !== null && tree.start(hdoc) > point));
        return this.#refuse(stmt, isJoined && !isPending ? Result.succeed(changes) : misplaced);
    }

    #excise(target: Word | readonly [Word, Word] | Redirect | Assign): Edit {
        const { tree } = this.script;
        const [first, last] = spanOf(target);
        const [{ cmd, redirs } = { cmd: null, redirs: [] }] = this.#statement(first);
        const args = cmd?.type === 'CallExpr' ? cmd.args : [];
        const elements: readonly Node[] = Array.sortWith([...(cmd?.type === 'CallExpr' ? [...cmd.assigns, ...cmd.args] : Array.fromNullishOr(cmd)), ...redirs], Struct.get('start'), Number.Order);
        const from = elements.indexOf(first);
        const to = elements.indexOf(last);
        const removed = elements.slice(from, to + 1);
        const remaining = args.filter((word) => !removed.includes(word));
        const isRun = !isSpan(target) || removed.every((node) => node.type === 'Word');
        const isRemovable = from !== -1 && from <= to && isRun && elements.length > removed.length && (args.length === 0 || remaining.length > 0);
        const before = elements[from - 1];
        const after = elements[to + 1];
        const start = before === undefined ? tree.start(first) : tree.visibleEnd(before);
        const end = before === undefined && after !== undefined ? tree.start(after) : tree.visibleEnd(last);
        const respelled = Result.all(args[0] !== undefined && removed.includes(args[0]) ? remaining.slice(0, 1).map((word) => this.#asCommand(word)) : []);
        return this.#refuse(first, isRemovable ? Result.map(respelled, (words): Array.NonEmptyReadonlyArray<Change> => [{ start, end, fragment: textOf('') }, ...words.flat(), ...removed.flatMap((node) => this.#bodies(node, end))]) : misplaced);
    }

    #asCommand(word: Word): Result.Result<readonly Change[], Refused> {
        const { tree, dialect } = this.script;
        const [head] = word.parts;
        const isStatic = (part: WordPart): boolean => part.type === 'SglQuoted' || (part.type === 'Lit' && !part.value.startsWith('~')) || (part.type === 'DblQuoted' && part.parts.every(isStatic));
        const respell = (text: string) => Result.map(quote(Option.some({ style: 'Unquoted', whole: true, command: true }), Content.Words({ words: [text], listed: true }), dialect), (fragment) => [{ start: tree.start(word), end: tree.end(word), fragment }]);
        return Option.match(word.parts.every(isStatic) ? this.script.expand(word).text : Option.none(), { onNone: () => (head?.type === 'Lit' && Scope.assignment.test(head.value) ? misplaced : Result.succeed([])), onSome: respell });
    }

    #drop(stmt: Stmt): Edit {
        const { tree, source } = this.script;
        const { parent = null, prop = null } = tree.links.get(stmt) ?? {};
        const start = tree.start(stmt);
        const end = tree.visibleEnd(stmt);
        const cut = (low: number, high: number, text = '') => Result.succeed<Array.NonEmptyReadonlyArray<Change>>([{ start: low, end: high, fragment: textOf(text) }, ...this.#bodies(stmt, high)]);
        const listed = tree.siblings(stmt);
        const [from, to] = stmt.comments.reduce<readonly [number, number]>(([low, high], comment) => [Math.min(low, tree.start(comment)), Math.max(high, tree.sourceIndex(comment.end))], [start, end]);
        const opening = source.slice(0, from).lastIndexOf('\n') + 1;
        const newline = source.indexOf('\n', to);
        const closing = newline === -1 ? source.length : newline;
        const all = Option.getOrElse(listed, Array.empty<Stmt>);
        const adjoins = (low: number, high: number) => !source.slice(low, high).includes('\n');
        const next = Array.get(all, all.indexOf(stmt) + 1).pipe(
            Option.map((held) => tree.start(held)),
            Option.filter((found) => adjoins(to, found)),
        );
        const previous = Array.get(all, all.indexOf(stmt) - 1).pipe(
            Option.map((held) => tree.visibleEnd(held)),
            Option.filter((found) => adjoins(found, from)),
        );
        const isOwned = source.slice(opening, from).trim() === '' && source.slice(to, closing).trim() === '';
        const change = Match.value({ parent, prop, listed: Option.isSome(listed), sole: all.length === 1, filled: !emptiable.has(parent?.type ?? 'File'), owned: isOwned }).pipe(
            Match.withReturnType<Result.Result<Array.NonEmptyReadonlyArray<Change>, Refused>>(),
            Match.when({ parent: { type: 'BinaryCmd' }, prop: 'x' }, (link) => cut(start, link.parent.y === null ? end : tree.start(link.parent.y))),
            Match.when({ parent: { type: 'BinaryCmd' }, prop: 'y' }, (link) => cut(link.parent.x === null ? start : tree.visibleEnd(link.parent.x), end)),
            Match.whenOr({ listed: false }, { sole: true, parent: { type: 'WhileClause' }, prop: 'cond' }, () => misplaced),
            Match.when({ sole: true, filled: true }, () => cut(start, tree.bodyEnd(stmt), ':')),
            Match.when({ owned: true }, () => cut(opening, Math.min(closing + 1, source.length))),
            Match.orElse(() =>
                cut(
                    Option.isSome(next) ? from : Option.getOrElse(previous, () => from),
                    Option.getOrElse(next, () => to),
                ),
            ),
        );
        return this.#refuse(stmt, change);
    }

    // --- [NESTING]

    nested(word: Word, inner: Edit): Edit {
        const units = this.#units(word);
        const requoted = (changes: readonly Change[]) =>
            units.pipe(
                Result.fromOption((): Refused => ({ kind: 'Position' })),
                Result.flatMap((held) => Result.all(changes.map((change) => this.#requote(word, held, change)))),
            );
        return Effect.flatMap(inner, (changes) =>
            this.#refuse(
                word,
                Result.flatMap(requoted(changes), (outer) => Array.match(outer.flat(), { onEmpty: () => misplaced, onNonEmpty: (held) => Result.succeed(held) })),
            ),
        );
    }

    #units(word: Word): Option.Option<readonly Unit[]> {
        const { tree, source } = this.script;
        const strips = Option.exists(tree.heredoc(word), (heredoc) => heredoc.strips);
        const containers = Option.all(word.parts.flatMap((part) => (part.type === 'DblQuoted' ? part.parts : [part])).map((part) => (part.type === 'Lit' || part.type === 'SglQuoted' ? Option.some(part) : Option.none())));
        const unitsIn = (container: Lit | SglQuoted) => {
            const origin = tree.start(container) + (container.type === 'SglQuoted' ? 1 : 0);
            return Option.map(quotingAt(this.script, container, [origin, origin]), ({ style }) =>
                Array.fromIterable(container.value.matchAll(styles[style].units)).map((found): Unit => ({ start: origin + found.index, end: origin + found.index + found[0].length, container, text: found.groups?.['escaped'] ?? found.groups?.['plain'] ?? '' })),
            );
        };
        return containers.pipe(
            Option.flatMap((held) => Option.all(held.map(unitsIn))),
            Option.map((found) => {
                const [, kept] = Array.mapAccum(found.flat(), true, (opening, unit) => (strips && opening && unit.text === '\t' ? [true, { ...unit, text: '' }] : [source[unit.end - 1] === '\n', unit]));
                return kept.flatMap((unit) => unit.text.split('').map((text) => ({ ...unit, text })));
            }),
        );
    }

    #requote(word: Word, units: readonly Unit[], { start, end, fragment }: Change): Result.Result<readonly Change[], Refused> {
        const { dialect } = this.script;
        const tail = Option.map(Array.last(units), (unit) => ({ point: unit.end, container: unit.container }));
        const anchor = Array.get(units, start).pipe(
            Option.map((unit) => ({ point: unit.start, container: unit.container })),
            Option.orElse(() => tail),
        );
        const cuts = pipe([0, ...fragment.redacted.flatMap((span) => [span.start, span.end]), fragment.source.length], Array.sort(Number.Order), Array.dedupe);
        const pieces = Array.window(cuts, 2).map(([from, to]) => {
            const { source, redacted } = slice(fragment, from, to);
            return redacted[0] === undefined ? source : Redacted.make(source, { label: redacted[0].shown.label });
        });
        return anchor.pipe(
            Result.fromOption((): Refused => ({ kind: 'Position' })),
            Result.flatMap(({ point, container }) => {
                const quoting = quotingAt(this.script, container, [point, point]);
                const covered = units.slice(start, end);
                const runs = Array.isReadonlyArrayNonEmpty(covered) ? Array.groupWith(covered, (left, right) => left.container === right.container) : [];
                return Result.flatMap(Result.all(pieces.map((piece) => quote(quoting, Content.Words({ words: [piece], listed: false }), dialect))), (written) =>
                    this.#kept(this.script.tree.path(word), runs.length === 0 ? [insert(point, join(written))] : runs.map((run, at): Change => ({ start: Array.headNonEmpty(run).start, end: Array.lastNonEmpty(run).end, fragment: at === 0 ? join(written) : textOf('') }))),
                );
            }),
        );
    }

    // --- [APPLICATION]

    apply(...edits: readonly Edit[]): Effect.Effect<Fragment, ShellError> {
        return Effect.flatMap(Effect.all(edits), (settled) => {
            const changes = pipe(
                settled.flat(),
                Array.dedupe,
                Array.sortWith(({ start, end }) => [start, end] as const, Order.Tuple([Number.Order, Number.Order])),
            );
            const overlap = Array.findFirst(Array.window(changes, 2), ([left, right]) => right.start < left.end);
            return Option.match(overlap, { onNone: () => Effect.succeed(splice(this.script, changes)), onSome: ([left, right]) => ShellError.of({ _tag: 'Edit', offset: right.start, kind: 'Overlap' }, `edits at ${left.start} and ${right.start}`) });
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const misplaced: Result.Result<never, Refused> = Result.fail({ kind: 'Position' });
const isSpan = (target: Node | readonly [Word, Word]): target is readonly [Word, Word] => Array.isArray(target);
const spanOf = <A extends Node>(target: A | readonly [Word, Word]): readonly [A | Word, A | Word] => (isSpan(target) ? target : [target, target]);

// --- [FRAGMENTS]

const textOf = (source: string, word: CommandLine.Word = source): Fragment => ({ source, redacted: Redacted.isRedacted(word) ? [{ start: 0, end: source.length, shown: word }] : [] });
const insert = (at: number, fragment: Fragment): Change => ({ start: at, end: at, fragment });
const slice = ({ source, redacted }: Fragment, start: number, end: number): Fragment => ({ source: source.slice(start, end), redacted: redacted.map((span) => ({ ...span, start: Math.max(span.start, start) - start, end: Math.min(span.end, end) - start })).filter((span) => span.start < span.end) });
const join = (fragments: readonly Fragment[]): Fragment => {
    const [, shifted] = Array.mapAccum(fragments, 0, (offset, { source, redacted }) => [offset + source.length, redacted.map((span) => ({ ...span, start: span.start + offset, end: span.end + offset }))]);
    return { source: fragments.map(Struct.get('source')).join(''), redacted: shifted.flat() };
};
const wrap = (fragment: Fragment, prefix: string, suffix: string): Fragment => join([textOf(prefix), fragment, textOf(suffix)]);
const splice = (text: Fragment, changes: readonly Change[]): Fragment => {
    const [rest, pieces] = Array.mapAccum(changes, 0, (at, { start, end, fragment }) => {
        const [hidden] = slice(text, start, end).redacted;
        const kept = hidden === undefined || fragment.redacted.length > 0 || fragment.source === '' ? fragment : { source: fragment.source, redacted: [{ start: 0, end: fragment.source.length, shown: hidden.shown }] };
        return [end, [slice(text, at, start), kept]];
    });
    return join([...pieces.flat(), slice(text, rest, text.source.length)]);
};
const group = (script: Script, isListed: boolean): Fragment => {
    const { tree, source } = script;
    const { stmts } = tree.syntax;
    const [only, ...others] = stmts;
    const isLined = tree.heredocs.length > 0 || tree.nodes('Comment').length > 0;
    const isSingle = only !== undefined && others.length === 0 && !isLined && !Tree.isAsynchronous(only) && !only.coprocess && (isListed || (!only.negated && only.cmd?.type !== 'BinaryCmd'));
    const isClosed = Option.exists(Array.last(stmts), (last) => Tree.isAsynchronous(last) || last.semicolon.line > 0);
    const block = isLined ? wrap(script, '{ ', '\n}') : wrap(slice(script, 0, source.trimEnd().length), '{ ', isClosed ? ' }' : '; }');
    return isSingle ? slice(script, tree.start(only), tree.bodyEnd(only)) : block;
};

// --- [CONTENT]

const reveal = (word: CommandLine.Word) => (Redacted.isRedacted(word) ? Redacted.value(word) : word);
const unusedIn = (strings: readonly string[], base = 'expression'): string => (strings.some(String.includes(base)) ? unusedIn(strings, `${base}_`) : base);
const expressionOf = ({ groups }: RegExpExecArray) => Number.Number(groups?.['expression']);
const contentOf = (expression: Expression, origin: Option.Option<Script>): Result.Result<Content, Refused> => {
    const splicing = (node: Word | WordPart) =>
        Option.flatMap(origin, (script) => {
            const { tree } = script;
            const path = tree.path(node);
            const held = path.at(node.type === 'Word' ? -1 : -2)?.node;
            const isQuoted = path.slice(0, -1).some((link) => link.node.type === 'CmdSubst' && link.node.backquotes);
            return held?.type === 'Word' && tree.role(held) === 'Argument' && !isQuoted ? Option.some(Content.Source({ fragment: slice(script, tree.start(node), tree.sourceIndex(node.end)), command: false })) : Option.none();
        });
    const words = (values: CommandLine.TemplateExpression) => Content.Words({ words: Array.ensure(values).map((item) => (Predicate.isString(item) || Redacted.isRedacted(item) ? item : `${item}`)), listed: Array.isArray(values) });
    return Predicate.hasProperty(expression, 'type') ? Result.fromOption(splicing(expression), () => ({ kind: 'Value' })) : Result.succeed(words(expression));
};
const replacementOf = (content: Replacement): Result.Result<{ readonly held: Content; readonly spelled: readonly Option.Option<string>[] }, Refused> => {
    const [stmt, ...others] = content instanceof Script ? content.tree.syntax.stmts : [];
    const isDetached = content instanceof Script && stmt !== undefined && Tree.isAsynchronous(stmt);
    const isPlain = stmt !== undefined && others.length === 0 && stmt.redirs.length === 0 && stmt.comments.length === 0 && !isDetached && !stmt.negated && !stmt.coprocess;
    const args = isPlain && stmt.cmd?.type === 'CallExpr' && stmt.cmd.assigns.length === 0 ? stmt.cmd.args : [];
    const spliced = (script: Script) =>
        Array.match(args, {
            onEmpty: () => misplaced,
            onNonEmpty: (words) => Result.succeed({ held: Content.Source({ fragment: slice(script, script.tree.start(Array.headNonEmpty(words)), script.tree.sourceIndex(Array.lastNonEmpty(words).end)), command: true }), spelled: words.map((word) => script.expand(word).text) }),
        });
    return content instanceof Script ? spliced(content) : Result.succeed({ held: Content.Words({ words: content, listed: content.length !== 1 }), spelled: content.map((word) => Option.some(reveal(word))) });
};

// --- [QUOTING]

const quote = (quoting: Option.Option<Quoting>, content: Content, dialect: Dialect): Result.Result<Fragment, Refused> => {
    const isWhole = Option.exists(quoting, ({ whole }) => whole);
    const isCommand = Option.exists(quoting, ({ command }) => command);
    const write = (words: readonly CommandLine.Word[]) => {
        const quoted = Result.mapError(Result.all(words.map((word, at) => (isCommand && at === 0 ? CommandLine.join([word]) : CommandLine.quote(word)))), (cause): Refused => ({ kind: 'Value', cause }));
        return Result.flatMap(quoted, (spelled) =>
            Option.match(quoting, {
                onNone: () => misplaced,
                onSome: ({ style }) => {
                    const texts = words.map(reveal);
                    const bare = Array.zipWith(spelled, texts, (written, text) => written === text).map((isBare, at) => (isBare && (!isWhole || Option.isSome(dialect.alias(texts[at] ?? '', isCommand && at === 0))) ? `'${texts[at] ?? ''}'` : (spelled[at] ?? '')));
                    return Result.succeed(join(Array.intersperse(Array.zipWith(style === 'Unquoted' ? bare : texts.map(styles[style].write), words, textOf), textOf(' '))));
                },
            }),
        );
    };
    return Content.$match(content, { Source: ({ fragment, command }) => (isWhole && (command || !isCommand) ? Result.succeed(fragment) : misplaced), Words: ({ words, listed }) => Result.flatMap(write(words), (fragment) => (listed && !isWhole ? misplaced : Result.succeed(fragment))) });
};
const quotingAt = ({ tree, dialect, source }: Script, node: Word | WordPart, [from, to]: readonly [number, number]): Option.Option<Quoting> => {
    const path = tree.path(node);
    const parent = path.at(-2)?.node;
    const leaf = path.at(-1)?.node;
    const link = Array.findLast(path, (held) => (held.node.type === 'Word' && held.parent !== null ? Option.some({ word: held.node, parent: held.parent, prop: held.prop, index: held.index }) : Option.none()));
    const shape = (word: Word, low: number, high: number) =>
        word.parts
            .map((part) => {
                const start = Math.max(tree.start(part), low);
                const end = Math.min(tree.end(part), high);
                const text = part.type === 'Lit' ? source.slice(start, end) : '\u0001';
                return start < end ? text : '';
            })
            .join('');
    const around = Option.map(link, ({ word }) => [shape(word, tree.start(word), from), shape(word, to, tree.end(word))] as const);
    const isWhole = Option.exists(around, ([before, after]) => before === '' && after === '');
    const isBraced = !dialect.options.literalBraces && Option.exists(around, ([before, after]) => /\{[^,\{\}]*$/v.test(before) && /^[^,\{\}]*\}/v.test(after));
    const isEscaped = Option.exists(link, ({ word }) => /(?<!\\)(?:\\\\)*[$\\]$/v.test(source.slice(tree.start(word), from)));
    const isRefused = (leaf?.type === 'SglQuoted' && leaf.dollar) || (leaf?.type === 'Lit' && parent?.type !== 'Word' && parent?.type !== 'DblQuoted') || path.some((held) => held.node.type === 'CmdSubst' && held.node.backquotes);
    const inner = leaf?.type === 'SglQuoted' ? ('Single' as const) : ('Unquoted' as const);
    const style = leaf?.type === 'DblQuoted' || parent?.type === 'DblQuoted' ? ('Double' as const) : inner;
    const placed = Option.flatMap(link, (held) =>
        Match.value(held).pipe(
            Match.withReturnType<Option.Option<Quoting>>(),
            Match.when({ parent: { type: 'Redirect' }, prop: 'hdoc' }, () => Option.map(tree.heredoc(held.word), ({ expands }) => ({ style: expands ? 'Heredoc' : 'Verbatim', whole: false, command: false }))),
            Match.when({ parent: { type: 'Redirect', op: Match.is(RedirOperator.Hdoc, RedirOperator.DashHdoc) } }, () => Option.none()),
            Match.when({ parent: { type: Match.is('CallExpr', 'WordIter', 'ArrayElem') }, prop: Match.is('args', 'items', 'value') }, () => Option.some({ style, whole: isWhole && style === 'Unquoted', command: isWhole && style === 'Unquoted' && held.parent.type === 'CallExpr' && held.index === 0 })),
            Match.when({ parent: { type: 'Assign', naked: false }, prop: 'value' }, () => Option.some({ style, whole: false, command: false })),
            Match.when({ parent: { type: Match.is('BinaryTest', 'UnaryTest'), op: (op: number) => evaluators.has(op) } }, () => Option.none()),
            Match.when({ parent: { type: 'BinaryTest', op: BinTestOperator.TsReMatch }, prop: 'y' }, () => (dialect.options.literalRegex ? Option.some({ style, whole: false, command: false }) : Option.none())),
            Match.when({ parent: { type: Match.is('Assign', 'WordIter', 'ArrayElem', 'RepeatClause', 'CoprocClause', 'ArithmExp', 'ArithmCmd', 'LetClause', 'CStyleLoop', 'BinaryArithm', 'UnaryArithm', 'ParenArithm', 'CallArithm', 'FlagsArithm', 'ParamExp') } }, () => Option.none()),
            Match.orElse(() => Option.some({ style, whole: false, command: false })),
        ),
    );
    return Option.filter(placed, (quoting) => !isRefused && !(styles[quoting.style].escapes && isEscaped) && !(quoting.style === 'Unquoted' && isBraced));
};
const breaks = (script: Script, word: Word, changes: readonly Change[]): Option.Option<Refusal> => {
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
    const isExposed = () =>
        dialect.quotesExpandingBraces(word.parts).some(({ quoted }) => {
            const { body, spans } = build(quoted);
            return spans.length > 0 && /,|\.\./v.test(body.slice(body.indexOf('{'), body.lastIndexOf('}') + 1));
        });
    return Option.match(tree.heredoc(word), {
        onNone: () => (isExposed() ? Option.some('Braces') : Option.none()),
        onSome: ({ redirect, strips }) => {
            const { body, spans } = build(word);
            const text = strips ? body.replace(/(?<=\n|^)\t+$/v, '') : body;
            const lines = new Set(Array.dropRight(text.split('\n'), 1).map((line) => (strips ? line.replace(/^\t+/v, '') : line)));
            const isTabbed = spans.some(([start, end]) => text.slice(start, end + 1).includes('\n\t') || (text[start] === '\t' && /^\t*$/v.test(text.slice(0, start).split('\n').at(-1) ?? '')));
            const delimiter = Option.flatMap(Option.fromNullOr(redirect.word), (closing) => script.expand(closing).text);
            const isClosed = tree.sourceIndex(word.end) === tree.end(word) || text === '' || text.endsWith('\n');
            return !isClosed || (strips && isTabbed) || !Option.exists(delimiter, (closing) => !lines.has(closing)) ? Option.some('Delimiter') : Option.none();
        },
    });
};

// --- [EVALUATION]

const spell = (text: Option.Option<string>, node: Option.Option<Word>) => Arguments.word({ field: Option.match(text, { onNone: () => Field.unknown(Origin.Unsupported()), onSome: Field.known }), exact: true, node });
const evaluates = Effect.fnUntraced(function* (programs: Programs, words: Parameters<typeof Arguments.parse>[1], target: Word): Effect.fn.Return<boolean, ShellError> {
    const program = Option.flatMap(Array.head(words), Struct.get('text'));
    const usage = yield* Option.match(program, { onNone: () => Effect.succeedNone, onSome: (name) => programs(name.slice(name.lastIndexOf('/') + 1)) });
    const { code, commands, flags } = Arguments.parse(usage, words, Field.known('/'));
    const holds = ({ node }: (typeof words)[number]) => Option.contains(node, target);
    const isAttached = flags.some(({ spelled, values }) => holds(spelled) && values.some((value) => code.includes(value)));
    return code.some(holds) || isAttached || Option.isSome(yield* Effect.findFirst(commands.filter(Array.some(holds)), (list) => evaluates(programs, list, target)));
});
const evaluated = Effect.fnUntraced(function* ({ tree }: Script, programs: Programs, texts: Texts, node: Node): Effect.fn.Return<boolean, ShellError> {
    const path = tree.path(node);
    const calls = Array.window(path, 2).flatMap(([{ node: outer }, inner], depth) => {
        const [target] = path.slice(depth + 1).flatMap((link) => (link.node.type === 'Word' ? [link.node] : []));
        const called = outer.type === 'CallExpr' && inner.prop === 'args' ? outer.args.flatMap((word) => texts(word).map((text) => spell(text, Option.some(word)))) : [];
        const declared =
            outer.type === 'DeclClause' && inner.prop === 'args'
                ? [
                      spell(Option.fromNullishOr(outer.variant?.value), Option.none()),
                      ...outer.args.map(({ name, value }, at) =>
                          spell(
                              Option.fromNullOr(value).pipe(
                                  Option.flatMap((word) => Option.flatten(Array.head(texts(word)))),
                                  Option.map((text) => (name === null ? text : `${name.value}=${text}`)),
                              ),
                              Option.fromNullishOr(at === inner.index ? target : value),
                          ),
                      ),
                  ]
                : [];
        const words = [...called, ...declared];
        return target === undefined || words.length === 0 ? [] : [{ words, target }];
    });
    return Option.isSome(yield* Effect.findFirst(calls, ({ words, target }) => evaluates(programs, words, target)));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Editor };
