import { Array, Data, flow, HashSet, Iterable, Number, Option, Record, String } from 'effect';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import type { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const finalComponent = /(?<!\/)(?:\/+|^)(?<name>[^\/]+)\/*$/v;
const literal = HashSet.make(Origin.Literal());

// --- [TYPES] ---------------------------------------------------------------------------

class Parameter extends Data.Class<{ readonly items: Option.Option<readonly string[]>; readonly list: boolean; readonly spread: boolean; readonly origins: HashSet.HashSet<Origin> }> {
    static readonly unset = new Parameter({ items: Option.some([]), list: false, spread: false, origins: literal });

    static of(text: string): Parameter {
        return new Parameter({ ...Parameter.unset, items: Option.some([text]) });
    }

    static fromItems(items: readonly string[]): Parameter {
        return new Parameter({ ...Parameter.unset, items: Option.some(items), list: true });
    }

    static unknown(origins: Iterable<Origin> = [], list = false): Parameter {
        return new Parameter({ items: Option.none(), list, spread: false, origins: HashSet.fromIterable(origins) });
    }

    static from(text: Option.Option<string>, origins?: Iterable<Origin>): Parameter {
        return Option.match(text, { onNone: () => Parameter.unknown(origins), onSome: Parameter.of });
    }

    static collect(items: readonly Parameter[]): Parameter {
        const texts = Option.all(items.map(({ text }) => text));
        return Option.match(texts, {
            onNone: () =>
                Parameter.unknown(
                    Iterable.flatMap(items, ({ origins }) => origins),
                    true,
                ),
            onSome: Parameter.fromItems,
        });
    }

    // --- [READING]

    get text(): Option.Option<string> {
        return this.list ? Option.none() : Option.flatMap(this.items, Array.head);
    }

    isEmpty(colon: boolean, { isZsh }: Dialect): Option.Option<boolean> {
        return Option.map(this.items, (items) => (items.length === 0 ? colon || !this.list || !isZsh : colon && items.length === 1 && items[0] === '' && !(isZsh && this.list && this.spread)));
    }

    referTo(name: string): Parameter {
        return this.#with({ spread: name === '@', origins: HashSet.make(Origin.Variable({ name, origins: Option.isSome(this.items) ? HashSet.empty() : this.origins })) });
    }

    // --- [WRITING]

    set(text: Option.Option<string>): Parameter {
        return this.#with({ items: Option.map(text, Array.of), list: false });
    }

    toUnknown({ list = this.list, origins = this.origins }: Partial<Pick<Parameter, 'list' | 'origins'>> = {}): Parameter {
        return this.#with({ items: Option.none(), list, origins });
    }

    append(added: Parameter): Parameter {
        const list = added.list || this.list;
        return this.#write(added, list, (items, more) => Option.some(list ? [...items, ...more] : [[...items, ...more].join('')]));
    }

    put(position: Option.Option<bigint>, added: Parameter, append: boolean, dialect: Dialect): Parameter {
        const slot = dialect.isZsh && !this.list ? Option.none() : place(position, dialect);
        return this.#write(added, true, (items, [text = '']) => Option.map(Option.filter(slot, Number.between({ minimum: 0, maximum: items.length })), (index) => items.toSpliced(index, 1, `${append ? (items[index] ?? '') : ''}${text}`)));
    }

    #write(added: Parameter, list: boolean, change: (items: readonly string[], more: readonly string[]) => Option.Option<readonly string[]>): Parameter {
        const items = Option.flatMap(Option.all([this.items, added.items]), ([current, more]) => change(current, more));
        return new Parameter({ ...Parameter.unset, items, list, origins: Option.isSome(items) ? literal : HashSet.union(this.origins, added.origins) });
    }

    #with(change: Partial<Pick<Parameter, 'items' | 'list' | 'spread' | 'origins'>>): Parameter {
        return new Parameter({ ...this, ...change });
    }

    // --- [SELECTING]

    first(): Parameter {
        return this.#with({ items: Option.map(this.items, Array.take(1)), list: false });
    }

    all(spread: boolean): Parameter {
        return this.#with({ list: true, spread });
    }

    index(position: Option.Option<bigint>, dialect: Dialect): Parameter {
        const isText = dialect.isZsh && !this.list && !Option.exists(this.items, Array.isReadonlyArrayEmpty);
        const places = isText ? this.text.pipe(Option.flatMap(ascii), Option.map(Array.fromIterable)) : this.items;
        return this.#with({ items: Option.zipWith(places, place(position, dialect), (items, index) => Array.fromNullishOr(items.at(index) ?? (isText ? '' : undefined))), list: false });
    }

    slice([from = 0n, count]: readonly bigint[], zero: readonly string[], { isZsh }: Dialect): Parameter {
        const cut = <A extends { readonly length: number; slice: (start: number, end: number) => A }>(whole: A): Option.Option<A> => {
            const begin = Number.Number(from) + (from < 0n ? whole.length : 0);
            const end = (count === undefined || count < 0n ? whole.length : begin) + Number.Number(count ?? 0n);
            const isWithin = Number.between(begin, { minimum: 0, maximum: whole.length });
            return (isWithin || isZsh) && end < begin ? Option.none() : Option.some(whole.slice(isWithin ? begin : whole.length, end));
        };
        return this.list ? this.#with({ items: Option.flatMap(this.items, (items) => cut([...zero, ...items])) }) : this.map(flow(ascii, Option.flatMap(cut)));
    }

    exists(dialect: Dialect): Parameter {
        return this.set(Option.map(this.isEmpty(false, dialect), (unset) => (unset ? '0' : '1')));
    }

    measure(): Parameter {
        return this.set(this.list ? Option.map(this.items, ({ length }) => `${length}`) : Option.flatMap(this.items, ([text = '']) => Option.map(ascii(text), ({ length }) => `${length}`)));
    }

    // --- [TRANSFORMING]

    map(change: (text: string) => Option.Option<string>): Parameter {
        return this.#with({ items: Option.flatMap(this.items, (items) => Option.all(items.map(change))) });
    }

    remove(pattern: Field, cut: (step: number, length: number) => readonly [start: number, end: number]): Parameter {
        return this.map((text) => {
            const cuts = Iterable.makeBy((step) => cut(step, text.length), { length: text.length + 1 });
            return Option.map(findSpan(text, pattern, cuts), Option.match({ onNone: () => text, onSome: ([start, end]) => `${text.slice(0, start)}${text.slice(end)}` }));
        });
    }

    replace(pattern: Field, anchor: Option.Option<'#' | '%' | '/'>, put: (match: string) => Option.Option<string>): Parameter {
        return this.map((text) => {
            const longest = Iterable.makeBy(
                (start) =>
                    findSpan(
                        text,
                        pattern,
                        Iterable.makeBy((back) => [start, text.length - back] as const, { length: Option.contains(anchor, '%') ? 1 : text.length - start + 1 }),
                    ),
                { length: Option.contains(anchor, '#') ? 1 : text.length + 1 },
            );
            return Option.flatMap(Option.all(longest), (spans) => {
                const matches = Array.getSomes(spans).filter(([start, end]) => end > start || Option.exists(anchor, (mark) => mark !== '/'));
                const [cursor, parts] = Array.mapAccum(Option.contains(anchor, '/') ? matches : Array.take(matches, 1), 0, (from, [start, end]) => (start < from ? [from, Option.some('')] : [end, Option.map(put(text.slice(start, end)), (replacement) => `${text.slice(from, start)}${replacement}`)]));
                return Option.map(Option.all(parts), (replacements) => `${replacements.join('')}${text.slice(cursor)}`);
            });
        });
    }

    recase(change: (text: string) => string): Parameter {
        return this.map(flow(ascii, Option.map(change)));
    }

    modify(letter: string, pwd: Option.Option<string>): Parameter {
        return Option.match(Record.get(modifiers, letter), { onNone: () => this.toUnknown(), onSome: (modifier) => this.map((text) => modifier(text, pwd)) });
    }

    flag(flags: string, quoted: boolean): Option.Option<Parameter> {
        const letters = flags
            .matchAll(/(?<letter>[@LUf])|(?<letter>[js])(?:\((?<value>[^\)]*)\)|\[(?<value>[^\]]*)\]|\{(?<value>[^\}]*)\}|<(?<value>[^>]*)>|(?<edge>[^\(<\[\{])(?<value>.*?)\k<edge>)|.+/gsv)
            .map(({ groups: { letter, value = '' } = {} }: RegExpExecArray) => Option.map(Option.fromUndefinedOr(letter), (flag) => [flag, value] as const));
        return Option.map(Option.all(letters), (entries) => {
            const { U, L, f, j, s, '@': splitFlag } = Record.fromEntries(entries.toReversed());
            const parameter = this.list && j !== undefined ? this.set(Option.map(this.items, Array.join(j))) : this;
            const separator = f === undefined ? s : '\n';
            const cut = (by: string) => (items: readonly string[]) => {
                const parts = items.flatMap((item) => item.split(by));
                return quoted && splitFlag === undefined ? parts.filter((item, index) => item !== '' || index === 0 || index === parts.length - 1) : parts;
            };
            const split = separator === undefined ? parameter : parameter.#with({ items: separator === '' ? Option.none() : Option.map(parameter.items, cut(separator)) });
            const spread = separator !== undefined || (splitFlag !== undefined && parameter.list) ? split.all(true) : split;
            const toUpper = U === undefined ? undefined : String.toUpperCase;
            const change = toUpper ?? (L === undefined ? undefined : String.toLowerCase);
            return change === undefined ? spread : spread.recase(change);
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const place = (position: Option.Option<bigint>, { options: { ksharrays } }: Dialect) => Option.flatMap(position, (value) => (value !== 0n || ksharrays ? Option.some(Number.Number(value) - (value < 0n || ksharrays ? 0 : 1)) : Option.none()));
const ascii = Option.liftPredicate((text: string) => /^\p{ASCII}*$/v.test(text));
const modifiers: Record.ReadonlyRecord<string, (text: string, pwd: Option.Option<string>) => Option.Option<string>> = {
    t: (text) => Option.some(finalComponent.exec(text)?.groups?.['name'] ?? ''),
    h: (text) => Option.some(text.slice(0, finalComponent.exec(text)?.index ?? 0) || (text.startsWith('/') ? '/' : '.')),
    r: (text) => Option.some(text.replace(/\.[^.\/]*$/v, '')),
    e: (text) => Option.some(/(?<=\.)[^.\/]*$/v.exec(text)?.[0] ?? ''),
    l: (text) => Option.map(ascii(text), String.toLowerCase),
    u: (text) => Option.map(ascii(text), String.toUpperCase),
    a: (text, pwd) => Option.flatMap(text.startsWith('/') || text === '' ? Option.some('/') : pwd, (base) => Field.known(text).resolve(Field.known(base)).text),
};
const findSpan = <A extends readonly [start: number, end: number]>(text: string, pattern: Field, spans: Iterable<A>): Option.Option<Option.Option<A>> =>
    Array.findFirst(spans, (span) => Option.liftPredicate(pattern.matches(text.slice(...span)), (verdict) => !Option.contains(verdict, false)).pipe(Option.map(Option.as(Option.some(span))))).pipe(Option.getOrElse(() => Option.some(Option.none())));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Parameter };
