import { Array, Data, HashSet, Match, Number, Option, pipe, Record, String } from 'effect';
import { Integer } from '#/evaluation/arithmetic';
import { Binding } from '#/evaluation/binding';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import type { Scope } from '#/evaluation/scope';

// --- [TYPES] ---------------------------------------------------------------------------

type Change = (text: string) => Option.Option<string>;
type FlagToken = { readonly kind: 'join'; readonly value: string } | { readonly kind: 'split'; readonly value: string } | { readonly kind: 'lines' } | { readonly kind: 'upper' } | { readonly kind: 'lower' } | { readonly kind: 'spread' };
interface Flags {
    readonly empty: boolean;
    readonly join: Option.Option<string>;
    readonly split: Option.Option<string>;
    readonly casing: Option.Option<'upper' | 'lower'>;
    readonly spread: boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const identifier = /^[A-Za-z_]\w*$/u;
const closing: Record.ReadonlyRecord<string, string> = { '(': ')', '[': ']', '{': '}', '<': '>' };
const singleFlags: Record.ReadonlyRecord<string, FlagToken> = { U: { kind: 'upper' }, L: { kind: 'lower' }, f: { kind: 'lines' }, '@': { kind: 'spread' } };

// --- [MODELS] --------------------------------------------------------------------------

type Content = Data.TaggedEnum<{
    Unset: object;
    Scalar: { readonly text: string };
    List: { readonly items: readonly string[]; readonly spread: boolean };
    Unknown: { readonly origin: Origin; readonly many: boolean };
}>;
const Content = Data.taggedEnum<Content>();

class Parameter extends Data.Class<{ readonly origin: Origin; readonly content: Content; readonly refusals: readonly { readonly origin: Origin; readonly certain: boolean }[] }> {
    // --- [READING]

    get many(): boolean {
        return this.content._tag === 'List' || (this.content._tag === 'Unknown' && this.content.many);
    }

    get named(): boolean {
        return this.origin._tag === 'Variable' && identifier.test(this.origin.name);
    }

    empty(colon: boolean): Option.Option<boolean> {
        return Content.$match(this.content, { Unset: () => Option.some(true), Unknown: () => Option.none(), Scalar: ({ text }) => Option.some(colon && text === ''), List: ({ items }) => Option.some(colon && items.length === 0) });
    }

    fold<A, B = A, C = A, D = A>(cases: { readonly Unset: () => A; readonly Scalar: (text: string) => B; readonly List: (items: readonly string[], spread: boolean) => C; readonly Unknown: (origin: Origin, many: boolean) => D }) {
        return Content.$match(this.content, {
            Unset: () => cases.Unset(),
            Scalar: ({ text }) => cases.Scalar(text),
            List: ({ items, spread }) => cases.List(items, spread),
            Unknown: ({ origin, many }) => cases.Unknown(origin, many),
        });
    }

    // --- [HOLDING]

    adopt(other: Parameter): Parameter {
        return this.#hold(other.content);
    }

