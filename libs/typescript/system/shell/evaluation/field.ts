import { Array, Data, Effect, Equal, Formatter, Glob, Hash, HashSet, Match, Option, Path, Predicate, Redacted, String, Struct } from 'effect';
import { Origin } from '#/evaluation/origin';
import type { splitFields } from '#/evaluation/split-fields';
import type { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const posix = Path.Path.pipe(Effect.provide(Path.layer), Effect.runSync);
const SEPARATOR = '\uE000';
const magic = /[#\(\)*<>?\[\\\]^\|~]/v;
const trailing = /(?<!\/)\/+$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Written = Extract<Piece, { readonly _tag: 'Text' | 'Glob' }>;
type Piece = Data.TaggedEnum<{ Text: { readonly text: string }; Glob: { readonly text: string }; Secret: { readonly text: Redacted.Redacted<string> }; Unknown: { readonly origins: HashSet.HashSet<Origin> } }>;
const Piece = Data.taggedEnum<Piece>();

type Matching = Data.TaggedEnum<{ Paths: { readonly glob: Option.Option<Glob.Glob>; readonly unmatched: 'Kept' | 'Dropped' | 'Failed' }; Strings: { readonly glob: Option.Option<Glob.Glob> } }>;
const Matching = Data.taggedEnum<Matching>();

class Field extends Data.Class<{ readonly pieces: readonly Piece[]; readonly matching: Option.Option<Matching> }> {
    static known(text: string): Field {
        return new Field({ pieces: [Piece.Text({ text })], matching: Option.none() });
    }

    static unknown(...origins: readonly Origin[]): Field {
        return new Field({ pieces: [Piece.Unknown({ origins: HashSet.fromIterable(origins) })], matching: Option.none() });
    }

    static of(tokens: ReturnType<typeof splitFields>['fields'][number], { options, isZsh }: Dialect, target: Option.Option<Matching['_tag']>): Field {
        const paths = Option.contains(target, 'Paths');
        const active = tokens.flatMap((token) => (token._tag === 'Text' && token.glob ? [token.text] : [])).join('');
        const bracket = active.indexOf('[');
        const globbed = Option.isSome(target) && (!paths || options.glob) && (/[*?]/v.test(active) || (isZsh && active.includes('(')) || (bracket !== -1 && active.lastIndexOf(']') > bracket + 1));
        const pieces = tokens.map((token) =>
            Match.valueTags(token, {
                Unknown: ({ origins }): Piece => Piece.Unknown({ origins }),
                Text: ({ text, glob, secret }): Piece => {
                    const plainPiece = globbed && glob ? Piece.Glob({ text }) : Piece.Text({ text });
                    return secret ? Piece.Secret({ text: Redacted.make(text) }) : plainPiece;
                },
            }),
        );
        const compileMatching = () => {
            const unsupported = (paths ? options.nocaseglob : options.nocasematch) || (isZsh && (options.extendedglob ? /[#\(\)^\|~]|\*{3}/v : /[\(\)\|]|\*{3}/v).test(active)) || (paths && !options.globskipdots && /(?:^|\/)\./v.test(active));
            const glob = Option.map(unsupported ? Option.none() : Option.liftPredicate(pieces, Array.every(isWritten)), (textPieces) => {
                const text = textPieces.map(pattern).join('');
                const starred = isZsh || !options.globstar ? text.replaceAll(/(?<escaped>\\.)|\*{2,}(?<slash>\/)?/gsv, (_found, escaped: string | undefined, slash = '') => escaped ?? `${isZsh && slash !== '' ? '**' : '*'}${slash}`) : text;
                return Glob.make(paths ? starred : text.replaceAll('/', SEPARATOR), { dot: !paths || options.dotglob });
            });
            const policies = [[options.nomatch, 'Failed'] as const, [options.nullglob, 'Dropped'] as const];
            const [, unmatched] = (isZsh ? policies.toReversed() : policies).find(([set]) => set) ?? ([true, 'Kept'] as const);
            return paths ? Matching.Paths({ glob, unmatched }) : Matching.Strings({ glob });
        };
        return new Field({ pieces, matching: globbed || (options.nocasematch && Option.contains(target, 'Strings')) ? Option.some(compileMatching()) : Option.none() });
    }

    // --- [IDENTITY]

    [Hash.symbol](): number {
        return Hash.structureKeys(this, ['pieces', 'matching']);
    }

    [Equal.symbol](that: Equal.Equal): boolean {
        return that instanceof Field && Equal.equals(this.pieces, that.pieces) && Equal.equals(this.matching, that.matching);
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

    get isPathGlob(): boolean {
        return Option.exists(this.matching, Matching.$is('Paths'));
    }

    get globError(): Option.Option<Origin> {
        return Option.exists(this.matching, (matching) => matching._tag === 'Paths' && matching.unmatched === 'Failed') ? Option.some(Origin.Glob({ text: this.pieces.filter(isWritten).map(Struct.get('text')).join('') })) : Option.none();
    }

    matches(candidate: string): Option.Option<boolean> {
        return Option.contains(this.text, candidate)
            ? Option.some(true)
            : Option.match(this.matching, {
                  onNone: () => Option.map(this.text, (text) => text === candidate),
                  onSome: Matching.$match({
                      Paths: ({ glob }) => Option.map(glob, Glob.match(candidate)),
                      Strings: ({ glob }) => (/^\.\.?$/v.test(candidate) || candidate.includes(SEPARATOR) ? Option.none() : Option.map(glob, (compiled) => (candidate === '' ? /^\**$/v.test(compiled.pattern) : Glob.match(compiled, candidate.replaceAll('/', SEPARATOR))))),
                  }),
              });
    }

    override toString(): string {
        return this.pieces
            .map(
                Piece.$match({
                    Text: ({ text }) => text,
                    Glob: ({ text }) => text,
                    Secret: ({ text }) => Formatter.format(text),
                    Unknown: ({ origins }) =>
                        `<${Array.fromIterable(origins)
                            .map(({ _tag }) => _tag)
                            .join('|')}>`,
                }),
            )
            .join('');
    }

    // --- [TREES]

    get treeRoot(): Option.Option<string> {
        const { prefix } = this;
        return this.matching.pipe(
            Option.filter(Matching.$is('Paths')),
            Option.flatMap(Struct.get('glob')),
            Option.filter((glob) => glob.dot && prefix.endsWith('/') && glob.pattern === `${Glob.escape(prefix)}**`),
            Option.map(() => prefix.replace(trailing, '') || '/'),
        );
    }

    get subtree(): Option.Option<Field> {
        return this.text.pipe(
            Option.filter(String.isNonEmpty),
            Option.map((text) => {
                const root = `${text.replace(trailing, '')}/`;
                return new Field({ pieces: [Piece.Text({ text: root }), Piece.Glob({ text: '**' })], matching: Option.some(Matching.Paths({ glob: Option.some(Glob.make(`${Glob.escape(root)}**`, { dot: true })), unmatched: 'Kept' })) });
            }),
        );
    }

    // --- [TRANSFORMING]

    fill(pattern: RegExp, origin: Origin): { readonly field: Field; readonly isFed: boolean } {
        const matchesByPiece = this.pieces.map((piece) => (piece._tag === 'Text' ? Array.fromIterable(piece.text.matchAll(pattern)) : []));
        const pieces = Array.zipWith(this.pieces, matchesByPiece, (piece, matches): readonly Piece[] => {
            const text = piece._tag === 'Text' ? piece.text : '';
            const [end, cut] = Array.mapAccum(matches, 0, (offset, { index, 0: whole, groups }) => {
                const literal = groups?.['literal'];
                return [index + whole.length, [Piece.Text({ text: text.slice(offset, index) }), literal === undefined ? Piece.Unknown({ origins: HashSet.make(origin) }) : Piece.Text({ text: literal })]] as const;
            });
            return matches.length === 0 ? [piece] : [...cut.flat(), Piece.Text({ text: text.slice(end) })].filter((part) => part._tag !== 'Text' || part.text !== '');
        });
        return { field: matchesByPiece.every(Array.isReadonlyArrayEmpty) ? this : new Field({ pieces: pieces.flat(), matching: Option.none() }), isFed: matchesByPiece.flat().some(({ groups }) => groups?.['literal'] === undefined) };
    }

    drop(count: number): Field {
        const [, pieces] = Array.mapAccum(this.pieces, count, (left, piece): readonly [number, readonly Piece[]] => (isWritten(piece) ? [Math.max(0, left - piece.text.length), piece.text.length > left ? [Piece[piece._tag]({ text: piece.text.slice(left) })] : []] : [0, [piece]]));
        return new Field({ pieces: pieces.flat(), matching: Option.none() });
    }

    resolve(directory: Field): Field {
        const [own] = lead(this.pieces);
        const rooted = this.prefix.startsWith('/');
        const [texts, rest] = lead(rooted ? this.pieces : [...directory.pieces, Piece.Text({ text: '/' }), ...this.pieces]);
        const path = texts.map(Struct.get('text')).join('');
        const cut = path.lastIndexOf('/') + 1;
        const absolute = () => (Array.isReadonlyArrayEmpty(rest) ? posix.resolve(path) : `${posix.normalize(path.slice(0, cut))}${path.slice(cut)}`);
        const text = path.startsWith('/') ? absolute() : path;
        const matching = Option.map(
            this.matching,
            Matching.$match({
                Paths: ({ glob, unmatched }) => Matching.Paths({ glob: rooted || directory.pieces.every(Piece.$is('Text')) ? Option.map(glob, (pathGlob) => Glob.make(`${Glob.escape(text)}${pathGlob.pattern.slice(own.map(pattern).join('').length)}`, { dot: pathGlob.dot })) : Option.none(), unmatched }),
                Strings: (strings) => strings,
            }),
        );
        return Option.exists(Array.head(this.pieces), Predicate.not(isWritten)) || Option.contains(this.text, '') ? this : new Field({ pieces: text === '' ? rest : [Piece.Text({ text }), ...rest], matching });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const plain = Option.liftPredicate(Array.every(Piece.$is('Text')));
const isWritten = Predicate.or(Piece.$is('Text'), Piece.$is('Glob'));
const isInert = (piece: Piece): piece is Written => isWritten(piece) && (piece._tag === 'Text' || !magic.test(piece.text));
const pattern = ({ _tag, text }: Written) => (_tag === 'Text' ? Glob.escape(text) : text.replaceAll(/[\{\}]/gv, globalThis.String.raw`\$&`));
const edge = (pieces: readonly Piece[], cut: (parts: Array.NonEmptyReadonlyArray<string>) => string): readonly string[] => {
    const leading = Array.takeWhile(pieces, isInert).map(Struct.get('text'));
    const first = pieces[leading.length];
    return first?._tag === 'Glob' ? [...leading, cut(String.split(first.text, magic))] : leading;
};
const lead = (pieces: readonly Piece[]): readonly [readonly Written[], readonly Piece[]] => {
    const inert = Array.takeWhile(pieces, isInert);
    const rest = pieces.slice(inert.length);
    const [first] = rest;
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
