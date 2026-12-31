import { Array, Data, flow, HashSet, Iterable, Number, Option, Order, Record, String } from 'effect';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import type { Dialect } from '#/syntax/dialect';

// --- [VALUES] --------------------------------------------------------------------------

const finalComponent = /(?<!\/)(?:\/+|^)(?<name>[^\/]+)\/*$/v;
const literal = HashSet.make(Origin.Literal());

// --- [TYPES] ---------------------------------------------------------------------------

type Span = readonly [start: number, end: number];
type Slots = readonly (readonly [index: bigint, text: string])[];

class Parameter extends Data.Class<{ readonly slots: Option.Option<Slots>; readonly list: boolean; readonly spread: boolean; readonly origins: HashSet.HashSet<Origin> }> {
    static readonly unset = new Parameter({ slots: Option.some([]), list: false, spread: false, origins: literal });

    static of(text: string): Parameter {
        return new Parameter({ ...Parameter.unset, slots: Option.some(indexed([text])) });
    }

    static fromItems(items: readonly string[]): Parameter {
        return new Parameter({ ...Parameter.unset, slots: Option.some(indexed(items)), list: true });
    }

    static unknown(origins: Iterable<Origin> = [], list = false): Parameter {
        return new Parameter({ slots: Option.none(), list, spread: false, origins: HashSet.fromIterable(origins) });
    }

    static from(text: Option.Option<string>, origins?: Iterable<Origin>): Parameter {
        return Option.match(text, { onNone: () => Parameter.unknown(origins), onSome: Parameter.of });
    }

    static collect(items: readonly Parameter[]): Parameter {
        const texts = Option.all(items.values().map(({ text }) => text));
        return Option.match(texts, { onNone: () => Parameter.unresolved(items, true), onSome: Parameter.fromItems });
    }

    static unresolved(values: readonly Parameter[], list = values.some((value) => value.list)): Parameter {
        return Parameter.unknown(
            values.values().flatMap(({ origins }) => origins),
            list,
        );
    }

    get items(): Option.Option<readonly string[]> {
        return Option.map(this.slots, (slots) => slots.map(([, text]) => text));
    }

    get text(): Option.Option<string> {
        return this.list ? Option.none() : Option.flatMap(this.slots, (slots) => Option.fromUndefinedOr(slots[0]?.[1]));
    }

    // --- [READING]

    isEmpty(colon: boolean, { isZsh }: Dialect): Option.Option<boolean> {
        return Option.map(this.slots, (slots) => (slots.length === 0 ? colon || !this.list || !isZsh : colon && slots.length === 1 && slots[0]?.[1] === '' && !(isZsh && this.list && this.spread)));
    }

    exists(dialect: Dialect): Parameter {
        return this.set(Option.map(this.isEmpty(false, dialect), (unset) => (unset ? '0' : '1')));
    }

    measure(): Parameter {
        return this.set(this.list ? Option.map(this.slots, ({ length }) => `${length}`) : Option.flatMap(this.slots, (slots) => Option.map(ascii(slots[0]?.[1] ?? ''), ({ length }) => `${length}`)));
    }

    referTo(name: string): Parameter {
        return this.#with({ spread: name === '@', origins: HashSet.make(Origin.Variable({ name, origins: Option.isSome(this.slots) ? HashSet.empty() : this.origins })) });
    }

    // --- [WRITING]

    set(text: Option.Option<string>): Parameter {
        return this.#with({ slots: Option.map(text, (value) => indexed([value])), list: false });
    }

    toUnknown({ list = this.list, origins = this.origins }: Partial<Pick<Parameter, 'list' | 'origins'>> = {}): Parameter {
        return this.#with({ slots: Option.none(), list, origins });
    }

    append(added: Parameter): Parameter {
        const list = added.list || this.list;
        const slots = Option.zipWith(this.slots, added.items, (current, more) => (list ? [...current, ...indexed(more, extent(current))] : indexed([(current[0]?.[1] ?? '') + more.join('')])));
        return this.#written(slots, list, [added]);
    }

    assign(entries: readonly (readonly [position: Option.Option<bigint> | undefined, value: Parameter])[], dialect: Dialect): Parameter {
        const slots = Option.flatMap(this.slots, (current) => {
            const start = extent(current);
            const [, assignments] = Array.mapAccum(entries, { next: start, end: start }, ({ next, end }, [position, value]) => {
                const key = position === undefined ? Option.some(next) : Option.map(position, (index) => keyOf(index, end, dialect));
                const cursor = Option.getOrElse(key, () => next) + 1n;
                const valid = Option.filter(key, (index) => index >= 0n && (!dialect.isZsh || index <= end));
                return [{ next: cursor, end: cursor > end ? cursor : end }, Option.zipWith(valid, value.items, (index, [text = '']) => [index, text] as const)] as const;
            });
            return Option.map(Option.all(assignments), (writes) => Array.sortWith(new Map([...current, ...writes]), ([index]) => index, Order.BigInt));
        });
        return this.#written(
            slots,
            true,
            entries.values().map(([, value]) => value),
        );
    }

    put(position: Option.Option<bigint>, added: Parameter, append: boolean, dialect: Dialect): Parameter {
        const value = append ? this.index(position, dialect).append(added) : added;
        const replace = () => {
            const slots = Option.map(Option.all([Option.flatMap(this.text, ascii), Option.filter(position, (index) => index !== 0n || dialect.options.ksharrays), value.items]), ([text, index, [part = '']]) => {
                const slot = Number.Number(keyOf(index, BigInt(text.length), dialect));
                return indexed([[...text].toSpliced(Math.max(slot, 0), slot < 0 ? 0 : 1, part).join('')]);
            });
            return this.#written(slots, false, [value]);
        };
        return this.#isText(dialect) ? replace() : this.assign([[position, value]], dialect);
    }

    without(position: Option.Option<bigint>, dialect: Dialect): Parameter {
        const slots = this.#at(position, dialect, (entries, key) => entries.filter(([slot]) => slot !== key));
        return this.#with({ slots });
    }

    #written(slots: Option.Option<Slots>, list: boolean, added: Iterable<Parameter>): Parameter {
        const origins = Option.isSome(slots) ? literal : Iterable.reduce(added, this.origins, (all, value) => HashSet.union(all, value.origins));
        return new Parameter({ slots, list, origins, spread: false });
    }

    #with(change: Partial<Pick<Parameter, 'slots' | 'list' | 'spread' | 'origins'>>): Parameter {
        return new Parameter({ ...this, ...change });
    }

    // --- [SELECTING]

    all(spread: boolean, keys = false): Parameter {
        const slots = keys ? Option.map(this.slots, (entries) => indexed(entries.map(([key]) => `${key}`))) : this.slots;
        return this.#with({ slots, list: true, spread });
    }

    index(position: Option.Option<bigint>, dialect: Dialect): Parameter {
        const character = () => Option.zipWith(Option.flatMap(this.text, ascii), position, (text, index) => indexed([text[Number.Number(keyOf(index, BigInt(text.length), dialect))] ?? '']));
        const element = () => this.#at(position, dialect, (slots, key) => indexed(Array.fromNullishOr(slots.find(([slot]) => slot === key)?.[1])));
        const invalid = !dialect.options.ksharrays && Option.contains(position, 0n);
        const select = this.#isText(dialect) ? character : element;
        return this.#with({ slots: invalid ? Option.none() : select(), list: false });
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
        const array = () =>
            Option.map(this.slots, (slots) => {
                const start = from < 0n ? extent(slots) + from : from;
                const items = start < 0n ? [] : slots.filter(([key]) => key >= start).map(([, text]) => text);
                return indexed(items.slice(0, count === undefined ? undefined : Number.Number(count)));
            });
        const positional = () =>
            Option.map(
                Option.flatMap(this.items, (items) => cut([...leading, ...items])),
                (texts) => indexed(texts),
            );
        const select = isZsh || Option.isSome(zero) ? positional : array;
        return this.list ? this.#with({ slots: select() }) : this.map(flow(ascii, Option.flatMap(cut)));
    }

    #at(position: Option.Option<bigint>, dialect: Dialect, project: (slots: Slots, key: bigint) => Slots) {
        return Option.zipWith(this.slots, position, (slots, index) => project(slots, keyOf(index, extent(slots), dialect)));
    }

    #isText({ isZsh }: Dialect) {
        return isZsh && !this.list && !Option.exists(this.slots, Array.isReadonlyArrayEmpty);
    }

    // --- [TRANSFORMING]

    map(change: (text: string) => Option.Option<string>): Parameter {
        return this.#with({ slots: Option.flatMap(this.slots, (slots) => Option.all(slots.values().map(([index, text]) => Option.map(change(text), (value) => [index, value] as const)))) });
    }

    remove(pattern: Field, cut: (step: number, length: number) => readonly [start: number, end: number]): Parameter {
        return this.map((text) => {
            const cuts = Iterable.makeBy((step) => cut(step, text.length), { length: text.length + 1 });
            return Option.match(findSpan(text, pattern, cuts), { onNone: () => Option.some(text), onSome: Option.map(([start, end]: Span) => `${text.slice(0, start)}${text.slice(end)}`) });
        });
    }

    replace(pattern: Field, mode: 'First' | 'All' | 'Prefix' | 'Suffix' | 'Whole', put: (match: string) => Option.Option<string>, { isZsh }: Dialect): Parameter {
        const literals = pattern.isPattern ? Option.none<string>() : pattern.text;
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
            const split = separator === undefined ? parameter : parameter.#with({ slots: separator === '' ? Option.none() : Option.map(parameter.items, (items) => indexed(cut(separator)(items))) });
            const spread = separator !== undefined || (splitFlag !== undefined && parameter.list) ? split.all(true) : split;
            const toUpper = U === undefined ? undefined : String.toUpperCase;
            const change = toUpper ?? (L === undefined ? undefined : String.toLowerCase);
            return change === undefined ? spread : spread.recase(change);
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const indexed = (items: readonly string[], start = 0n): Slots => items.map((text, index) => [start + BigInt(index), text]);
const extent = (slots: Slots) => (slots.at(-1)?.[0] ?? -1n) + 1n;
const keyOf = (index: bigint, end: bigint, { options }: Dialect) => (index < 0n ? end + index : index - BigInt(!options.ksharrays));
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
