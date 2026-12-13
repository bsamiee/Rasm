import { Array, Data, flow, HashSet, Iterable, Match, Number, Option, Record, String, UndefinedOr } from 'effect';
import { Integer } from '#/evaluation/arithmetic';
import { Binding } from '#/evaluation/binding';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';

// --- [MODELS] --------------------------------------------------------------------------

type Content = Data.TaggedEnum<{ Unset: object; Scalar: { readonly text: string }; List: { readonly items: readonly string[]; readonly spread: boolean }; Unknown: { readonly origin: Origin; readonly many: boolean } }>;
const Content = Data.taggedEnum<Content>();

class Parameter extends Data.Class<{ readonly origin: Origin; readonly content: Content; readonly refusals: readonly { readonly origin: Origin; readonly certain: boolean }[] }> {
    // --- [READING]

    get named(): boolean {
        return this.origin._tag === 'Variable' && Scope.identifier.test(this.origin.name);
    }

    empty(colon: boolean): Option.Option<boolean> {
        return Content.$match(this.content, { Unset: () => Option.some(true), Unknown: () => Option.none(), Scalar: ({ text }) => Option.some(colon && text === ''), List: ({ items }) => Option.some(colon && items.length === 0) });
    }

    // --- [HOLDING]

    adopt(other: Parameter): Parameter {
        return this.#hold(other.content);
    }

