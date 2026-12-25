import { translate } from '@rasm/intl/translate';
import { Array, Effect, Equal, Formatter, MutableRef, Option, Predicate, Record, Stream } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Mount, Renderer } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { decorate } from '#/decorate';
import type { ListItem } from '#/display/list-item';
import type { InputField } from '#/input/field';
import { LocaleProvider, type Localized } from '#/localization';

// --- [TYPES] ---------------------------------------------------------------------------

interface OptionItem<Value, Msg, R> extends ListItem<Msg, R> {
    readonly id?: string | undefined;
    readonly value: Value;
    readonly keywords?: readonly string[] | undefined;
    readonly group?: string | undefined;
}

interface OptionRow<Value, Msg, R> extends OptionItem<Value, Msg, R> {
    readonly id: string;
}

type OptionList<Value, Msg, R> = readonly OptionItem<Value, Msg, R>[] | Readonly<Record<Value & string, string>>;

type OptionSelection<Value, Msg, R = never> = { readonly options: OptionList<Value, Msg, R> | AsyncResult.AsyncResult<OptionList<Value, Msg, R>, unknown>; readonly selectedOptions?: OptionList<Value, Msg, R> | undefined } & (
    | (InputField<NoInfer<Value>, Msg, R> & { readonly multiple?: false | undefined })
    | (InputField<readonly NoInfer<Value>[], Msg, R> & { readonly multiple: true; readonly limit?: number | undefined })
);

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    { clear: (label: string) => `Clear ${label}`, limit: (count: number, format) => `At most ${format.number(count)}`, select: 'Select results', deselect: 'Deselect results', loading: 'Loading', failed: 'The options could not be loaded' },
    {
        ar: { clear: (label) => `مسح ${label}`, limit: (count, format) => `${format.number(count)} كحد أقصى`, select: 'تحديد النتائج', deselect: 'إلغاء تحديد النتائج', loading: 'جارٍ التحميل', failed: 'تعذّر تحميل الخيارات' },
        fa: { clear: (label) => `پاک کردن ${label}`, limit: (count, format) => `حداکثر ${format.number(count)}`, select: 'انتخاب نتیجه‌ها', deselect: 'لغو انتخاب نتیجه‌ها', loading: 'در حال بارگذاری', failed: 'گزینه‌ها بارگذاری نشدند' },
    },
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatValue = (value: unknown) => (Predicate.isString(value) || Predicate.isNumber(value) ? `${value}` : Formatter.formatJson(value));

const isDisabled = ({ disabled = false }: Pick<ListItem<never>, 'disabled'>) => disabled !== false;

function toRows<Value, Msg, R>(options: OptionList<Value, Msg, R>): readonly OptionRow<Value, Msg, R>[];
function toRows(options: OptionList<unknown, unknown, unknown>): readonly OptionRow<unknown, unknown, unknown>[] {
    return Predicate.isIterable(options) ? Array.map(options, (option) => ({ ...option, id: option.id ?? formatValue(option.value) })) : Record.toEntries(options).map(([value, label]) => ({ id: value, value, label }));
}

const FocusField = Mount.makeStream('OptionSelection.focusField', {}, (button: HTMLElement) =>
    Stream.callback<never>(
        Effect.fnUntraced(function* () {
            const wasFocused = MutableRef.make(false);
            const field = button.closest('.part-Field-root');
            yield* Renderer.onFlush({
                before: () => {
                    MutableRef.set(wasFocused, button.ownerDocument.activeElement === button);
                },
            });
            yield* Effect.addFinalizer(() =>
                Effect.sync(() => {
                    const control = MutableRef.get(wasFocused) ? field?.querySelector<HTMLElement>(':is(.part-Field-control, .part-Field-member):not([tabindex="-1"])') : undefined;
                    control?.focus({ preventScroll: true });
                }),
            );
        }),
    ),
);

