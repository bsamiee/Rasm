import { Array, Data, flow, HashSet, Iterable, Number, Option, Record, String } from 'effect';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import type { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const finalComponent = /(?<!\/)(?:\/+|^)(?<name>[^\/]+)\/*$/v;
const literal = HashSet.make(Origin.Literal());

// --- [TYPES] ---------------------------------------------------------------------------

type Span = readonly [start: number, end: number];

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
        const { source, slot, isText } = this.#locate(position, dialect);
        return source.#write(added, !isText, (items, [text = '']) => {
            const valid = isText ? slot : Option.filter(slot, Number.between({ minimum: -items.length, maximum: items.length }));
            return Option.map(valid, (index) => {
                const before = append ? (items.at(index) ?? '') : '';
                const changed = items.toSpliced(index, index < -items.length ? 0 : 1, before + text);
                return isText ? [changed.join('')] : changed;
            });
        });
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
        const { source, slot, isText } = this.#locate(position, dialect);
        return this.#with({ items: Option.zipWith(source.items, slot, (items, index) => Array.fromNullishOr(items.at(index) ?? (isText ? '' : undefined))), list: false });
    }

    #locate(position: Option.Option<bigint>, { isZsh, options: { ksharrays } }: Dialect) {
        const isText = isZsh && !this.list && !Option.exists(this.items, Array.isReadonlyArrayEmpty);
        const source = isText ? this.#with({ items: this.text.pipe(Option.flatMap(ascii), Option.map(Array.fromIterable)) }) : this;
        const slot = Option.flatMap(position, (value) => (value === 0n && !ksharrays ? Option.none() : Option.some(Number.Number(value) - (value < 0n || ksharrays ? 0 : 1))));
        return { source, slot, isText };
    }

    slice([from = 0n, count]: readonly bigint[], zero: Option.Option<string>, { isZsh }: Dialect): Parameter {
        const cut = <A extends { readonly length: number; slice: (start: number, end: number) => A }>(whole: A): Option.Option<A> => {
            const offset = Number.Number(from) + (from < 0n ? whole.length : 0) - (isZsh && Option.isSome(zero) && from > 0n ? 1 : 0);
            const begin = isZsh ? Math.max(0, offset) : offset;
            const end = (count === undefined || count < 0n ? whole.length : begin) + Number.Number(count ?? 0n);
            const isWithin = Number.between(begin, { minimum: 0, maximum: whole.length });
            return (isWithin || isZsh) && end < begin ? Option.none() : Option.some(whole.slice(isWithin ? begin : whole.length, end));
        };
        const leading = !isZsh || from === 0n ? Option.toArray(zero) : [];
        return this.list ? this.#with({ items: Option.flatMap(this.items, (items) => cut(leading.length === 0 ? items : [...leading, ...items])) }) : this.map(flow(ascii, Option.flatMap(cut)));
    }

    exists(dialect: Dialect): Parameter {
        return this.set(Option.map(this.isEmpty(false, dialect), (unset) => (unset ? '0' : '1')));
    }

    measure(): Parameter {
        return this.set(this.list ? Option.map(this.items, ({ length }) => `${length}`) : Option.flatMap(this.items, ([text = '']) => Option.map(ascii(text), ({ length }) => `${length}`)));
    }

    // --- [TRANSFORMING]

    map(change: (text: string) => Option.Option<string>): Parameter {
        return this.#with({ items: Option.flatMap(this.items, (items) => Option.all(Iterator.from(items).map(change))) });
    }

    remove(pattern: Field, cut: (step: number, length: number) => readonly [start: number, end: number]): Parameter {
        return this.map((text) => {
            const cuts = Iterable.makeBy((step) => cut(step, text.length), { length: text.length + 1 });
            return Option.match(findSpan(text, pattern, cuts), { onNone: () => Option.some(text), onSome: Option.map(([start, end]: Span) => `${text.slice(0, start)}${text.slice(end)}`) });
        });
    }

    replace(pattern: Field, mode: 'First' | 'All' | 'Prefix' | 'Suffix' | 'Whole', put: (match: string) => Option.Option<string>, { isZsh }: Dialect): Parameter {
        const literals = Option.isNone(pattern.matching) ? pattern.text : Option.none<string>();
        const begins = mode === 'Prefix' || mode === 'Whole';
        const ends = mode === 'Suffix' || mode === 'Whole';
        const anchored = begins || ends;
        return this.map((text) => {
            const { length } = text;
            const search = (from: number): Option.Option<Option.Option<Span>> =>
                Option.match(literals, {
                    onNone: () => {
                        const starts = begins ? [0] : Iterable.range(from, anchored ? length : length - 1);
                        const spans = Iterator.from(starts).flatMap((start) => Iterable.makeBy((back): Span => [start, length - back], { length: ends ? 1 : length - start + 1 }));
                        return findSpan(text, pattern, spans);
                    },
                    onSome: (needle) => {
                        const offset = mode === 'Suffix' ? length - needle.length : 0;
                        const start = anchored ? offset : text.indexOf(needle, from);
                        const matches = start >= 0 && (needle !== '' || anchored || isZsh) && (mode !== 'Whole' || needle.length === length) && (!anchored || text.startsWith(needle, start));
                        return matches ? Option.some(Option.some([start, start + needle.length] as const)) : Option.none();
                    },
                });
            const limit = Math.max(length, 1);
            const advance = ([start, end]: Span) => (start === end ? end + stepAt(text, end) : end);
            const matches = Iterable.unfold<number, Option.Option<Span>>(0, (from) =>
                from >= limit
                    ? Option.none()
                    : Option.map(search(from), (span) => {
                          const next = mode === 'All' ? Option.map(span, advance) : Option.none();
                          return [span, Option.getOrElse(next, () => limit)] as const;
                      }),
            );
            return Option.flatMap(Option.all(matches), (spans) => {
                const [cursor, parts] = Array.mapAccum(spans, 0, (from, [start, end]) => [end, Option.map(put(text.slice(start, end)), (replacement) => `${text.slice(from, start)}${replacement}`)] as const);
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

const stepAt = (text: string, index: number) => ((text.codePointAt(index) ?? 0) > 0xff_ff ? 2 : 1);
const findSpan = (text: string, pattern: Field, spans: Iterable<Span>): Option.Option<Option.Option<Span>> =>
    Iterable.findFirst(spans, (span) => {
        const matches = pattern.matches(text.slice(...span));
        return Option.contains(matches, false) ? Option.none() : Option.some(Option.as(matches, span));
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Parameter };