    set(text: Option.Option<string>): Parameter {
        return Option.match(text, { onNone: () => this.obscure({ many: false }), onSome: (value) => this.#hold(Content.Scalar({ text: value })) });
    }

    obscure({ many = this.content._tag === 'List' || (this.content._tag === 'Unknown' && this.content.many), origin = this.origin }: { readonly many?: boolean; readonly origin?: Origin } = {}): Parameter {
        return this.#hold(Content.Unknown({ origin, many }));
    }

    refuse(...refusals: Parameter['refusals']): Parameter {
        return new Parameter({ ...this, refusals: [...this.refusals, ...refusals] });
    }

    map(change: (text: string) => Option.Option<string>): Parameter {
        return Content.$match(this.content, {
            Unset: (): Parameter => this,
            Unknown: (): Parameter => this,
            Scalar: ({ text }) => this.set(change(text)),
            List: ({ items, spread }) => Option.match(Option.all(items.map(change)), { onNone: () => this.obscure({ many: true }), onSome: (changed) => this.#hold(Content.List({ items: changed, spread })) }),
        });
    }

    #hold(content: Content): Parameter {
        return new Parameter({ ...this, content });
    }

    // --- [SELECTING]

    refer(scope: Scope): Parameter {
        return this.content._tag === 'Scalar' && (Scope.identifier.test(this.content.text) || /^(?:\d+|[@*#])$/u.test(this.content.text)) ? this.adopt(Parameter.read(this.content.text, scope)) : this.obscure({ many: false });
    }

    first(): Parameter {
        return this.content._tag === 'List' ? this.#hold(Array.match(this.content.items, { onEmpty: () => Content.Unset(), onNonEmpty: ([text]) => Content.Scalar({ text }) })) : this;
    }

    spread(spread: boolean): Parameter {
        return Content.$match(this.content, {
            Unset: () => this.#hold(Content.List({ items: [], spread })),
            Scalar: ({ text }) => this.#hold(Content.List({ items: [text], spread })),
            List: ({ items }) => this.#hold(Content.List({ items, spread })),
            Unknown: () => this.obscure({ many: true }),
        });
    }

    index(position: Integer, { zsh, options: { ksharrays } }: Dialect): Parameter {
        const offset = Option.flatMap(Option.liftPredicate(position, Integer.$is('Known')), ({ value }) => (value !== 0n || ksharrays ? Option.some(Number.Number(value) - (value < 0n || ksharrays ? 0 : 1)) : Option.none()));
        const element = (items: Option.Option<string | readonly string[]>) => this.set(Option.zipWith(items, offset, (held, at) => held.at(at) ?? ''));
        return Match.value(this.content).pipe(
            Match.tag('List', ({ items }) => element(zsh || this.named ? Option.some(items) : Option.none())),
            Match.tag('Scalar', ({ text }) => (zsh ? element(ascii(text)) : Option.match(offset, { onNone: () => this.obscure({ many: false }), onSome: (at) => (at === 0 ? this : this.#hold(Content.Unset())) }))),
            Match.orElse((): Parameter => this),
        );
    }

    slice(bounds: readonly Integer[], zero: string, dialect: Dialect): Parameter {
        const [from = 0n, count] = bounds.map((bound) => (bound._tag === 'Known' ? bound.value : 0n));
        const unknown = this.obscure({ origin: Origin.Arithmetic() });
        const cut = <A extends { readonly length: number; slice: (start: number, end: number) => A }>(items: A, write: (kept: A) => Content): Parameter => {
            const begin = Number.Number(from) + (from < 0n ? items.length : 0);
            const end = (count === undefined || count < 0n ? items.length : begin) + Number.Number(count ?? 0n);
            const within = Number.between(begin, { minimum: 0, maximum: items.length });
            return within && end < begin ? unknown : this.#hold(write(items.slice(within ? begin : items.length, end)));
        };
        const refused = bounds.some(Integer.$is('Refused')) || ((count ?? 0n) < 0n && (this.content._tag === 'List' || !dialect.supports('negative')));
        return refused || !bounds.every(Integer.$is('Known'))
            ? unknown.refuse({ origin: Origin.Arithmetic(), certain: refused })
            : Match.value(this.content).pipe(
                  Match.tag('Scalar', ({ text }) => Option.match(ascii(text), { onNone: () => this.obscure({ many: false }), onSome: (plain) => cut(plain, (kept) => Content.Scalar({ text: kept })) })),
                  Match.tag('List', ({ items, spread }) => cut(this.named ? items : [zero, ...items], (kept) => Content.List({ items: kept, spread }))),
                  Match.orElse((): Parameter => this),
              );
    }

    exists(): Parameter {
        return Option.match(this.empty(false), { onNone: (): Parameter => this, onSome: (unset) => this.#hold(Content.Scalar({ text: unset ? '0' : '1' })) });
    }

    measure(): Parameter {
        return Content.$match(this.content, {
            Unset: () => this.#hold(Content.Scalar({ text: '0' })),
            Unknown: ({ origin }) => this.obscure({ many: false, origin }),
            Scalar: ({ text }) => this.set(Option.map(ascii(text), (plain) => `${plain.length}`)),
            List: ({ items }) => this.#hold(Content.Scalar({ text: `${items.length}` })),
        });
    }

    // --- [REWRITING]

    remove(pattern: Field, cut: (step: number, length: number) => readonly [start: number, end: number]): Parameter {
        return this.map((text) => {
            const cuts = Iterable.makeBy((step) => cut(step, text.length), { length: text.length + 1 });
            return Option.map(first(text, pattern, cuts), Option.match({ onNone: () => text, onSome: ([start, end]) => `${text.slice(0, start)}${text.slice(end)}` }));
        });
    }

    replace(pattern: Field, mark: Option.Option<'#' | '%' | '/'>, put: (match: string) => Option.Option<string>): Parameter {
        return this.map((text) => {
            const longest = Iterable.makeBy(
                (at) =>
                    first(
                        text,
                        pattern,
                        Iterable.makeBy((back) => [at, text.length - back] as const, { length: Option.contains(mark, '%') ? 1 : text.length - at + 1 }),
                    ),
                { length: Option.contains(mark, '#') ? 1 : text.length + 1 },
            );
            return Option.flatMap(Option.all(longest), (found) => {
                const matches = Array.getSomes(found).filter(([at, end]) => end > at || Option.exists(mark, (held) => held !== '/'));
                const [cursor, parts] = Array.mapAccum(Option.contains(mark, '/') ? matches : Array.take(matches, 1), 0, (from, [at, end]) => (at < from ? [from, Option.some('')] : [end, Option.map(put(text.slice(at, end)), (written) => `${text.slice(from, at)}${written}`)]));
                return Option.map(Option.all(parts), (kept) => `${kept.join('')}${text.slice(cursor)}`);
            });
        });
    }

    recase(change: (text: string) => string): Parameter {
        return this.map(flow(ascii, Option.map(change)));
    }

    modify(letter: string, pwd: Option.Option<string>): Parameter {
        return Option.match(Record.get(modifiers, letter), { onNone: () => this.obscure(), onSome: (modifier) => this.map((text) => modifier(text, pwd)) });
    }

    flag(written: string, quoted: boolean): Option.Option<Parameter> {
        const letters = written
            .matchAll(/(?<letter>[ULf@])|(?<letter>[sj])(?:\((?<held>[^)]*)\)|\[(?<held>[^\]]*)\]|\{(?<held>[^}]*)\}|<(?<held>[^>]*)>|(?<edge>[^([{<])(?<held>.*?)\k<edge>)|.+/gsu)
            .map(({ groups: { letter, held = '' } = {} }: RegExpExecArray) => Option.map(Option.fromUndefinedOr(letter), (flag) => [flag, held] as const));
        return Option.map(Option.all(letters), (entries) => {
            const { U, L, f, j, s, '@': apart } = Record.fromEntries(entries.toReversed());
            const joined = this.content._tag === 'List' && j !== undefined ? this.#hold(Content.Scalar({ text: this.content.items.join(j) })) : this;
            const part = (by: string, items: readonly string[]) => {
                const parts = items.flatMap((item) => item.split(by));
                const kept = quoted && apart === undefined ? parts.filter((item, at) => item !== '' || at === 0 || at === parts.length - 1) : parts;
                return by === '' ? joined.obscure({ many: true }) : joined.#hold(Content.List({ items: kept, spread: true }));
            };
            const split = UndefinedOr.match(f === undefined ? s : '\n', {
                onUndefined: () => (apart !== undefined && joined.content._tag === 'List' ? joined.spread(true) : joined),
                onDefined: (by) => Content.$match(joined.content, { Scalar: ({ text }) => part(by, [text]), List: ({ items }) => part(by, items), Unset: () => joined.spread(true), Unknown: () => joined.spread(true) }),
            });
            return Match.value({ U, L }).pipe(
                Match.when({ U: Match.string }, () => split.recase(String.toUpperCase)),
                Match.when({ L: Match.string }, () => split.recase(String.toLowerCase)),
                Match.orElse(() => split),
            );
        });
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ascii = Option.liftPredicate((text: string) => /^\p{ASCII}*$/u.test(text));
const trailingSlash = /(?<!\/)\/+$/u;
const modifiers: Record.ReadonlyRecord<string, (text: string, pwd: Option.Option<string>) => Option.Option<string>> = {
    t: (text) => {
        const path = text.replace(trailingSlash, '');
        return Option.some(path.slice(path.lastIndexOf('/') + 1));
    },
    h: (text) => {
        const path = text.replace(trailingSlash, '');
        const slash = path.lastIndexOf('/');
        const head = slash === -1 ? '' : path.slice(0, slash).replace(trailingSlash, '');
        return Option.some(head || (text.startsWith('/') ? '/' : '.'));
    },
    r: (text) => Option.some(text.replace(/\.[^./]*$/u, '')),
    e: (text) => Option.some(/(?<=\.)[^./]*$/u.exec(text)?.[0] ?? ''),
    l: (text) => Option.map(ascii(text), String.toLowerCase),
    u: (text) => Option.map(ascii(text), String.toUpperCase),
    a: (text, pwd) => Option.flatMap(text.startsWith('/') || text === '' ? Option.some('/') : pwd, (base) => Field.known(text).resolve(Field.known(base)).text),
};
const first = <A extends readonly [start: number, end: number]>(text: string, pattern: Field, spans: Iterable<A>): Option.Option<Option.Option<A>> =>
    Array.findFirst(spans, (span) => Option.liftPredicate(pattern.matches(text.slice(...span)), (verdict) => !Option.contains(verdict, false)).pipe(Option.map(Option.as(Option.some(span))))).pipe(Option.getOrElse(() => Option.some(Option.none())));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Parameter };