const OptionSelection = <Value, Msg, R>(h: Localized<Msg>, input: OptionSelection<Value, Msg, R>) => {
    const { options, selectedOptions = [], label, busy, required, onClear } = input;
    const text = texts(h.reads.locale);
    const states = { disabled: isDisabled(input), readOnly: busy, required };
    const isLocked = states.disabled || busy === true;
    const limit = (input.multiple === true ? input.limit : undefined) ?? Number.POSITIVE_INFINITY;
    const values: readonly Value[] = input.multiple === true ? (input.value ?? []) : Array.fromNullishOr(input.value);
    const result = AsyncResult.isAsyncResult(options) ? options : AsyncResult.success(options);
    const loaded = Option.map(AsyncResult.value(result), toRows<Value, Msg, R>);
    const loadedRows = Option.getOrElse(loaded, () => Array.empty<OptionRow<Value, Msg, R>>());
    const knownRows = [...loadedRows, ...toRows<Value, Msg, R>(selectedOptions)];
    const selectedRows: readonly OptionRow<Value, Msg, R>[] = values.map((value) => Array.findFirst(knownRows, (row) => Equal.equals(row.value, value)).pipe(Option.getOrElse(() => ({ id: formatValue(value), value, label: formatValue(value) }))));
    const selectedIds = new Set(selectedRows.map(({ id }) => id));
    const rows = values.length < limit ? loadedRows : loadedRows.map((row) => (selectedIds.has(row.id) || isDisabled(row) ? row : { ...row, disabled: text.limit(limit) }));
    const rowsById: ReadonlyMap<string, OptionRow<Value, Msg, R>> = new Map([...rows, ...selectedRows.filter((row) => row.label !== '')].map((row) => [row.id, row] as const));
    const canClear = onClear !== undefined && selectedRows.length > 0 && !isLocked;
    const failure = AsyncResult.isFailure(result) ? text.failed : undefined;
    const loadStatus = result.waiting ? text.loading : failure;
    const commit = (nextValues: readonly Value[]): Msg | undefined => (input.multiple === true ? (input.onCommit ?? input.onUpdate)?.(nextValues.slice(0, limit)) : Option.match(Array.last(nextValues), { onNone: () => onClear, onSome: (value) => (input.onCommit ?? input.onUpdate)?.(value) }));
    const select = (picked: string | readonly string[] | null): Msg | undefined => {
        const ids = Array.ensure(picked ?? []);
        const nextIds = new Set(ids);
        const previousRows = selectedRows.filter((row) => nextIds.has(row.id) || isDisabled(row));
        const addedRows = ids.filter((id) => !selectedIds.has(id)).flatMap((id) => Array.fromNullishOr(rowsById.get(id)));
        return commit([...previousRows, ...addedRows].map(({ value }) => value));
    };
    return {
        isLoaded: Option.isSome(loaded),
        rows,
        rowsById,
        selectedRows,
        states,
        value: input.multiple === true ? [...selectedIds] : (selectedRows[0]?.id ?? null),
        commit,
        select,
        toItems: (listedRows: Iterable<OptionRow<Value, Msg, R>>) => Array.fromIterable(listedRows).map((row) => ({ value: row.id, label: row.label, group: row.group, keywords: row.keywords, disabled: isDisabled(row) })),
        clearOnKey: ({ key }: Pick<Html.KeyPayload, 'key'>) => (canClear && (key === 'Backspace' || key === 'Delete') ? onClear : undefined),
        clearButton: canClear
            ? decorate(h.button.key('clear'), 'button', { variant: 'ghost', size: 'xs', shape: 'square' })
                  .attrs({ type: 'button', 'aria-label': text.clear(label) })
                  .on('click', onClear)
                  .onMount(FocusField())
                  .children(h.span.attrs({ class: 'part-cross', 'aria-hidden': 'true' }))
            : undefined,
        drawSelectAll: (visibleIds: readonly string[]) => {
            const enabledIds = new Set(visibleIds.filter((id) => !isDisabled(rowsById.get(id) ?? {})));
            const unitedIds = selectedIds.union(enabledIds);
            const isSelected = unitedIds.size === selectedIds.size;
            return input.multiple !== true || isLocked || enabledIds.size < 2 || unitedIds.size > limit
                ? undefined
                : decorate(h.button.key('select-all'), 'button', { variant: 'ghost', size: 's' })
                      .attr('type', 'button')
                      .on('mousedown', () => undefined, { preventDefault: true })
                      .on('click', () => select([...(isSelected ? selectedIds.difference(new Set(visibleIds)) : unitedIds)]))
                      .children(isSelected ? text.deselect : text.select);
        },
        loadStatus: loadStatus === undefined ? undefined : decorate(h.output.key('status'), 'description').children(loadStatus),
        describeStatus: (count: number) => {
            const { noResults, results } = LocaleProvider.text(h.reads.locale);
            return loadStatus ?? (count === 0 ? noResults : results(count));
        },
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { OptionSelection };
