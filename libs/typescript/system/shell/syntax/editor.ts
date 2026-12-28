import { Array, Cache, Effect, Equal, Function, Iterable, Match, Number, Option, Order, Predicate, Redacted, Result, String, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { type Assign, BinCmdOperator, type Lit, type Node, type Redirect, type SglQuoted, type Stmt, type Word, type WordPart } from 'sh-syntax';
import { Arguments } from '#/analysis/arguments';
import { CommandWord } from '#/analysis/command-word';
import { Invocation } from '#/analysis/invocation';
import { ShellError } from '#/errors';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Scope } from '#/evaluation/scope';
import type { Usage } from '#/programs/usage';
import type { Dialect } from '#/syntax/dialect';
import { Script } from '#/syntax/script';
import { Tree } from '#/syntax/tree';

// --- [VALUES] --------------------------------------------------------------------------

const typesAllowedEmpty: ReadonlySet<Node['type']> = new Set(['File', 'CmdSubst', 'ProcSubst', 'CaseItem']);

const escapedStyle = (set: string) => ({ escapes: true, units: new RegExp(globalThis.String.raw`\\\n|\\(?<escaped>[${set}])|(?<plain>[\s\S])`, 'gu'), write: String.replaceAll(new RegExp(`[${set}]`, 'gu'), globalThis.String.raw`\$&`) });
const verbatim = { escapes: false, units: /(?<plain>[\s\S])/gv };
const styles = { Unquoted: escapedStyle(globalThis.String.raw`\s\S`), Double: escapedStyle('$`"\\\\'), Heredoc: escapedStyle('$`\\\\'), Single: { ...verbatim, write: String.replaceAll("'", globalThis.String.raw`'\''`) }, VerbatimHeredoc: { ...verbatim, write: Function.identity<string> } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Fragment = Pick<Script, 'source' | 'redacted'>;
type Link = ReturnType<Tree['path']>[number];
type Quoting = { readonly style: keyof typeof styles; readonly placement: 'Part' | 'Argument' | 'Command' };
type Range = readonly [from: number, to: number];
type Refuse = (kind: Extract<ShellError['reason'], { readonly _tag: 'Interpolation' }>['kind'] & Extract<ShellError['reason'], { readonly _tag: 'Edit' }>['kind'], cause?: unknown) => ShellError;
type Replacement = Script | Array.NonEmptyReadonlyArray<CommandLine.Word>;
type Insertion = readonly [target: Word | Invocation, content: Replacement] | readonly [target: Stmt | Invocation, operator: ';' | '&' | '&&' | '||' | '|' | '|&', script: Script];
type Site = { readonly range: Range; readonly isNested: boolean; readonly inHeredoc: boolean; readonly refuse: Refuse };
type Host = { readonly assemble: (text: Fragment) => Effect.Effect<Script, ShellError>; readonly findUsage: (program: string) => Effect.Effect<Option.Option<Usage>, ShellError> };
type Change = { readonly start: number; readonly end: number; readonly fragment: Fragment; readonly sites: readonly Site[] };
type Changes = Result.Result<readonly Change[] | { readonly word: Word; readonly script: Script; readonly edit: Parameters<Script['edit']>[0] }, ShellError>;
type Unit = Pick<Change, 'start' | 'end'> & { readonly container: Lit | SglQuoted; readonly text: string };
type Content = CommandLine.TemplateExpression | Fragment;

class Edit {
    readonly #script: Script;
    readonly #changes: Changes;

    constructor(script: Script, changes: Changes) {
        this.#script = script;
        this.#changes = changes;
    }

    static resolve(script: Script, edits: readonly Edit[]) {
        return Result.all(
            edits.values().map((edit) =>
                Result.filterOrFail(
                    edit.#changes,
                    () => edit.#script === script,
                    (changes) => editAt('word' in changes ? edit.#script.tree.start(changes.word) : (changes[0]?.start ?? 0))('Position'),
                ),
            ),
        );
    }
}

class Editor {
    readonly #script: Script;

    private constructor(script: Script) {
        this.#script = script;
    }

    // --- [INTERPOLATION]

    static readonly interpolate = Effect.fnUntraced(function* (host: Host, origin: Option.Option<Script>, strings: TemplateStringsArray, expressions: readonly (CommandLine.TemplateExpression | Word | WordPart)[]): Effect.fn.Return<Script, ShellError> {
        const invalid = strings.findIndex(Predicate.isUndefined);
        yield* invalid === -1 ? Effect.void : ShellError.of({ _tag: 'Interpolation', expression: invalid, kind: 'Escape' }, `text ${invalid}`);
        const prefix = `+${unusedIn(strings)}`;
        const [head = '', ...tail] = strings;
        const [template, ranges] = Array.mapAccum(tail, head, (before, part, expression) => {
            const text = `${before}${prefix}${expression}_`;
            return [text + part, [before.length, text.length] as const];
        });
        const original = (offset: number) => ranges.reduce((result, [from, to]) => result - Number.clamp(offset - from, { minimum: 0, maximum: to - from }), offset);
        const script = yield* Effect.catchReason(host.assemble(textOf(template)), 'ShellError', 'Syntax', (reason, error) => ShellError.of({ ...reason, offset: Option.map(reason.offset, original) }, error.subject, error.cause));
        const { tree } = script;
        const leaves = tree.nodes('Lit', 'SglQuoted').map((node) => ({ node, start: tree.start(node), end: tree.end(node) }));
        const changes = ranges.map((range, expression) => {
            const refuse: Refuse = (kind, cause) => ShellError.of({ _tag: 'Interpolation', expression, kind }, `expression ${expression}`, cause);
            const leaf = Array.findFirst(leaves, ({ start, end, node }) => (start <= range[0] && range[1] <= end ? Option.some(node) : Option.none()));
            const content = Option.flatMap(Array.get(expressions, expression), (value) => contentOf(value, origin));
            return Result.flatMap(Result.all([Result.fromOption(leaf, () => refuse('Position')), Result.fromOption(content, () => refuse('Value'))]), ([node, replacement]) => place(script, node, range, replacement, refuse));
        });
        return yield* Editor.#settle(script, yield* Effect.fromResult(Result.all(changes)), host);
    });

    // --- [WORDS]

    replace(target: Word | WordPart | readonly [Word, Word] | Invocation, content: Replacement): Edit {
        const { tree } = this.#script;
        return this.#span(target, (first, last) => {
            const range: Range = first.type === 'SglQuoted' || first.type === 'DblQuoted' ? [tree.sourceIndex(first.left.offset) + (first.dollar ? 2 : 1), tree.sourceIndex(first.right.offset)] : [tree.start(first), tree.end(last)];
            const replacement = content instanceof Script || content.length !== 1 ? content : content[0];
            return Result.map(place(this.#script, first, range, replacement, editAt(tree.start(first))), (change) => {
                const crossed =
                    first === last
                        ? []
                        : (this.#statement(first)?.redirs ?? []).flatMap((redirect) => {
                              const start = tree.start(redirect);
                              return range[0] < start && start < range[1] ? [wrap(slice(this.#script, start, tree.visibleEnd(redirect)), ' ', '')] : [];
                          });
                return [crossed.length === 0 ? change : { ...change, fragment: join([change.fragment, ...crossed]) }];
            });
        });
    }

    before(...insertion: Insertion): Edit {
        return this.#insert('Before', insertion);
    }

    after(...insertion: Insertion): Edit {
        return this.#insert('After', insertion);
    }

    assign(target: Stmt | Invocation, name: string, value: CommandLine.Word): Edit {
        return this.#command(target, (stmt) => {
            const { tree, dialect } = this.#script;
            const refuse = editAt(tree.start(stmt));
            const head = stmt.cmd?.type === 'CallExpr' ? stmt.cmd.args[0] : undefined;
            const fragment = Scope.identifier.test(name) ? quote({ style: 'Unquoted', placement: 'Part' }, value, dialect, refuse) : Result.fail(refuse('Value'));
            return head === undefined ? Result.fail(refuse('Position')) : Result.map(fragment, (text) => Array.make(insert(tree.start(head), wrap(text, `${name}=`, ' '))));
        });
    }

    #insert(side: 'Before' | 'After', insertion: Insertion): Edit {
        const { tree } = this.#script;
        const isBefore = side === 'Before';
        return insertion.length === 2
            ? this.#span(insertion[0], (first, last) => {
                  const word = isBefore ? first : last;
                  const start = tree.start(word);
                  return Result.map(place(this.#script, word, [start, tree.end(word)], insertion[1], editAt(start), side), (change) => [change]);
              })
            : this.#command(insertion[0], (stmt, link) => {
                  const [, operator, script] = insertion;
                  const text = `${operator === ';' ? '' : ' '}${operator} `;
                  const separates = operator === ';' || operator === '&';
                  const pipes = operator === '|' || operator === '|&';
                  const isList = stmt.cmd?.type === 'BinaryCmd' && (stmt.cmd.op === BinCmdOperator.AndStmt || stmt.cmd.op === BinCmdOperator.OrStmt);
                  const isDetached = !isBefore && separates && Tree.isAsynchronous(stmt);
                  const [opened, closed] = (pipes && stmt.negated) || (isList && (isBefore ? !separates : pipes)) ? ['{ ', '; }'] : ['', ''];
                  const [opening, closing] = pipes || link.index !== null ? ['', ''] : ['{ ', '; }'];
                  const fragment = group(script, separates);
                  const before = isBefore ? wrap(fragment, opening, `${text}${opened}`) : textOf(`${opening}${opened}`);
                  const after = isBefore ? textOf(`${closed}${closing}`) : wrap(fragment, `${closed}${isDetached ? ' ' : text}`, isDetached ? ';' : closing);
                  const changes = [insert(tree.start(stmt), before), insert(isDetached ? tree.visibleEnd(stmt) : tree.bodyEnd(stmt), after)];
                  return this.#joinable(
                      stmt,
                      link,
                      changes.filter((change) => change.fragment.source !== ''),
                  );
              });
    }

    #span<A extends Node>(target: A | readonly [Word, Word] | Invocation, change: (first: A | Word, last: A | Word) => Changes): Edit {
        const { tree } = this.#script;
        const span: Option.Option<readonly [A | Word, A | Word]> = target instanceof Invocation ? target.span : Option.some(isSpan(target) ? target : [target, target]);
        const edit = Option.match(span, {
            onNone: () => Result.fail(editAt(tree.start(tree.syntax))('Position')),
            onSome: ([first, last]): Changes => {
                const from = tree.link(first);
                const to = first === last ? from : tree.link(last);
                const local = !(target instanceof Invocation) || target.script === this.#script;
                const adjacent = from !== undefined && from.parent !== null && (first === last || (from.parent === to?.parent && from.prop === to.prop && from.index !== null && to.index !== null && from.index <= to.index));
                return local && adjacent ? change(first, last) : Result.fail(editAt(tree.start(first))('Position'));
            },
        });
        return new Edit(this.#script, edit);
    }

    #statement(node: Node): Stmt | undefined {
        return this.#script.tree
            .path(node)
            .map(Struct.get('node'))
            .findLast((ancestor) => ancestor.type === 'Stmt');
    }

    // --- [COMMANDS]

    remove(target: Word | readonly [Word, Word] | Redirect | Stmt | Assign | Invocation): Edit {
        return target instanceof Invocation || (!isSpan(target) && target.type === 'Stmt') ? this.#command(target, (stmt, link) => this.#drop(stmt, link)) : this.#span(target, (first, last) => this.#excise(first, last));
    }

    replaceCommand(target: Stmt | Invocation, script: Script): Edit {
        const { tree } = this.#script;
        return this.#command(target, (stmt, link) => {
            const end = tree.bodyEnd(stmt);
            return this.#joinable(stmt, link, [replaceRange(tree.start(stmt), end, group(script, link.index !== null)), ...this.#bodies(stmt, end)]);
        });
    }

    #command(target: Stmt | Invocation, change: (stmt: Stmt, link: Link) => Changes): Edit {
        const stmt = target instanceof Invocation ? target.stmt : target;
        const link = this.#script.tree.link(stmt);
        return new Edit(this.#script, link === undefined || (target instanceof Invocation && target.script !== this.#script) ? Result.fail(editAt(this.#script.tree.start(stmt))('Position')) : change(stmt, link));
    }

    #bodyStart({ hdoc, closePos }: Redirect): number {
        const { tree, source } = this.#script;
        const start = hdoc?.start ?? (closePos.line > 0 ? closePos.offset : undefined);
        return start === undefined ? source.length : source.lastIndexOf('\n', tree.sourceIndex(start) - 1) + 1;
    }

    #bodies(node: Node, after: number): readonly Change[] {
        const { tree, source } = this.#script;
        const end = tree.visibleEnd(node);
        return tree.heredocs.flatMap((redirect) => {
            const { start, hdoc, closePos } = redirect;
            const from = this.#bodyStart(redirect);
            const to = closePos.line === 0 ? tree.sourceIndex(hdoc?.end ?? 0) : Option.match(String.indexOf(source, '\n', tree.sourceIndex(closePos.offset)), { onNone: () => source.length, onSome: (line) => line + 1 });
            return start >= node.start && tree.start(redirect) < end && from >= after && from < to ? [replaceRange(from, to)] : [];
        });
    }

    #joinable(stmt: Stmt, { index, parent }: Link, changes: readonly Change[]): Changes {
        const { tree } = this.#script;
        const pending = changes.some(({ fragment, start }) => fragment.source.includes('\n') && tree.heredocs.some((redirect) => tree.start(redirect) < start && start < this.#bodyStart(redirect)));
        return (index !== null || parent?.type === 'BinaryCmd') && !pending ? Result.succeed(changes) : Result.fail(editAt(tree.start(stmt))('Position'));
    }

    #excise(first: Word | Redirect | Assign, last: Word | Redirect | Assign): Changes {
        const { tree } = this.#script;
        const { cmd = null, redirs = [] } = this.#statement(first) ?? {};
        const args = cmd?.type === 'CallExpr' ? cmd.args : [];
        const elements: readonly Node[] = Array.sortWith([...(cmd?.type === 'CallExpr' ? [...cmd.assigns, ...cmd.args] : Array.fromNullishOr(cmd)), ...redirs], Struct.get('start'), Number.Order);
        const from = elements.indexOf(first);
        const to = elements.indexOf(last);
        const removed = elements.slice(from, to + 1);
        const removedNodes = new Set(removed);
        const remaining = args.filter((word) => !removedNodes.has(word));
        const isRun = first === last || removed.every((node) => node.type === 'Word');
        const isRemovable = from !== -1 && from <= to && isRun && elements.length > removed.length && (args.length === 0 || remaining.length > 0);
        const before = elements[from - 1];
        const after = elements[to + 1];
        const start = before === undefined ? tree.start(first) : tree.visibleEnd(before);
        const end = before === undefined && after !== undefined ? tree.start(after) : tree.visibleEnd(last);
        const [command] = args;
        const [next] = remaining;
        const quotedCommand = command !== undefined && next !== undefined && removedNodes.has(command) ? this.#asCommand(next) : Result.succeed([]);
        return isRemovable ? Result.map(quotedCommand, (words) => [replaceRange(start, end), ...words, ...removed.flatMap((node) => this.#bodies(node, end))]) : Result.fail(editAt(tree.start(first))('Position'));
    }

    #asCommand(word: Word): Result.Result<readonly Change[], ShellError> {
        const { tree, dialect } = this.#script;
        const refuse = editAt(tree.start(word));
        const [head] = word.parts;
        const isStatic = (part: WordPart): boolean => part.type === 'SglQuoted' || (part.type === 'Lit' && !part.value.startsWith('~')) || (part.type === 'DblQuoted' && part.parts.every(isStatic));
        const respell = (text: string) => Result.map(quote({ style: 'Unquoted', placement: 'Command' }, text, dialect, refuse), (fragment) => [replaceRange(tree.start(word), tree.end(word), fragment)]);
        return Option.match(word.parts.every(isStatic) ? this.#script.expand(word).text : Option.none(), { onNone: () => (head?.type === 'Lit' && Scope.assignment.test(head.value) ? Result.fail(refuse('Position')) : Result.succeed([])), onSome: respell });
    }

    #drop(stmt: Stmt, { parent, prop }: Link): Changes {
        const { tree, source } = this.#script;
        const start = tree.start(stmt);
        const end = tree.visibleEnd(stmt);
        const positionError: Changes = Result.fail(editAt(start)('Position'));
        const cut = (low: number, high: number, text = ''): Changes => Result.succeed([replaceRange(low, high, textOf(text)), ...this.#bodies(stmt, high)]);
        const siblings = tree.siblings(stmt);
        const all = Option.getOrElse(siblings, Array.empty<Stmt>);
        const index = all.indexOf(stmt);
        const [from, to] = stmt.comments.reduce<Range>(([low, high], comment) => [Math.min(low, tree.start(comment)), Math.max(high, tree.sourceIndex(comment.end))], [start, end]);
        const opening = source.slice(0, from).lastIndexOf('\n') + 1;
        const newline = source.indexOf('\n', to);
        const closing = newline === -1 ? source.length : newline;
        const adjoins = (low: number, high: number) => !source.slice(low, high).includes('\n');
        const next = Option.map(Array.get(all, index + 1), (after) => tree.start(after)).pipe(Option.filter((point) => adjoins(to, point)));
        const previous = Option.map(Array.get(all, index - 1), (before) => tree.visibleEnd(before)).pipe(Option.filter((point) => adjoins(point, from)));
        const isOwned = source.slice(opening, from).trim() === '' && source.slice(to, closing).trim() === '';
        return Match.value({ parent, prop, listed: Option.isSome(siblings), sole: all.length === 1, requiresStatement: !typesAllowedEmpty.has(parent?.type ?? 'File'), owned: isOwned }).pipe(
            Match.withReturnType<Changes>(),
            Match.when({ parent: { type: 'BinaryCmd' }, prop: 'x' }, (link) => cut(start, link.parent.y === null ? end : tree.start(link.parent.y))),
            Match.when({ parent: { type: 'BinaryCmd' }, prop: 'y' }, (link) => cut(link.parent.x === null ? start : tree.visibleEnd(link.parent.x), end)),
            Match.whenOr({ listed: false }, { sole: true, parent: { type: 'WhileClause' }, prop: 'cond' }, () => positionError),
            Match.when({ sole: true, requiresStatement: true }, () => cut(start, tree.bodyEnd(stmt), ':')),
            Match.when({ owned: true }, () => cut(opening, Math.min(closing + 1, source.length))),
            Match.orElse(() =>
                Option.match(next, {
                    onNone: () =>
                        cut(
                            Option.getOrElse(previous, () => from),
                            to,
                        ),
                    onSome: (high) => cut(from, high),
                }),
            ),
        );
    }

    // --- [NESTING]

    editNested(word: Word, script: Script, edit: Parameters<Script['edit']>[0]): Edit {
        return new Edit(this.#script, Result.succeed({ word, script, edit }));
    }

    static readonly #changes = Effect.fnUntraced(function* (script: Script, edits: Parameters<Script['edit']>[0]): Effect.fn.Return<readonly Change[], ShellError> {
        const editor = new Editor(script);
        const operations = yield* Effect.fromResult(Edit.resolve(script, edits(editor)));
        const [nested, direct] = Array.partition(operations, (entry) => ('word' in entry ? Result.succeed(entry) : Result.fail(entry)));
        const translated = yield* Effect.forEach(
            Map.groupBy(nested, Struct.get('word')),
            Effect.fnUntraced(function* ([word, entries]) {
                const inner = Array.getUnsafe(entries, 0).script;
                const refuse = editAt(script.tree.start(word));
                const local = script.tree.link(word) !== undefined && entries.every((entry) => entry.script === inner);
                const units = yield* (local ? editor.#units(word) : Option.none()).pipe(
                    Option.filter((decoded) => decoded.map(Struct.get('text')).join('') === inner.source),
                    Result.fromOption(() => refuse('Position')),
                    Effect.fromResult,
                );
                const changes = yield* Editor.#changes(inner, (inside) => entries.flatMap(({ edit }) => edit(inside)));
                yield* inner.edit(() => [new Edit(inner, Result.succeed(changes))]);
                const replacements = yield* Effect.fromResult(Result.all(changes.map((change) => editor.#requote(word, units, change))));
                return replacements.flat();
            }),
        );
        return [...direct.flat(), ...translated.flat()];
    });

    #units(word: Word): Option.Option<readonly Unit[]> {
        const { tree, source } = this.#script;
        const strips = Option.exists(tree.heredoc(word), (heredoc) => heredoc.strips);
        const containers = Option.all(Tree.unquoted(word).map((part) => (part.type === 'Lit' || part.type === 'SglQuoted' ? Option.some(part) : Option.none())));
        const unitsIn = (container: Lit | SglQuoted) => {
            const origin = tree.start(container) + (container.type === 'SglQuoted' ? 1 : 0);
            return Option.map(quotingAt(this.#script, tree.path(container), [origin, origin]), ({ style }) =>
                Array.fromIterable(container.value.matchAll(styles[style].units)).map((match): Unit => ({ start: origin + match.index, end: origin + match.index + match[0].length, container, text: match.groups?.['escaped'] ?? match.groups?.['plain'] ?? '' })),
            );
        };
        const groups = Option.flatMap(containers, (parts) => Option.all(parts.map(unitsIn)));
        return Option.map(groups, (parts) => {
            const units = parts.flat();
            const visible = strips ? Array.mapAccum(units, true, (opening, unit) => (opening && unit.text === '\t' ? [true, { ...unit, text: '' }] : [source[unit.end - 1] === '\n', unit]))[1] : units;
            return visible.flatMap((unit) => (unit.text.length === 1 ? [unit] : unit.text.split('').map((text) => ({ ...unit, text }))));
        });
    }

    #requote(word: Word, units: readonly Unit[], { start, end, fragment }: Change): Result.Result<readonly Change[], ShellError> {
        const script = this.#script;
        const refuse = editAt(script.tree.start(word));
        const anchor = start === units.length && end === start ? Option.map(Array.last(units), (unit) => ({ ...unit, start: unit.end })) : Array.get(units, start);
        return Result.gen(function* () {
            const unit = yield* Result.fromOption(anchor, () => refuse('Position'));
            const { source, redacted } = fragment;
            const [cursor, spans] = Array.mapAccum(redacted, 0, (offset, span) => [span.end, [source.slice(offset, span.start), Redacted.make(source.slice(span.start, span.end), { label: span.secret.label })]]);
            const pieces = [...spans.flat(), source.slice(cursor)].filter((piece) => piece !== '');
            const change = yield* place(script, unit.container, [unit.start, unit.start], { pieces }, refuse);
            const runs = Iterable.groupWith(units.slice(start, end), (left, right) => left.container === right.container);
            const [first, ...rest] = Iterable.map(runs, (run) => replaceRange(Array.headNonEmpty(run).start, Array.lastNonEmpty(run).end));
            return [{ ...change, end: first?.end ?? unit.start }, ...rest];
        });
    }

    // --- [APPLICATION]

    static apply(script: Script, edits: (editor: Editor) => readonly Edit[], host: Host): Effect.Effect<Script, ShellError> {
        return Effect.flatMap(Editor.#changes(script, edits), (changes) => Editor.#settle(script, changes, host));
    }

    static readonly #settle = Effect.fnUntraced(function* (text: Script, changes: readonly Change[], { assemble, findUsage }: Host): Effect.fn.Return<Script, ShellError> {
        const same = (left: Change, right: Change) => left.end === right.end && Equal.equals(left.fragment, right.fragment);
        const distinct = Map.groupBy(changes, Struct.get('start'))
            .values()
            .flatMap((group) => Array.dedupeWith(group, same).map((change) => ({ ...change, sites: group.flatMap((other) => (same(change, other) ? other.sites : [])) })));
        const ordered = Array.sort(distinct, Order.Struct({ start: Number.Order, end: Number.Order }));
        const overlap = Array.findFirst(Array.window(ordered, 2), ([left, right]) => right.start < left.end);
        yield* Option.match(overlap, { onNone: () => Effect.void, onSome: ([left, right]) => ShellError.of({ _tag: 'Edit', offset: right.start, kind: 'Overlap' }, `edits at ${left.start} and ${right.start}`) });
        const [{ cursor: rest }, pieces] = Array.mapAccum(ordered, { cursor: 0, outputLength: 0 }, ({ cursor, outputLength }, { start, end, fragment, sites }) => {
            const [hidden] = slice(text, start, end).redacted;
            const replacement = hidden === undefined || fragment.redacted.length > 0 || fragment.source === '' ? fragment : textOf(fragment.source, hidden.secret);
            const offset = outputLength + start - cursor;
            return [
                { cursor: end, outputLength: offset + fragment.source.length },
                { fragment: join([slice(text, cursor, start), replacement]), sites: sites.map((site): Site => ({ ...site, range: [site.range[0] + offset, site.range[1] + offset] })) },
            ];
        });
        const sites = pieces.flatMap(Struct.get('sites'));
        const enclosed = Array.findFirst(sites, Struct.get('inHeredoc'));
        const script = yield* changes.length === 0
            ? Effect.succeed(text)
            : Effect.catchReason(assemble(join([...pieces.map(Struct.get('fragment')), slice(text, rest, text.source.length)])), 'ShellError', 'Syntax', (_, error) => Option.match(enclosed, { onNone: () => error, onSome: ({ refuse }) => refuse('Delimiter', error) }));
        yield* sites.length === 0 ? Effect.void : review(script, sites, findUsage);
        return script;
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const editAt =
    (offset: number): Refuse =>
    (kind, cause) =>
        ShellError.of({ _tag: 'Edit', offset, kind }, `edit at ${offset}`, cause);
const isSpan = (target: Node | readonly [Word, Word]): target is readonly [Word, Word] => Array.isArray(target);
const hasBackquotes = (path: readonly Link[]) => path.some(({ node }) => node.type === 'CmdSubst' && node.backquotes);

// --- [FRAGMENTS]

const textOf = (source: string, word: unknown = source): Fragment => ({ source, redacted: Redacted.isRedacted(word) ? [{ start: 0, end: source.length, secret: word }] : [] });
const replaceRange = (start: number, end: number, fragment = textOf('')): Change => ({ start, end, fragment, sites: [] });
const insert = (offset: number, fragment: Fragment): Change => replaceRange(offset, offset, fragment);
const slice = ({ source, redacted }: Fragment, start: number, end: number): Fragment => ({ source: source.slice(start, end), redacted: redacted.map((span) => ({ ...span, start: Math.max(span.start, start) - start, end: Math.min(span.end, end) - start })).filter((span) => span.start < span.end) });
const join = (fragments: readonly Fragment[]): Fragment => {
    const [, shifted] = Array.mapAccum(fragments, 0, (offset, { source, redacted }) => [offset + source.length, redacted.map((span) => ({ ...span, start: span.start + offset, end: span.end + offset }))]);
    return { source: fragments.map(Struct.get('source')).join(''), redacted: shifted.flat() };
};
const wrap = (fragment: Fragment, prefix: string, suffix: string): Fragment => join([textOf(prefix), fragment, textOf(suffix)]);
const group = (script: Script, isListed: boolean): Fragment => {
    const { tree, source } = script;
    const { stmts } = tree.syntax;
    const [only] = stmts;
    const isLined = tree.heredocs.length > 0 || tree.nodes('Comment').length > 0;
    const isSingle = only !== undefined && stmts.length === 1 && !isLined && !Tree.isAsynchronous(only) && !only.coprocess && (isListed || (!only.negated && only.cmd?.type !== 'BinaryCmd'));
    const isClosed = Option.exists(Array.last(stmts), (last) => Tree.isAsynchronous(last) || last.semicolon.line > 0);
    const block = isLined ? wrap(script, '{ ', '\n}') : wrap(slice(script, 0, source.trimEnd().length), '{ ', isClosed ? ' }' : '; }');
    return isSingle ? slice(script, tree.start(only), tree.bodyEnd(only)) : block;
};

// --- [CONTENT]

const reveal = (word: CommandLine.Word) => (Redacted.isRedacted(word) ? Redacted.value(word) : word);
const unusedIn = (strings: readonly string[], base = 'expression'): string => (strings.some(String.includes(base)) ? unusedIn(strings, `${base}_`) : base);
const contentOf = (expression: CommandLine.TemplateExpression | Word | WordPart, origin: Option.Option<Script>): Option.Option<Content> =>
    Predicate.hasProperty(expression, 'type')
        ? Option.flatMap(origin, (script) => {
              const { tree } = script;
              const path = tree.path(expression);
              const outer = path.at(expression.type === 'Word' ? -1 : -2)?.node;
              return outer?.type === 'Word' && tree.role(outer) === 'Argument' && !hasBackquotes(path.slice(0, -1)) ? Option.some(slice(script, tree.start(expression), tree.end(expression))) : Option.none();
          })
        : Option.some(expression);

// --- [QUOTING]

const place = (script: Script, node: Word | WordPart, range: Range, content: Content | { readonly pieces: readonly CommandLine.Word[] }, refuse: Refuse, side?: 'Before' | 'After'): Result.Result<Change, ShellError> => {
    const path = script.tree.path(node);
    const inHeredoc = path.some(({ prop }) => prop === 'hdoc');
    const isNested = Predicate.hasProperty(content, 'pieces');
    const [start, prefix] = side === 'After' ? ([range[1], ' '] as const) : ([range[0], ''] as const);
    const [end, suffix] = side === 'Before' ? ([range[0], ' '] as const) : ([range[1], ''] as const);
    const quoting = Result.fromOption(
        Option.filter(quotingAt(script, path, range), ({ placement }) => side === undefined || placement !== 'Part'),
        () => refuse('Position'),
    );
    return Result.flatMap(quoting, (allowed) => {
        const spell = (value: Content) => quote(side === 'After' ? { ...allowed, placement: 'Argument' } : allowed, value, script.dialect, refuse);
        const text = isNested ? Result.map(Result.all(content.pieces.map(spell)), join) : spell(content);
        return Result.map(text, (fragment) => ({ start, end, fragment: side === undefined ? fragment : wrap(fragment, prefix, suffix), sites: [{ range: [prefix.length, prefix.length + fragment.source.length], isNested, inHeredoc, refuse }] }));
    });
};
const quote = ({ style, placement }: Quoting, content: Content, dialect: Dialect, refuse: Refuse): Result.Result<Fragment, ShellError> => {
    const isWhole = placement !== 'Part';
    const spell = (item: CommandLine.TemplateExpressionItem, index: number) => {
        const word = Redacted.isRedacted(item) ? item : String.String(item);
        const text = reveal(word);
        const isHead = placement === 'Command' && index === 0;
        const isAliased = Option.isSome(dialect.expandAlias(text, isHead));
        return Result.map(isHead ? CommandLine.join([word]) : CommandLine.quote(word), (quotedText) => {
            const bare = quotedText === text && (!isWhole || isAliased) ? `'${text}'` : quotedText;
            return textOf(style === 'Unquoted' ? bare : styles[style].write(text), word);
        });
    };
    const words = (values: CommandLine.TemplateExpression) => (Array.isArray(values) && !isWhole ? Result.fail(refuse('Position')) : Result.mapBoth(Result.all(Array.ensure(values).map(spell)), { onFailure: (cause) => refuse('Value', cause), onSuccess: (fragments) => join(Array.intersperse(fragments, textOf(' '))) }));
    const command = (script: Script) =>
        script.simpleCommand.pipe(
            Option.filter(({ redirs, comments }) => isWhole && redirs.length === 0 && comments.length === 0),
            Option.map(({ cmd: { args } }) => slice(script, script.tree.start(Array.headNonEmpty(args)), script.tree.end(Array.lastNonEmpty(args)))),
        );
    const source = (fragment: Fragment) => {
        const literal = placement === 'Argument' ? Option.some(fragment) : Option.none();
        return Result.fromOption(fragment instanceof Script ? command(fragment) : literal, () => refuse('Position'));
    };
    return Predicate.hasProperty(content, 'source') ? source(content) : words(content);
};
const quotingAt = ({ tree, dialect, source }: Script, path: readonly Link[], [from, to]: Range): Option.Option<Quoting> => {
    const { node, parent } = path.at(-1) ?? {};
    const inner = node?.type === 'SglQuoted' ? 'Single' : 'Unquoted';
    const quoteStyle = node?.type === 'DblQuoted' || parent?.type === 'DblQuoted' ? 'Double' : inner;
    const isRefused = (node?.type === 'SglQuoted' && node.dollar) || (node?.type === 'Lit' && parent?.type !== 'Word' && parent?.type !== 'DblQuoted') || hasBackquotes(path);
    const enclosing = Array.findLast(path, (link) => (link.node.type === 'Word' && link.parent !== null ? Option.some({ word: link.node, command: link.parent.type === 'CallExpr' && link.index === 0 }) : Option.none()));
    return Option.flatMap(enclosing, ({ word, command }) => {
        const role = tree.role(word);
        const style = role === 'Heredoc' || role === 'VerbatimHeredoc' ? role : quoteStyle;
        const literal = (low: number, high: number) => word.parts.map((part) => (part.type === 'Lit' ? source.slice(Number.clamp(tree.start(part), { minimum: low, maximum: high }), Number.clamp(tree.end(part), { minimum: low, maximum: high })) : '\u0001')).join('');
        const isBraced = dialect.isZsh && dialect.options.braceexpand && /\{[^,\{\}]*$/v.test(literal(tree.start(word), from)) && /^[^,\{\}]*\}/v.test(literal(to, tree.end(word)));
        const isEscaped = /(?<!\\)(?:\\\\)*[$\\]$/v.test(source.slice(tree.start(word), from));
        const isEvaluated = role === 'Evaluated' || role === 'Declared' || (role === 'Regex' && dialect.isZsh);
        const isWhole = role === 'Argument' && style === 'Unquoted' && from <= tree.start(word) && to >= tree.end(word);
        const placement = command ? 'Command' : 'Argument';
        return isRefused || isEvaluated || (styles[style].escapes && isEscaped) || (style === 'Unquoted' && isBraced) ? Option.none() : Option.some({ style, placement: isWhole ? placement : 'Part' });
    });
};

// --- [REVIEW]

const review = Effect.fnUntraced(function* (script: Script, sites: readonly Site[], findUsage: Host['findUsage']) {
    const { tree, dialect, source } = script;
    const positions = tree.nodes('Word').map((word) => ({ word, start: tree.start(word), end: tree.end(word) }));
    const nodes = (words: readonly CommandWord[]) => Array.getSomes(words.map(Struct.get('node')));
    const executable = ({ code, flags }: Arguments, words: readonly CommandWord[]) => {
        const direct = nodes(code);
        const attached = () => {
            const values = new Set(code).difference(new Set(words));
            return flags.flatMap(({ word, values: [value] }) => (value !== undefined && values.has(value) ? Option.toArray(word.node) : []));
        };
        return flags.length === 0 || direct.length === code.length ? direct : [...direct, ...attached()];
    };
    const reached = yield* Effect.cached(Effect.map(script.invocations, (calls) => ({ words: new Set(calls.flatMap(({ words }) => nodes(words))), code: new Set(calls.flatMap((call) => executable(call.arguments, call.words))) })));
    const lookup = Effect.fnUntraced(function* (words: readonly CommandWord[]) {
        const program = Option.getOrElse(Option.flatMap(Array.head(words), Struct.get('program')), () => '');
        const args = Arguments.parse(yield* findUsage(program), words, Field.known('/'));
        return { code: new Set(executable(args, words)), commands: args.commands };
    });
    const usage = yield* Cache.make({ capacity: Infinity, lookup });
    const wordsOf = Function.memoize((command: Extract<Node, { readonly type: 'CallExpr' | 'DeclClause' }>) => {
        const expand = (word: Word, prefix = '') => Array.match(script.expand(word).fields, { onEmpty: () => [Field.unknown(Origin.Unsupported())], onNonEmpty: (fields) => fields }).map((field) => new CommandWord({ field: prefix === '' ? field : field.surround({ prefix }), exact: true, node: Option.some(word) }));
        return command.type === 'CallExpr' ? command.args.flatMap((word) => expand(word)) : [CommandWord.of(command.variant?.value ?? ''), ...command.args.flatMap(({ name, value }) => (value === null ? [] : expand(value, name === null ? '' : `${name.value}=`)))];
    });
    const isCode = (target: Word) => {
        const parent = tree.link(target)?.parent;
        const outer = parent?.type === 'Assign' ? tree.link(parent)?.parent : undefined;
        const command = outer?.type === 'DeclClause' ? outer : parent;
        const evaluates = Effect.fnUntraced(function* (words: readonly CommandWord[]): Effect.fn.Return<boolean, ShellError> {
            const { code, commands } = yield* Cache.get(usage, words);
            const contains = ({ node }: CommandWord) => Option.exists(node, (word) => word === target);
            return code.has(target) || Option.isSome(yield* Effect.findFirst(commands.filter(Array.some(contains)), (nested) => evaluates(nested)));
        });
        const structural = () => (command?.type === 'CallExpr' || command?.type === 'DeclClause' ? evaluates(wordsOf(command)) : Effect.succeed(false));
        return command?.type === 'CallExpr' && tree.reads(command).length > 0 ? Effect.flatMap(reached, ({ words, code }) => (words.has(target) ? Effect.succeed(code.has(target)) : structural())) : structural();
    };
    const inspect = Effect.fnUntraced(function* ({ range: [from, to], isNested, inHeredoc, refuse }: Site) {
        const touched = positions.flatMap(({ word, start, end }) => (start <= to && from <= end ? [word] : []));
        const lostDelimiter =
            inHeredoc &&
            !touched.some((word) =>
                Option.exists(tree.heredoc(word), ({ redirect, strips }) => {
                    const lines = source.slice(tree.start(word), tree.end(word)).split('\n').slice(0, -1);
                    const isTabbed = source.slice(from, to + 1).includes('\n\t') || (source[from] === '\t' && /^\t*$/v.test(source.slice(source.lastIndexOf('\n', from - 1) + 1, from)));
                    const delimiter = Option.flatMap(Option.fromNullOr(redirect.word), (closing) => script.expand(closing).text);
                    return tree.start(word) <= from && to <= tree.end(word) && !(strips && isTabbed) && Option.exists(delimiter, (closing) => !lines.some((line) => (strips ? line.replace(/^\t+/v, '') : line) === closing));
                }),
            );
        const isExposed = touched
            .flatMap((word) => dialect.quotesExpandingBraces(word.parts))
            .some(({ quoted }) => {
                const start = tree.start(quoted);
                const end = tree.end(quoted);
                const body = source.slice(start, end);
                return start <= from && to <= end && /,|\.\./v.test(body.slice(body.indexOf('{'), body.lastIndexOf('}') + 1));
            });
        yield* lostDelimiter ? refuse('Delimiter') : Effect.void;
        yield* isExposed ? refuse('Braces') : Effect.void;
        const code = isNested ? Option.none() : yield* Effect.findFirst(touched, isCode);
        yield* Option.isSome(code) ? refuse('Position') : Effect.void;
    });
    yield* Effect.forEach(sites, inspect, { discard: true });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Editor };
