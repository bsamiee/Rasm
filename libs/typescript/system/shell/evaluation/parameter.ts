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

    get many(): boolean {
        return this.content._tag === 'List' || (this.content._tag === 'Unknown' && this.content.many);
    }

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
        return Option.match(text, { onNone: () => this.obscure(false), onSome: (value) => this.#hold(Content.Scalar({ text: value })) });
    }

    obscure(many = this.many, origin: Origin = this.origin): Parameter {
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
        return this.content._tag === 'List' ? this.#hold(Array.match(this.content.items, { onEmpty: () => Content.Unset(), onNonEmpty: ([text]) => Content.Scalar({ text }) })) : this;
    }

    spread(spread: boolean): Parameter {
        return Content.$match(this.content, {
            Unset: () => this.#hold(Content.List({ items: [], spread })),
            Scalar: ({ text }) => this.#hold(Content.List({ items: [text], spread })),
            List: ({ items }) => this.#hold(Content.List({ items, spread })),
            Unknown: () => this.obscure(true),
        });
    }

    index(position: Integer, { zsh, options }: Dialect): Parameter {
        const element = (items: string | readonly string[]) => (position._tag === 'Known' && (position.value !== 0n || options.ksharrays) ? this.#hold(Content.Scalar({ text: items.at(Number.Number(position.value) - (position.value < 0n || options.ksharrays ? 0 : 1)) ?? '' })) : this.obscure(false));
        return Match.value({ content: this.content, zsh }).pipe(
            Match.when({ content: { _tag: 'List' } }, ({ content: { items } }) => (zsh || this.named ? element(items) : this.obscure(false))),
            Match.when({ content: { _tag: 'Scalar' }, zsh: true }, ({ content: { text } }) => Option.match(ascii(text), { onNone: () => this.obscure(false), onSome: element })),
            Match.when({ content: { _tag: 'Scalar' } }, () => Integer.$match(position, { Known: ({ value }) => (value === 0n ? this : this.#hold(Content.Unset())), Unknown: () => this.obscure(false), Refused: () => this.obscure(false) })),
            Match.orElse((): Parameter => this),
        );
    }

    slice(bounds: readonly Integer[], zero: string, dialect: Dialect): Parameter {
        const [from = 0n, count] = bounds.map((bound) => (bound._tag === 'Known' ? bound.value : 0n));
        const unknown = this.obscure(this.many, Origin.Arithmetic());
        const cut = <A extends { readonly length: number; slice: (start: number, end: number) => A }>(items: A, write: (kept: A) => Content): Parameter => {
            const begin = Number.Number(from) + (from < 0n ? items.length : 0);
            const end = (count === undefined || count < 0n ? items.length : begin) + Number.Number(count ?? 0n);
            const within = Number.between(begin, { minimum: 0, maximum: items.length });
            return within && end < begin ? unknown : this.#hold(write(items.slice(within ? begin : items.length, end)));
        };
        const refused = bounds.some(Integer.$is('Refused')) || ((count ?? 0n) < 0n && (this.content._tag === 'List' || !dialect.supports('negative')));
        return Match.value({ settled: !refused && bounds.every(Integer.$is('Known')), content: this.content }).pipe(
            Match.when({ settled: false }, () => unknown.refuse({ origin: Origin.Arithmetic(), certain: refused })),
            Match.when({ content: { _tag: 'Scalar' } }, ({ content: { text } }) => Option.match(ascii(text), { onNone: () => this.obscure(false), onSome: (plain) => cut(plain, (kept) => Content.Scalar({ text: kept })) })),
            Match.when({ content: { _tag: 'List' } }, ({ content: { items, spread } }) => cut(this.named ? items : [zero, ...items], (kept) => Content.List({ items: kept, spread }))),
            Match.orElse((): Parameter => this),
        );
    }

    exists(): Parameter {
        return Option.match(this.empty(false), { onNone: (): Parameter => this, onSome: (unset) => this.#hold(Content.Scalar({ text: unset ? '0' : '1' })) });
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

    remove(pattern: Field, { prefix, largest }: { readonly prefix: boolean; readonly largest: boolean }): Parameter {
        return this.map((text) => {
            const cuts = Iterable.makeBy((at) => (prefix === largest ? text.length - at : at), { length: text.length + 1 });
            const found = first(cuts, (at) => pattern.matches(prefix ? text.slice(0, at) : text.slice(at)));
            return Option.map(found, Option.match({ onNone: () => text, onSome: (at) => (prefix ? text.slice(at) : text.slice(0, at)) }));
        });
    }

    replace(pattern: Field, mark: Option.Option<'#' | '%' | '/'>, put: (match: string) => Option.Option<string>): Parameter {
        return this.map((text) => {
            const longest = Iterable.makeBy(
                (at) =>
                    first(
                        Iterable.makeBy((back) => [at, text.length - back] as const, { length: Option.contains(mark, '%') ? 1 : text.length - at + 1 }),
                        (span) => pattern.matches(text.slice(...span)),
                    ),
                { length: Option.contains(mark, '#') ? 1 : text.length + 1 },
            );
            return Option.flatMap(Option.all(longest), (found) => {
                const matches = Array.getSomes(found).filter(([at, end]) => end > at || Option.exists(mark, (held) => held !== '/'));
                const spans = Array.chop(matches, (left) => [left[0], Option.contains(mark, '/') ? Array.dropWhile(left, ([at]) => at < left[0][1]) : []]);
                const [cursor, parts] = Array.mapAccum(spans, 0, (from, [at, end]) => [end, Option.map(put(text.slice(at, end)), (written) => `${text.slice(from, at)}${written}`)]);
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
                return by === '' ? joined.obscure(true) : joined.#hold(Content.List({ items: kept, spread: true }));
            };
            const split = UndefinedOr.match(f === undefined ? s : '\n', {
                onUndefined: () => joined,
                onDefined: (by) => Content.$match(joined.content, { Scalar: ({ text }) => part(by, [text]), List: ({ items }) => part(by, items), Unset: () => joined.spread(true), Unknown: () => joined.spread(true) }),
            });
            const cased = Match.value({ U, L }).pipe(
                Match.when({ U: Match.string }, () => split.recase(String.toUpperCase)),
                Match.when({ L: Match.string }, () => split.recase(String.toLowerCase)),
                Match.orElse(() => split),
            );
            return apart !== undefined && cased.content._tag === 'List' ? cased.spread(true) : cased;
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
const modifiers: Record.ReadonlyRecord<string, (text: string, pwd: Option.Option<string>) => Option.Option<string>> = {
    t: (text) => Option.some(Array.lastNonEmpty(String.split(text.replace(/\/+$/u, ''), '/'))),
    h: (text) => Option.some(/^\/|\/[^/]/u.test(text) ? text.replace(/(?<=.)\/*[^/]*\/*$/su, '') : '.'),
    r: (text) => Option.some(text.replace(/\.[^./]*$/u, '')),
    e: (text) => Option.some(/(?<=\.)[^./]*$/u.exec(text)?.[0] ?? ''),
    l: (text) => Option.map(ascii(text), String.toLowerCase),
    u: (text) => Option.map(ascii(text), String.toUpperCase),
    a: (text, pwd) => Option.flatMap(text.startsWith('/') || text === '' ? Option.some('/') : pwd, (base) => Field.known(text).resolve(Field.known(base)).text),
};
const first = <A>(candidates: Iterable<A>, decide: (candidate: A) => Option.Option<boolean>): Option.Option<Option.Option<A>> =>
    Array.findFirst(candidates, (candidate) => Option.liftPredicate(decide(candidate), (verdict) => !Option.contains(verdict, false)).pipe(Option.map(Option.as(Option.some(candidate))))).pipe(Option.getOrElse(() => Option.some(Option.none<A>())));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Parameter };