    set(text: Option.Option<string>): Parameter {
        return Option.match(text, { onNone: () => this.obscure(false), onSome: (value) => this.#hold(Content.Scalar({ text: value })) });
    }

    obscure(many = this.many, origin: Origin = this.origin): Parameter {
        return this.#hold(Content.Unknown({ origin, many }));
    }

    refuse(...refusals: Parameter['refusals']): Parameter {
        return new Parameter({ ...this, refusals: [...this.refusals, ...refusals] });
    }

    map(change: Change): Parameter {
        return Content.$match(this.content, {
            Unset: (): Parameter => this,
            Unknown: (): Parameter => this,
            Scalar: ({ text }) => this.set(change(text)),
            List: ({ items, spread }) => Option.match(Option.all(items.map(change)), { onNone: () => this.obscure(true), onSome: (changed) => this.#hold(Content.List({ items: changed, spread })) }),
        });
    }

    #hold(content: Content): Parameter {
        return new Parameter({ ...this, content });
    }

    // --- [SELECTING]

    refer(scope: Scope): Parameter {
        return this.content._tag === 'Scalar' && /^(?:[A-Za-z_]\w*|\d+|[@*#])$/u.test(this.content.text) ? this.adopt(Parameter.read(this.content.text, scope)) : this.obscure(false);
    }

    first(): Parameter {
        return this.content._tag === 'List' ? this.#hold(Option.match(Array.head(this.content.items), { onNone: () => Content.Unset(), onSome: (text) => Content.Scalar({ text }) })) : this;
    }

    spread(spread: boolean): Parameter {
        return Content.$match(this.content, {
            Unset: () => this.#hold(Content.List({ items: [], spread })),
            Scalar: ({ text }) => this.#hold(Content.List({ items: [text], spread })),
            List: ({ items }) => this.#hold(Content.List({ items, spread })),
            Unknown: () => this.obscure(true),
        });
    }

    index(position: Integer, zsh: boolean, base: number): Parameter {
        const element = (items: string | readonly string[]) => (position._tag === 'Known' && (position.value !== 0n || base === 0) ? this.#hold(Content.Scalar({ text: items.at(Number.Number(position.value) - (position.value < 0n ? 0 : base)) ?? '' })) : this.obscure(false));
        return Match.value({ content: this.content, zsh }).pipe(
            Match.when({ content: { _tag: 'List' }, zsh: true }, ({ content }) => element(content.items)),
            Match.when({ content: { _tag: 'Scalar' }, zsh: true }, ({ content }) => Option.match(ascii(content.text), { onNone: () => this.obscure(false), onSome: element })),
            Match.when({ content: { _tag: 'Scalar' } }, () => Integer.$match(position, { Known: ({ value }) => (value === 0n ? this : this.#hold(Content.Unset())), Unknown: () => this.obscure(false), Refused: () => this.obscure(false) })),
            Match.when({ content: { _tag: 'List' } }, ({ content }) => (this.named ? element(content.items) : this.obscure(false))),
            Match.orElse((): Parameter => this),
        );
    }

    slice(bounds: readonly Integer[], negative: boolean, zero: string): Parameter {
        const [from = 0n, count] = bounds.map((bound) => (bound._tag === 'Known' ? bound.value : 0n));
        const unknown = this.obscure(this.many, Origin.Arithmetic());
        const cut = <A extends { readonly length: number; slice: (start: number, end: number) => A }>(items: A, empty: A): Option.Option<A> => {
            const begin = Number.Number(from) + (from < 0n ? items.length : 0);
            const end = Option.match(Option.fromUndefinedOr(count), {
                onNone: () => items.length,
                onSome: (length) => (length < 0n ? items.length : begin) + Number.Number(length),
            });
            return Number.between(begin, { minimum: 0, maximum: items.length }) ? Option.liftPredicate(items.slice(begin, end), () => end >= begin) : Option.some(empty);
        };
        const refused = bounds.some(Integer.$is('Refused')) || (count !== undefined && count < 0n && !(negative && this.content._tag !== 'List'));
        return Match.value({ refused, known: bounds.every(Integer.$is('Known')), content: this.content }).pipe(
            Match.when({ refused: true }, () => unknown.refuse({ origin: Origin.Arithmetic(), certain: true })),
            Match.when({ known: false }, () => unknown.refuse({ origin: Origin.Arithmetic(), certain: false })),
            Match.when({ content: { _tag: 'Scalar' } }, ({ content: { text } }) => Option.match(ascii(text), { onNone: () => this.obscure(false), onSome: (plain) => Option.match(cut(plain, ''), { onNone: () => unknown, onSome: (kept) => this.#hold(Content.Scalar({ text: kept })) }) })),
            Match.when({ content: { _tag: 'List' } }, ({ content: { items, spread } }) => Option.match(cut(this.named ? items : [zero, ...items], []), { onNone: () => unknown, onSome: (kept) => this.#hold(Content.List({ items: kept, spread })) })),
            Match.orElse((): Parameter => this),
        );
    }

    exists(): Parameter {
        return Content.$match(this.content, { Unset: () => this.#hold(Content.Scalar({ text: '0' })), Unknown: (): Parameter => this, Scalar: () => this.#hold(Content.Scalar({ text: '1' })), List: () => this.#hold(Content.Scalar({ text: '1' })) });
    }

    measure(): Parameter {
        return Content.$match(this.content, {
            Unset: () => this.#hold(Content.Scalar({ text: '0' })),
            Unknown: ({ origin }) => this.obscure(false, origin),
            Scalar: ({ text }) => this.set(Option.map(ascii(text), (plain) => `${plain.length}`)),
            List: ({ items }) => this.#hold(Content.Scalar({ text: `${items.length}` })),
        });
    }

    // --- [REWRITING]

    remove(pattern: Field, prefix: boolean, largest: boolean): Parameter {
        return this.map((text) => {
            const cuts = Array.range(0, text.length);
            const found = first(prefix === largest ? cuts.toReversed() : cuts, (at) => pattern.matches(prefix ? text.slice(0, at) : text.slice(at)));
            return Option.map(found, Option.match({ onNone: () => text, onSome: (at) => (prefix ? text.slice(at) : text.slice(0, at)) }));
        });
    }

    replace(pattern: Field, anchor: Option.Option<string>, all: boolean, put: Change): Parameter {
        return this.map((text) => {
            const starts = Option.contains(anchor, '#') ? [0] : Array.range(0, text.length);
            const ends = (at: number) => (Option.contains(anchor, '%') ? [text.length] : Array.range(at, text.length).toReversed());
            const longest = Option.all(starts.map((at) => first(ends(at), (end) => pattern.matches(text.slice(at, end)))));
            const found = Array.zip(starts, Option.getOrElse(longest, Array.empty<Option.Option<number>>));
            const matches = found.flatMap(([at, end]) => Option.toArray(end).flatMap((to) => (to > at || Option.isSome(anchor) ? [[at, to] as const] : [])));
            const spans = Array.unfold(0, (from) =>
                Option.map(
                    Array.findFirst(matches, ([at]) => at >= from),
                    (span) => [span, all && span[1] < text.length ? Math.max(span[1], span[0] + 1) : text.length + 1] as const,
                ),
            );
            const puts = Option.flatMap(longest, () => Option.all(spans.map(([at, end]) => put(text.slice(at, end)))));
            return Option.map(puts, (written) => spans.reduceRight((whole, [at, end], index) => `${whole.slice(0, at)}${written[index] ?? ''}${whole.slice(end)}`, text));
        });
    }

    recase(change: (text: string) => string): Parameter {
        return this.map((text) => Option.map(ascii(text), change));
    }

    modify(letter: string, pwd: Option.Option<string>): Parameter {
        return Option.match(Record.get(modifiers, letter), { onNone: () => this.obscure(), onSome: (modifier) => this.map((text) => modifier(text, pwd)) });
    }

    flag(flags: Flags, quoted: boolean): Parameter {
        const { content } = this;
        const joined = content._tag === 'List' ? Option.match(flags.join, { onNone: (): Parameter => this, onSome: (glue) => this.#hold(Content.Scalar({ text: content.items.join(glue) })) }) : this;
        const part = (by: string, items: readonly string[]) => {
            const parts = items.flatMap((item) => item.split(by));
            const kept = quoted && !flags.spread ? parts.filter((item, at) => item !== '' || at === 0 || at === parts.length - 1) : parts;
            return by === '' ? joined.obscure(true) : joined.#hold(Content.List({ items: kept, spread: true }));
        };
        const split = Option.match(flags.split, {
            onNone: () => joined,
            onSome: (by) => Content.$match(joined.content, { Scalar: ({ text }) => part(by, [text]), List: ({ items }) => part(by, items), Unset: () => joined.#hold(Content.List({ items: [], spread: true })), Unknown: () => joined.obscure(true) }),
        });
        const cased = Option.match(flags.casing, { onNone: () => split, onSome: (mode) => split.recase(mode === 'upper' ? String.toUpperCase : String.toLowerCase) });
        return flags.spread && cased.content._tag === 'List' ? cased.#hold(Content.List({ ...cased.content, spread: true })) : cased;
    }

    // --- [CONSTRUCTION]

    static read(name: string, scope: Scope): Parameter {
        const content = Binding.$match(scope.get(name), {
            Unset: () => Content.Unset(),
            Known: ({ value }) => Content.Scalar({ text: value }),
            Listed: ({ items }) => Content.List({ items, spread: name === '@' }),
            Unknown: ({ origins }) => Content.Unknown({ origin: Origin.Variable({ name, origins }), many: name === '@' || name === '*' }),
        });
        return new Parameter({ origin: Origin.Variable({ name, origins: HashSet.empty() }), content, refusals: [] });
    }

    static flags(written: string): Option.Option<Flags> {
        const parsed = Array.unfold(0, (at) =>
            Option.map(String.at(written, at), (letter) =>
                Option.match(Record.get(singleFlags, letter), {
                    onSome: (token) => [Option.some(token), at + 1] as const,
                    onNone: () =>
                        pipe(
                            String.at(written, at + 1),
                            Option.filter(() => letter === 's' || letter === 'j'),
                            Option.flatMap((open) => String.indexOf(written, closing[open] ?? open, at + 2)),
                            Option.match({
                                onNone: () => [Option.none<FlagToken>(), written.length] as const,
                                onSome: (end) => [Option.some<FlagToken>({ kind: letter === 'j' ? 'join' : 'split', value: written.slice(at + 2, end) }), end + 1] as const,
                            }),
                        ),
                }),
            ),
        );
        return Option.map(Option.all(parsed), (tokens): Flags => {
            const join = Option.map(
                Array.findFirst(tokens, (token) => token.kind === 'join'),
                ({ value }) => value,
            );
            const split = tokens.some(({ kind }) => kind === 'lines')
                ? Option.some('\n')
                : Option.map(
                      Array.findFirst(tokens, (token) => token.kind === 'split'),
                      ({ value }) => value,
                  );
            const casing = tokens.some(({ kind }) => kind === 'upper') ? Option.some('upper' as const) : Option.liftPredicate('lower' as const, () => tokens.some(({ kind }) => kind === 'lower'));
            return { empty: Array.isReadonlyArrayEmpty(tokens), join, split, casing, spread: tokens.some(({ kind }) => kind === 'spread') };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ascii = Option.liftPredicate((text: string) => /^\p{ASCII}*$/u.test(text));
const extension = (text: string) => Option.filter(String.lastIndexOf(text, '.'), (dot) => !Option.exists(String.lastIndexOf(text, '/'), (slash) => slash >= dot));
const modifiers: Record.ReadonlyRecord<string, (text: string, pwd: Option.Option<string>) => Option.Option<string>> = {
    t: (text) => Option.some(Array.lastNonEmpty(String.split(text.replace(/\/+$/u, ''), '/'))),
    h: (text) => {
        const path = text.replace(/(?<=.)\/+$/su, '');
        return String.lastIndexOf(path, '/').pipe(Option.match({ onNone: () => '.', onSome: (slash) => path.slice(0, slash + 1).replace(/(?<=.)\/+$/su, '') }), Option.some);
    },
    r: (text) => extension(text).pipe(Option.match({ onNone: () => text, onSome: (dot) => text.slice(0, dot) }), Option.some),
    e: (text) => extension(text).pipe(Option.match({ onNone: () => '', onSome: (dot) => text.slice(dot + 1) }), Option.some),
    l: (text) => Option.map(ascii(text), String.toLowerCase),
    u: (text) => Option.map(ascii(text), String.toUpperCase),
    a: (text, pwd) => Option.flatMap(text.startsWith('/') || text === '' ? Option.some('/') : pwd, (base) => Field.known(text).resolve(Field.known(base)).text),
};
const first = <A>(candidates: readonly A[], decide: (candidate: A) => Option.Option<boolean>): Option.Option<Option.Option<A>> =>
    Option.match(
        Option.fromUndefinedOr(
            candidates
                .values()
                .map((candidate) => [candidate, decide(candidate)] as const)
                .find(([, verdict]) => !Option.contains(verdict, false)),
        ),
        { onNone: () => Option.some(Option.none()), onSome: ([candidate, verdict]) => Option.as(verdict, Option.some(candidate)) },
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Parameter };
