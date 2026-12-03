import { Array, Data, Option, Record } from 'effect';
import type { Opened } from '#/messages';
import { type Card, neighbor } from '#/tabs/recency';

// --- [TYPES] ---------------------------------------------------------------------------

interface Open {
    readonly cards: Array.NonEmptyReadonlyArray<Card>;
    readonly current: number;
    readonly selected: Option.Option<number>;
}
type Outcome = Data.TaggedEnum<{ Switched: { readonly card: Card }; Kept: object; Left: object }>;
type Switcher = Data.TaggedEnum<{ Held: Open; Pinned: Open & { readonly query: string; readonly ranked: readonly number[] }; Done: { readonly outcome: Outcome } }>;
type Live = Data.TaggedEnum.Value<Switcher, 'Held' | 'Pinned'>;
type Input = Data.TaggedEnum<{
    Step: { readonly by: number };
    Point: { readonly id: number };
    Release: object;
    Pin: object;
    Query: { readonly text: string; readonly ranked: readonly number[] };
    Escape: object;
    Enter: object;
    Choose: { readonly id: number };
    Outside: object;
    Leave: object;
    Removed: { readonly id: number };
    Updated: { readonly tab: Card['tab'] };
}>;

// --- [MODELS] --------------------------------------------------------------------------

const Outcome = Data.taggedEnum<Outcome>();
const Switcher = Data.taggedEnum<Switcher>();
const Input = Data.taggedEnum<Input>();

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SELECTION]

const shown = (state: Live): readonly Card[] => (Switcher.$is('Pinned')(state) ? state.ranked.flatMap((id) => state.cards.filter(({ tab }) => tab.id === id)) : state.cards);

const at = (cards: readonly Card[], id: number): number => cards.findIndex(({ tab }) => tab.id === id);

const next = (cards: readonly Card[], from: number, by: number): Option.Option<number> => (Array.isReadonlyArrayNonEmpty(cards) ? Option.some(neighbor(cards, from, by).tab.id) : Option.none());

// --- [TRANSITION]

const pinned = (open: Open): Switcher => Switcher.Pinned({ ...open, query: '', ranked: open.cards.map(({ tab }) => tab.id) });

const opened = (cards: Open['cards'], current: number, { by, held }: typeof Opened.Type): Switcher => {
    const open = { cards, current, selected: next(cards, at(cards, current), by) };
    return held ? Switcher.Held(open) : pinned(open);
};

const switched = (state: Live, selected: Option.Option<number>): Switcher =>
    Option.match(
        Option.flatMap(selected, (id) => Array.findFirst(state.cards, ({ tab }) => tab.id === id)),
        { onNone: () => state, onSome: (card) => Switcher.Done({ outcome: Outcome.Switched({ card }) }) },
    );

const transition = (state: Switcher, input: Input): Switcher =>
    Switcher.$is('Done')(state)
        ? state
        : Input.$match(input, {
              Step: ({ by }) => {
                  const cards = shown(state);
                  return { ...state, selected: next(cards, Option.match(state.selected, { onNone: () => -1, onSome: (id) => at(cards, id) }), by) };
              },
              Point: ({ id }) => ({ ...state, selected: Option.some(id) }),
              Release: () => (Switcher.$is('Held')(state) ? switched(state, state.selected) : state),
              Pin: () => (Switcher.$is('Held')(state) ? pinned(state) : state),
              Query: ({ text, ranked }) => Switcher.Pinned({ ...state, query: text, ranked, selected: Array.head(ranked) }),
              Escape: () => (Switcher.$is('Pinned')(state) && state.query !== '' ? pinned({ ...state, selected: next(state.cards, at(state.cards, state.current), 1) }) : Switcher.Done({ outcome: Outcome.Kept() })),
              Enter: () => switched(state, state.selected),
              Choose: ({ id }) => switched(state, Option.some(id)),
              Outside: () => Switcher.Done({ outcome: Outcome.Kept() }),
              Leave: () => Switcher.Done({ outcome: Outcome.Left() }),
              Removed: ({ id }) =>
                  Array.match(
                      state.cards.filter(({ tab }) => tab.id !== id),
                      {
                          onEmpty: () => Switcher.Done({ outcome: Outcome.Left() }),
                          onNonEmpty: (cards) => ({ ...state, cards, selected: Option.flatMap(state.selected, (selected) => (selected === id ? next(shown({ ...state, cards }), at(shown(state), id) - 1, 1) : Option.some(selected))) }),
                      },
                  ),
              Updated: ({ tab }) => ({ ...state, cards: Array.map(state.cards, (card) => (card.tab.id === tab.id ? { ...card, tab } : card)) }),
          });

// --- [KEYS]

const unheld = ({ altKey, ctrlKey, metaKey }: Pick<MouseEvent, 'altKey' | 'ctrlKey' | 'metaKey'>): boolean => !(altKey || ctrlKey || metaKey);

const typed = (code: string, layout: Option.Option<ReadonlyMap<string, string>>): Option.Option<Input> =>
    Option.match(layout, {
        onNone: () => (code.startsWith('Key') ? Option.some(Input.Pin()) : Option.none()),
        onSome: (letters) =>
            Option.fromUndefinedOr(letters.get(code)).pipe(
                Option.filter((text) => /^[\p{L}\p{Nd}]$/u.test(text)),
                Option.map((text) => Input.Query({ text, ranked: [] })),
            ),
    });

const key = (event: KeyboardEvent, state: Switcher, layout: Option.Option<ReadonlyMap<string, string>>, rtl: boolean): Option.Option<Input> => {
    const up = event.type === 'keyup';
    const ends = { Enter: Input.Enter(), Escape: Input.Escape() };
    return event.isComposing
        ? Option.none()
        : Switcher.$match(state, {
              Held: () => {
                  if (unheld(event)) {
                      return Option.some(up ? Input.Release() : Input.Pin());
                  }
                  return up ? Option.none() : Option.orElse(Record.get<string, Input>({ ...ends, ArrowLeft: Input.Step({ by: rtl ? 1 : -1 }), ArrowRight: Input.Step({ by: rtl ? -1 : 1 }) }, event.key), () => typed(event.code, layout));
              },
              Pinned: () => (up ? Option.none() : Record.get<string, Input>({ ...ends, ArrowDown: Input.Step({ by: 1 }), ArrowUp: Input.Step({ by: -1 }), Tab: Input.Step({ by: event.shiftKey ? -1 : 1 }) }, event.key)),
              Done: () => Option.none(),
          });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Input, key, type Live, type Open, opened, Outcome, shown, Switcher, transition, unheld };
