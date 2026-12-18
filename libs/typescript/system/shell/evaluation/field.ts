import { Array, Chunk, Data, flow, Glob, HashSet, Match, Option, Predicate, pipe, Redacted, String, Struct } from 'effect';
import { Origin } from '#/evaluation/origin';
import type { Dialect } from '#/syntax/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type SegmentInput = Data.TaggedEnum<{ Unknown: { origin: Origin }; Text: { text: string; glob: boolean; secret: boolean } }>;
type Written = Extract<Piece, { readonly _tag: 'Text' | 'Wild' }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const separator = '';
const magic = /[#\(\)*<>?\[\\\]^\|~]/v;
const trailing = /(?<!\/)\/+$/v;

// --- [MODELS] --------------------------------------------------------------------------

type Piece = Data.TaggedEnum<{ Text: { readonly text: string }; Wild: { readonly text: string }; Secret: { readonly text: Redacted.Redacted<string> }; Unknown: { readonly origin: Origin } }>;
type Matching = Data.TaggedEnum<{ Paths: { readonly glob: Option.Option<Glob.Glob>; readonly unmatched: 'Kept' | 'Dropped' | 'Refused' }; Strings: { readonly glob: Option.Option<Glob.Glob> } }>;
const Piece = Data.taggedEnum<Piece>();
const Matching = Data.taggedEnum<Matching>();

class Field extends Data.Class<{ readonly pieces: readonly Piece[]; readonly matching: Option.Option<Matching> }> {
    // --- [READING]

    get text(): Option.Option<string> {
        return pipe(this.pieces, Option.liftPredicate(Array.every(Piece.$is('Text'))), Option.map(flow(Array.map(Struct.get('text')), Array.join(''))));
    }

    get origins(): HashSet.HashSet<Origin> {
        return HashSet.fromIterable(this.pieces.map((piece) => (piece._tag === 'Unknown' ? piece.origin : Origin.Literal())));
    }

    get prefix(): string {
        return Field.#edge(this.pieces, Array.headNonEmpty).join('');
    }

    get suffix(): string {
        return Field.#edge(this.pieces.toReversed(), Array.lastNonEmpty).toReversed().join('');
    }

    get isPathGlob(): boolean {
        return Option.exists(this.matching, Matching.$is('Paths'));
    }

    get refusedGlob(): Option.Option<Origin> {
        return pipe(
            this.matching,
            Option.filter(Matching.$is('Paths')),
            Option.filter(({ unmatched }) => unmatched === 'Refused'),
            Option.map(() => Origin.Glob({ text: this.pieces.flatMap(Piece.$match({ Text: ({ text }) => [text], Wild: ({ text }) => [text], Secret: () => [], Unknown: () => [] })).join('') })),
        );
    }

    get treeRoot(): Option.Option<string> {
        return pipe(
            this.matching,
            Option.filter(Matching.$is('Paths')),
            Option.flatMap(Struct.get('glob')),
            Option.filter(({ pattern, dot }) => dot && this.prefix.endsWith('/') && pattern === `${Glob.escape(this.prefix)}**`),
            Option.map(() => this.prefix.replace(trailing, '') || '/'),
        );
    }

    get subtree(): Option.Option<Field> {
        return this.text.pipe(
            Option.filter(String.isNonEmpty),
            Option.map((text) => {
                const root = `${text.replace(trailing, '')}/`;
                return new Field({ pieces: [Piece.Text({ text: root }), Piece.Wild({ text: '**' })], matching: Option.some(Matching.Paths({ glob: Option.some(Glob.make(`${Glob.escape(root)}**`, { dot: true })), unmatched: 'Kept' })) });
            }),
        );
    }

    static #edge(pieces: readonly Piece[], cut: (parts: Array.NonEmptyReadonlyArray<string>) => string): readonly string[] {
        const [inert, rest] = Array.span(pieces, isInert);
        return [...inert, ...Array.take(rest, 1)].flatMap(Piece.$match({ Text: ({ text }) => [text], Wild: ({ text }) => [cut(String.split(text, magic))], Secret: () => [], Unknown: () => [] }));
    }

    static #lead(pieces: readonly Piece[]): readonly [readonly Written[], readonly Piece[]] {
        const [inert, rest] = Array.span(pieces, isInert);
        return pipe(
            Array.head(rest),
            Option.filter(Piece.$is('Wild')),
            Option.map(({ text }) => [text, Array.headNonEmpty(String.split(text, magic)).lastIndexOf('/') + 1] as const),
            Option.match({
                onNone: () => [inert, rest],
                onSome: ([text, cut]) => [
                    [...inert, Piece.Wild({ text: text.slice(0, cut) })],
                    [Piece.Wild({ text: text.slice(cut) }), ...rest.slice(1)],
                ],
            }),
        );
    }

    // --- [MATCHING]

    matches(candidate: string): Option.Option<boolean> {
        return Option.match(this.matching, {
            onNone: () => Option.map(this.text, (text) => text === candidate),
            onSome: Matching.$match({
                Paths: ({ glob }) => Option.map(glob, Glob.match(candidate)),
                Strings: ({ glob }) => (/^\.\.?$/v.test(candidate) || candidate.includes(separator) ? Option.none() : Option.map(glob, (held) => (candidate === '' ? /^\**$/v.test(held.pattern) : Glob.match(held, candidate.replaceAll('/', separator))))),
            }),
        });
    }

    // --- [TRANSFORMING]

    drop(count: number): Field {
        const [, pieces] = Array.mapAccum(this.pieces, count, (left, piece): readonly [number, readonly Piece[]] => (piece._tag === 'Text' || piece._tag === 'Wild' ? [Math.max(0, left - piece.text.length), piece.text.length > left ? [Piece[piece._tag]({ text: piece.text.slice(left) })] : []] : [0, [piece]]));
        return new Field({ pieces: pieces.flat(), matching: Option.none() });
    }

    resolve(directory: Field): Field {
        const own = Field.#lead(this.pieces);
        const rooted = this.prefix.startsWith('/');
        const [texts, rest] = rooted ? own : Field.#lead([...directory.pieces, Piece.Text({ text: '/' }), ...this.pieces]);
        const joined = texts.map(Struct.get('text')).join('');
        const cut = Array.isReadonlyArrayEmpty(rest) ? joined.length : joined.lastIndexOf('/') + 1;
        const segments = Array.reduce(
            joined
                .slice(0, cut)
                .split('/')
                .values()
                .filter((segment) => segment !== '' && segment !== '.'),
            Chunk.empty<string>(),
            (kept, segment) => (segment === '..' ? Chunk.dropRight(kept, 1) : Chunk.append(kept, segment)),
        );
        const closing = (cut < joined.length || Array.isReadonlyArrayNonEmpty(rest)) && Chunk.isNonEmpty(segments) ? '/' : '';
        const text = `${joined.startsWith('/') ? `/${Chunk.join(segments, '/')}${closing}` : joined.slice(0, cut)}${joined.slice(cut)}`;
        const head = own[0].map(pattern).join('').length;
        const whole = rooted || directory.pieces.every(Piece.$is('Text'));
        const matching = Option.map(this.matching, Matching.$match({ Paths: ({ glob, unmatched }) => Matching.Paths({ glob: whole ? Option.map(glob, (held) => Glob.make(`${Glob.escape(text)}${held.pattern.slice(head)}`, { dot: held.dot })) : Option.none(), unmatched }), Strings: (strings) => strings }));
        const pieces = text === '' ? rest : [Piece.Text({ text }), ...rest];
        return Option.exists(Array.head(this.pieces), Predicate.or(Piece.$is('Unknown'), Piece.$is('Secret'))) || Option.contains(this.text, '') ? this : new Field({ pieces, matching });
    }

    // --- [CONSTRUCTION]

    static known(text: string): Field {
        return new Field({ pieces: [Piece.Text({ text })], matching: Option.none() });
    }

    static unknown(origin: Origin): Field {
        return new Field({ pieces: [Piece.Unknown({ origin })], matching: Option.none() });
    }

    static substitute(text: string, found: readonly RegExpExecArray[], origin: Origin): Field {
        const [end, cut] = Array.mapAccum(found, 0, (at, { index, 0: whole, groups }) => {
            const literal = groups?.['literal'];
            return [index + whole.length, [Piece.Text({ text: text.slice(at, index) }), literal === undefined ? Piece.Unknown({ origin }) : Piece.Text({ text: literal })]] as const;
        });
        return new Field({ pieces: [...cut.flat(), Piece.Text({ text: text.slice(end) })].filter((piece) => piece._tag !== 'Text' || piece.text !== ''), matching: Option.none() });
    }

    static fromSegments(segments: readonly SegmentInput[], { options, zsh }: Dialect, glob: Option.Option<Matching['_tag']>): Field {
        const paths = Option.contains(glob, 'Paths');
        const active = segments.flatMap((segment) => (segment._tag === 'Text' && segment.glob ? [segment.text] : [])).join('');
        const bracket = active.indexOf('[');
        const globbed = Option.isSome(glob) && (!paths || options.glob) && (/[*?]/v.test(active) || (zsh && active.includes('(')) || (bracket !== -1 && active.lastIndexOf(']') > bracket + 1));
        const pieces = segments.map(
            Match.type<SegmentInput>().pipe(
                Match.tag('Unknown', ({ origin }) => Piece.Unknown({ origin })),
                Match.when({ secret: true }, ({ text }) => Piece.Secret({ text: Redacted.make(text) })),
                Match.when({ glob: true }, ({ text }) => (globbed ? Piece.Wild({ text }) : Piece.Text({ text }))),
                Match.orElse(({ text }) => Piece.Text({ text })),
            ),
        );
        const unsupported = !globbed || options.nocaseglob || (zsh && (options.extendedglob ? /[#\(\)^\|~]|\*{3}/v : /[\(\)\|]|\*{3}/v).test(active)) || (paths && !options.globskipdots && /(?:^|\/)\./v.test(active));
        const compiled = unsupported
            ? Option.none()
            : pipe(
                  pieces,
                  Option.liftPredicate(Array.every(isWritten)),
                  Option.map((written) => {
                      const text = written.map(pattern).join('');
                      const normalized = paths && (zsh || !options.globstar) ? text.replaceAll(/(?<escaped>\\.)|\*{2,}(?<slash>\/)?/gsv, (_found, escaped: string | undefined, slash: string | undefined) => escaped ?? `${zsh && slash !== undefined ? '**' : '*'}${slash ?? ''}`) : text;
                      return Glob.make(paths ? normalized : normalized.replaceAll('/', separator), { dot: !paths || options.dotglob });
                  }),
              );
        const policies = [[options.nomatch, 'Refused'] as const, [options.nullglob, 'Dropped'] as const];
        const unmatched = Option.match(
            Array.findFirst(zsh ? policies.toReversed() : policies, ([set]) => set),
            { onNone: () => 'Kept' as const, onSome: ([, policy]) => policy },
        );
        const matching = globbed ? Option.some(paths ? Matching.Paths({ glob: compiled, unmatched }) : Matching.Strings({ glob: compiled })) : Option.none();
        return new Field({ pieces, matching });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isWritten = Predicate.or(Piece.$is('Text'), Piece.$is('Wild'));
const isInert = (piece: Piece): piece is Written => isWritten(piece) && (piece._tag === 'Text' || !magic.test(piece.text));
const pattern = ({ _tag, text }: Written) => (_tag === 'Text' ? Glob.escape(text) : text.replaceAll(/[\{\}]/gv, globalThis.String.raw`\$&`));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Field };
