import { translate } from '@rasm/intl/translate';
import { Array, Effect, Equal, Formatter, MutableRef, Option, Predicate, Record, Stream } from 'effect';
import { Mount, Renderer, type View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { decorate } from '#/decorate';
import type { ListItem } from '#/display/list-item';
import type { InputField } from '#/input/field';
import type { Localized } from '#/localization';

// --- [TYPES] ---------------------------------------------------------------------------

type OptionItem<Value, Msg = never, R = never> = ListItem<Msg, R> & { readonly value: Value; readonly keywords?: readonly string[] | undefined; readonly group?: string | undefined } & ([Value] extends [string | number] ? { readonly id?: string | undefined } : { readonly id: string });

type Options<Value, Msg = never, R = never> = readonly OptionItem<Value, Msg, R>[] | Readonly<Record<Value & string, string>>;

type OptionInput<Value, Msg, R> = (InputField<NoInfer<Value>, Msg, R> & { readonly multiple?: false | undefined }) | (InputField<readonly NoInfer<Value>[], Msg, R> & { readonly multiple: true; readonly limit?: number | undefined });

interface OptionRow<Value, Msg, R> extends ListItem<Msg, R> {
    readonly id: string;
    readonly value: Value;
    readonly keywords?: readonly string[] | undefined;
    readonly group?: string | undefined;
}

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    { clear: (label: string) => `Clear ${label}`, limit: (count: number, format) => `At most ${format.number(count)}`, select: 'Select results', deselect: 'Deselect results' },
    {
        ar: { clear: (label) => `مسح ${label}`, limit: (count, format) => `${format.number(count)} كحد أقصى`, select: 'تحديد النتائج', deselect: 'إلغاء تحديد النتائج' },
        fa: { clear: (label) => `پاک کردن ${label}`, limit: (count, format) => `حداکثر ${format.number(count)}`, select: 'انتخاب نتیجه‌ها', deselect: 'لغو انتخاب نتیجه‌ها' },
    },
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatValue = (value: unknown) => (Predicate.isString(value) || Predicate.isNumber(value) ? `${value}` : Formatter.formatJson(value));

const isDisabled = ({ disabled = false }: Pick<ListItem<never>, 'disabled'>) => disabled !== false;

const isLocked = ({ disabled, busy = false }: Pick<InputField<unknown, never>, 'disabled' | 'busy'>) => busy || isDisabled({ disabled });

function toRows<Value, Msg, R>(options: Options<Value, Msg, R>): readonly OptionRow<Value, Msg, R>[];
function toRows(options: readonly (Omit<OptionRow<unknown, unknown, unknown>, 'id'> & { readonly id?: string | undefined })[] | Readonly<Record<string, string>>): readonly OptionRow<unknown, unknown, unknown>[] {
    return Predicate.isIterable(options) ? Array.map(options, (option) => ({ ...option, id: option.id ?? formatValue(option.value) })) : Record.toEntries(options).map(([value, label]) => ({ id: value, value, label }));
}

const FocusField = Mount.makeStream('OptionSelection.focusField', {}, (button: HTMLElement) =>
    Stream.callback<never>(
        Effect.fnUntraced(function* () {
            const wasFocused = MutableRef.make(false);
            const field = button.closest('[part~="Field-root"]');
            yield* Renderer.onFlush({
                before: () => {
                    MutableRef.set(wasFocused, button.ownerDocument.activeElement === button);
                },
            });
            yield* Effect.addFinalizer(() =>
                Effect.sync(() => {
                    const control = MutableRef.get(wasFocused) ? field?.querySelector<HTMLElement>(':is([part~="Field-control"], [part~="Field-member"]):not([tabindex="-1"])') : undefined;
                    control?.focus({ preventScroll: true });
                }),
            );
        }),
    ),
);

class OptionSelection<Value, Msg, R> {
    readonly #input: OptionInput<Value, Msg, R>;
    readonly rows: readonly OptionRow<Value, Msg, R>[];
    readonly selectedRows: readonly OptionRow<Value, Msg, R>[];
    readonly selectedIds: readonly string[];
    readonly #text: ReturnType<typeof texts>;
    constructor(input: OptionInput<Value, Msg, R>, options: Options<Value, Msg, R>, locale: Intl.Locale | undefined, selectedOptions: Options<Value, Msg, R> = []) {
        this.#input = input;
        this.#text = texts(locale);
        const rows = toRows(options);
        const values: readonly Value[] = input.multiple === true ? (input.value ?? []) : Array.fromNullishOr(input.value);
        const knownRows = [...rows, ...toRows(selectedOptions)];
        this.selectedRows = values.map((value) => Array.findFirst(knownRows, (row) => Equal.equals(row.value, value)).pipe(Option.getOrElse(() => ({ id: formatValue(value), value, label: formatValue(value) }))));
        this.selectedIds = this.selectedRows.map(({ id }) => id);
        const selectedIds = new Set(this.selectedIds);
        const limitText = input.multiple === true && input.limit !== undefined && values.length >= input.limit ? this.#text.limit(input.limit) : undefined;
        this.rows = limitText === undefined ? rows : rows.map((row) => (selectedIds.has(row.id) || isDisabled(row) ? row : { ...row, disabled: limitText }));
    }
    get items() {
        return this.rows.map(({ id, label, group, ...row }) => ({ value: id, label, group, disabled: isDisabled(row) }));
    }
    get groups() {
        return Array.match(this.rows, { onEmpty: () => [], onNonEmpty: (rows) => Array.groupWith(rows, (left, right) => left.group === right.group).map((group) => ({ label: group[0].group, rows: group })) });
    }
    get(id: string): Option.Option<OptionRow<Value, Msg, R>> {
        return Array.findFirst([...this.rows, ...this.selectedRows], (row) => row.id === id);
    }
    select(ids: readonly string[]): Msg | undefined {
        const nextIds = new Set(ids);
        const previous = this.selectedRows.filter((row) => nextIds.has(row.id) || isDisabled(row));
        const addedOptions = ids.filter((id) => !this.selectedIds.includes(id)).flatMap((id) => Array.fromOption(this.get(id)));
        return this.commit([...previous, ...addedOptions].map(({ value }) => value));
    }
    respond(event: { readonly _tag: string; readonly value?: unknown }, onHighlight: ((value: Value | null) => Msg) | undefined): Msg | undefined {
        const ids = Array.ensure(event.value).filter(Predicate.isString);
        const handlers: Readonly<Record<string, () => Msg | undefined>> = {
            Picked: () => this.select(ids),
            Highlighted: () =>
                onHighlight?.(
                    Array.head(ids).pipe(
                        Option.flatMap((id) => this.get(id)),
                        Option.map(({ value }) => value),
                        Option.getOrNull,
                    ),
                ),
        };
        return handlers[event._tag]?.();
    }
    commit(values: readonly Value[]): Msg | undefined {
        const input = this.#input;
        return input.multiple === true
            ? (input.onCommit ?? input.onUpdate)?.(values.slice(0, input.limit))
            : Array.last(values).pipe(
                  Option.map((value) => (input.onCommit ?? input.onUpdate)?.(value)),
                  Option.getOrElse(() => input.onClear),
              );
    }
    drawClearButton(h: Localized<Msg>): View.Content<Msg> | undefined {
        const { onClear, label } = this.#input;
        return onClear === undefined || this.selectedRows.length === 0 || isLocked(this.#input)
            ? undefined
            : decorate(h.button.key('clear'), 'button', { variant: 'ghost', size: 'xs', shape: 'square' })
                  .attrs({ type: 'button', 'aria-label': this.#text.clear(label) })
                  .on('click', onClear)
                  .onMount(FocusField())
                  .children(h.span.attrs({ part: 'cross', 'aria-hidden': 'true' }));
    }
    clearOnKey = ({ key }: Pick<Html.KeyPayload, 'key'>): Msg | undefined => (this.selectedRows.length > 0 && !isLocked(this.#input) && (key === 'Backspace' || key === 'Delete') ? this.#input.onClear : undefined);
    drawSelectAll(h: Localized<Msg>, visibleIds: readonly string[]): View.Content<Msg> | undefined {
        const input = this.#input;
        const enabledRows = visibleIds.flatMap((id) => Array.fromOption(this.get(id))).filter((row) => !isDisabled(row));
        const unselectedRows = enabledRows.filter(({ id }) => !this.selectedIds.includes(id));
        const exceedsLimit = input.multiple === true && this.selectedRows.length + unselectedRows.length > (input.limit ?? Number.POSITIVE_INFINITY);
        const visible = new Set(visibleIds);
        return input.multiple !== true || isLocked(input) || enabledRows.length < 2 || exceedsLimit
            ? undefined
            : decorate(h.button.key('select-all'), 'button', { variant: 'ghost', size: 's' })
                  .attr('type', 'button')
                  .on('mousedown', () => undefined, { preventDefault: true })
                  .on('click', () => this.select(unselectedRows.length === 0 ? this.selectedIds.filter((id) => !visible.has(id)) : [...this.selectedIds, ...unselectedRows.map(({ id }) => id)]))
                  .children(unselectedRows.length === 0 ? this.#text.deselect : this.#text.select);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { OptionSelection, type OptionInput, type Options };
