import { Array, Data, Effect, Equal, Formatter, Function, Glob, Hash, HashSet, Iterable, Option, Path, Predicate, type Redacted, String, Struct } from 'effect';
import { Origin } from '#/evaluation/origin';
import type { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const posix = Path.Path.pipe(Effect.provide(Path.layer), Effect.runSync);
const SEPARATOR = '\uE000';
const magic = /[#\(\)*<>?\[\\\]^\|~]/v;
const trailing = /(?<!\/)\/+$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Piece = Data.TaggedEnum<{ Text: { readonly text: string }; Glob: { readonly text: string }; Secret: { readonly text: Redacted.Redacted<string> }; Unknown: { readonly origins: HashSet.HashSet<Origin> } }>;
const Piece = Data.taggedEnum<Piece>();
type Written = Data.TaggedEnum.Value<Piece, 'Text' | 'Glob'>;

type Matching = { readonly glob: Option.Option<Glob.Glob>; readonly unmatched?: 'Kept' | 'Dropped' | 'Failed' };

class Field extends Data.Class<{ readonly pieces: readonly Piece[] }> {
    readonly #matching: Matching | undefined;

    private constructor(pieces: readonly Piece[], matching?: Matching) {
        super({ pieces });
        this.#matching = matching;
    }

    static known(text: string): Field {
        return new Field([Piece.Text({ text })]);
    }

    static unknown(...origins: readonly Origin[]): Field {
        return new Field([Piece.Unknown({ origins: HashSet.fromIterable(origins) })]);
    }

    static of(pieces: readonly Piece[], { options, isZsh }: Dialect, target: Option.Option<'Paths' | 'Strings'>): Field {
        const paths = Option.contains(target, 'Paths');
        const inspecting = Option.isSome(target) && (!paths || options.glob);
        const active = inspecting ? pieces.filter(Piece.$is('Glob')).map(Struct.get('text')).join('') : '';
        const extended = isZsh && (options.extendedglob ? /[#\(\)^\|~]|<\d*-\d*>|\*{3}/v : /[\(\)\|]|<\d*-\d*>|\*{3}/v).test(active);
        const bracket = active.indexOf('[');
        const globbed = extended || /[*?]/v.test(active) || (bracket !== -1 && active.lastIndexOf(']') > bracket + 1);
        const compile = () => {
            const unsupported = (paths ? options.nocaseglob : options.nocasematch) || extended || /\[[^\[\]]*\[[.=]/v.test(active) || (paths && !options.globskipdots && /(?:^|\/)\./v.test(active));
            const glob = Option.map(unsupported ? Option.none() : Option.liftPredicate(pieces, Array.every(isWritten)), (written) => {
                const text = written.map(compilePiece).join('');
                const starred = paths && (isZsh || !options.globstar) ? text.replaceAll(/(?<escaped>\\.)|\*{2,}(?<slash>\/)?/gsv, (_found, escaped: string | undefined, slash = '') => escaped ?? `${isZsh && slash !== '' ? '**' : '*'}${slash}`) : text;
                return Glob.make(paths ? starred : stringSegment(starred), { dot: !paths || options.dotglob });
            });
            const failed = options.nomatch && !(isZsh && options.nullglob);
            const kept = options.nullglob ? 'Dropped' : 'Kept';
            const unmatched = failed ? 'Failed' : kept;
            return new Field(pieces, paths ? { glob, unmatched } : { glob });
        };
        const literal = () =>
            new Field(
                pieces.map((piece) => (piece._tag === 'Glob' ? Piece.Text({ text: piece.text }) : piece)),
                options.nocasematch && Option.contains(target, 'Strings') ? { glob: Option.none() } : undefined,
            );
        return (globbed ? compile : literal)();
    }

    // --- [IDENTITY]

    [Hash.symbol](): number {
        return Hash.hash([this.pieces, this.#matching]);
    }

    [Equal.symbol](that: Equal.Equal): boolean {
        return that instanceof Field && Equal.equals(this.pieces, that.pieces) && Equal.equals(this.#matching, that.#matching);
    }

    // --- [READING]

    get text(): Option.Option<string> {
        return Option.map(plain(this.pieces), (pieces) => pieces.map(({ text }) => text).join(''));
    }

    get origins(): HashSet.HashSet<Origin> {
        return this.pieces.reduce((origins, piece) => (piece._tag === 'Unknown' ? HashSet.union(origins, piece.origins) : HashSet.add(origins, Origin.Literal())), HashSet.empty<Origin>());
    }

    get prefix(): string {
        return edge(this.pieces, Array.headNonEmpty).join('');
    }

    get suffix(): string {
        return edge(this.pieces.toReversed(), Array.lastNonEmpty).toReversed().join('');
    }

    get isPattern(): boolean {
        return this.#matching !== undefined;
    }

    get unmatched() {
        return Option.fromUndefinedOr(this.#matching?.unmatched);
    }

    get globError(): Option.Option<Origin> {
        return Option.contains(this.unmatched, 'Failed') ? Option.some(Origin.Glob({ text: this.pieces.filter(isWritten).map(Struct.get('text')).join('') })) : Option.none();
    }

    matches(candidate: string): Option.Option<boolean> {
        const { text } = this;
        const matching = this.#matching;
        const compare = () => {
            const path = matching?.unmatched !== undefined;
            return !path && candidate.includes(SEPARATOR) ? Option.none<boolean>() : Option.map(matching?.glob ?? Option.none(), Glob.match(path ? candidate : stringSegment(candidate)));
        };
        return matching === undefined || Option.contains(text, candidate) ? Option.map(text, (value) => value === candidate) : compare();
    }

    override toString(): string {
        const display = Piece.$match({ Text: ({ text }) => text, Glob: ({ text }) => text, Secret: ({ text }) => Formatter.format(text), Unknown: ({ origins }) => `<${Array.fromIterable(origins).map(Struct.get('_tag')).join('|')}>` });
        return this.pieces.map(display).join('');
    }

    // --- [TREES]

    get treeRoot(): Option.Option<string> {
        const { prefix } = this;
        return (this.#matching?.unmatched === undefined ? Option.none<Glob.Glob>() : this.#matching.glob).pipe(
            Option.filter((glob) => glob.dot && prefix.endsWith('/') && glob.pattern === `${Glob.escape(prefix)}**`),
            Option.map(() => prefix.replace(trailing, '') || '/'),
        );
    }

    get subtree(): Option.Option<Field> {
        return this.text.pipe(
            Option.filter(String.isNonEmpty),
            Option.map((text) => {
                const root = `${text.replace(trailing, '')}/`;
                return new Field([Piece.Text({ text: root }), Piece.Glob({ text: '**' })], { glob: Option.some(Glob.make(`${Glob.escape(root)}**`, { dot: true })), unmatched: 'Kept' });
            }),
        );
    }

    // --- [TRANSFORMING]

    surround({ prefix = '', suffix = '' }: { readonly prefix?: string; readonly suffix?: string }): Field {
        const pieces = [...(prefix === '' ? [] : [Piece.Text({ text: prefix })]), ...this.pieces, ...(suffix === '' ? [] : [Piece.Text({ text: suffix })])];
        return this.#update(pieces, (pattern) => `${Glob.escape(prefix)}${pattern}${Glob.escape(suffix)}`);
    }

    substitute(pattern: RegExp | readonly RegExp[], origin: Origin): { readonly field: Field; readonly isFed: boolean } {
        const input = Piece.Unknown({ origins: HashSet.make(origin) });
        const patterns = Array.ensure(pattern).map(globalPattern);
        const pieces = this.pieces.flatMap((piece): readonly Piece[] => {
            const text = piece._tag === 'Text' ? piece.text : '';
            const [end, cut] = Array.mapAccum(piece._tag === 'Text' ? matches(text, patterns) : [], 0, (offset, { index, 0: whole, groups }) => {
                const literal = groups?.['literal'];
                return [index + whole.length, [Piece.Text({ text: text.slice(offset, index) }), literal === undefined ? input : Piece.Text({ text: literal })]] as const;
            });
            return cut.length === 0 ? [piece] : [...cut.flat(), Piece.Text({ text: text.slice(end) })].filter((part) => part._tag !== 'Text' || part.text !== '');
        });
        const unchanged = pieces.length === this.pieces.length && pieces.every((piece, index) => piece === this.pieces[index]);
        return { field: unchanged ? this : new Field(pieces), isFed: pieces.includes(input) };
    }

    drop(count: number): Field {
        const [, pieces] = Array.mapAccum(this.pieces, count, (left, piece): readonly [number, readonly Piece[]] => (isWritten(piece) ? [Math.max(0, left - piece.text.length), piece.text.length > left ? [Piece[piece._tag]({ text: piece.text.slice(left) })] : []] : [0, [piece]]));
        const { prefix } = this;
        return count <= prefix.length ? this.#update(pieces.flat(), (pattern) => pattern.slice(Glob.escape(prefix.slice(0, count)).length)) : new Field(pieces.flat());
    }

    #update(pieces: readonly Piece[], change: (pattern: string) => string): Field {
        const matching = this.#matching;
        const updated = (matcher: Matching) => Option.map(matcher.glob, ({ pattern, dot }) => Glob.make(matcher.unmatched === undefined ? stringSegment(change(pattern.slice(1))) : change(pattern), { dot }));
        return new Field(pieces, matching === undefined ? undefined : { ...matching, glob: updated(matching) });
    }

    resolve(directory: Field): Field {
        const [own] = lead(this.pieces);
        const rooted = this.prefix.startsWith('/');
        const [texts, rest] = lead(rooted ? this.pieces : [...directory.pieces, Piece.Text({ text: '/' }), ...this.pieces]);
        const path = texts.map(Struct.get('text')).join('');
        const cut = path.lastIndexOf('/') + 1;
        const absolute = () => (Array.isReadonlyArrayEmpty(rest) ? posix.resolve(path) : `${posix.normalize(path.slice(0, cut))}${path.slice(cut)}`);
        const text = path.startsWith('/') ? absolute() : path;
        const matching = this.#matching;
        const resolved =
            matching?.unmatched === undefined ? matching : { ...matching, glob: rooted || directory.pieces.every(Piece.$is('Text')) ? Option.map(matching.glob, (glob) => Glob.make(`${Glob.escape(text)}${glob.pattern.slice(own.map(compilePiece).join('').length)}`, { dot: glob.dot })) : Option.none<Glob.Glob>() };
        return Option.exists(Array.head(this.pieces), Predicate.not(isWritten)) || Option.contains(this.text, '') ? this : new Field(text === '' ? rest : [Piece.Text({ text }), ...rest], resolved);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const globalPattern = Function.memoize((pattern: RegExp) => new RegExp(pattern, pattern.global ? pattern.flags : `${pattern.flags}g`));
const matches = (text: string, patterns: readonly RegExp[]): Iterable<RegExpExecArray> => {
    const search = (pattern: RegExp, lastIndex = 0) => {
        const from = lastIndex === 0 ? pattern : Object.assign(new RegExp(pattern), { lastIndex });
        const remaining = text.matchAll(from).filter(({ index }) => index >= lastIndex);
        return { pattern, remaining, match: remaining.next().value };
    };
    const combine = () =>
        Iterable.unfold(
            patterns.map((pattern) => search(pattern)),
            (choices) => {
                const first = choices.reduce((left, right) => ((left.match?.index ?? Infinity) <= (right.match?.index ?? Infinity) ? left : right));
                return Option.map(Option.fromUndefinedOr(first.match), (match) => {
                    const wide = (first.pattern.unicode || first.pattern.unicodeSets) && (text.codePointAt(match.index) ?? 0) > 0xff_ff;
                    const next = match.index + (match[0].length || (wide ? 2 : 1));
                    const advance = (choice: typeof first) => (choice === first ? { ...choice, match: choice.remaining.next().value } : search(choice.pattern, next));
                    const advanced = choices.map((choice) => {
                        const overlaps = choice.match === undefined ? choice.pattern.sticky : choice.match.index < next;
                        return overlaps ? advance(choice) : choice;
                    });
                    return [match, advanced] as const;
                });
            },
        );
    return Array.match(patterns, { onEmpty: () => [], onNonEmpty: ([first]) => (patterns.length === 1 ? text.matchAll(first) : combine()) });
};
const stringSegment = (text: string) => `_${text.replaceAll('/', SEPARATOR)}`;
const plain = Option.liftPredicate(Array.every(Piece.$is('Text')));
const isWritten = Predicate.or(Piece.$is('Text'), Piece.$is('Glob'));
const isInert = (piece: Piece): piece is Written => isWritten(piece) && (piece._tag === 'Text' || !magic.test(piece.text));
const compilePiece = ({ _tag, text }: Written) => (_tag === 'Text' ? Glob.escape(text) : text.replaceAll(/[\{\}]/gv, globalThis.String.raw`\$&`));
const edge = (pieces: readonly Piece[], cut: (parts: Array.NonEmptyReadonlyArray<string>) => string): readonly string[] => {
    const leading = Array.takeWhile(pieces, isInert).map(Struct.get('text'));
    const first = pieces[leading.length];
    return first?._tag === 'Glob' ? [...leading, cut(String.split(first.text, magic))] : leading;
};
const lead = (pieces: readonly Piece[]): readonly [readonly Written[], readonly Piece[]] => {
    const [inert, rest] = Array.span(pieces, isInert);
    const first = pieces[inert.length];
    const cut = first?._tag === 'Glob' ? Array.headNonEmpty(String.split(first.text, magic)).lastIndexOf('/') + 1 : 0;
    return first?._tag === 'Glob'
        ? [
              [...inert, Piece.Glob({ text: first.text.slice(0, cut) })],
              [Piece.Glob({ text: first.text.slice(cut) }), ...rest.slice(1)],
          ]
        : [inert, rest];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Field };
