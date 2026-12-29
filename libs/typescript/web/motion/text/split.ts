import { Array, Effect, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { Html, HtmlMount } from 'effect/ui/html';
import { TextSegmentation } from '#/text/segmentation';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ text: Schema.String, unit: Schema.Literals(['word', 'grapheme', 'line']), locale: Schema.optionalKey(Schema.String), reveal: Schema.optionalKey(Schema.Literals(['load', 'progress'])), stagger: Schema.optionalKey(Schema.Literals(['first', 'last', 'center', 'edges', 'random'])) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const runsOf = ({ words }: TextSegmentation) => Array.match(words, { onEmpty: () => [], onNonEmpty: Array.groupWith((left, right) => (left.kind === 'space') === (right.kind === 'space')) });

const blockOf = (element: HTMLElement): Element => (element.parentElement !== null && getComputedStyle(element).display === 'inline' ? blockOf(element.parentElement) : element);

const Lines = Mount.makeStream('SplitTextLines', {}, (node: HTMLElement) =>
    HtmlMount.size(blockOf(node)).pipe(
        Stream.tap(() =>
            Effect.sync(() => {
                const units = node.querySelectorAll<HTMLElement>('.part-SplitText-unit');
                const lines = Map.groupBy(units, (unit) => unit.parentElement?.getBoundingClientRect().top);
                [...lines.values()].forEach((line, index) =>
                    line.forEach((unit) => {
                        unit.style.setProperty('--stagger-index', `${index}`);
                        unit.style.setProperty('--stagger-count', `${lines.size}`);
                    }),
                );
            }),
        ),
        Stream.drain,
    ),
);

const SplitText = Object.assign(
    Html.component({ name: 'SplitText', props: Options, model: Schema.Null, message: Schema.Never }).make({
        init: () => null,
        update: ($) => $.model,
        view: (h) => {
            const { text, unit, locale, reveal, stagger = 'first' } = h.props;
            const segmentation = TextSegmentation.of(text, locale);
            const [count, runs] = Array.mapAccum(runsOf(segmentation), 0, (start, words) => {
                const run = words.map((word) => word.text).join('');
                const letters = unit === 'grapheme' ? words.flatMap((word) => segmentation.letters(word)).map((letter) => letter.text) : [run];
                const units = words[0].kind === 'space' ? [] : letters;
                return [start + units.length, { run, start, units }] as const;
            });
            const runViews = runs.map(({ run, start, units }) =>
                units.length === 0
                    ? run
                    : h.span
                          .key(`${start}`)
                          .attrs({ class: 'part-word part-SplitText-word', 'data-stagger': stagger })
                          .children(
                              units.map((content, offset) =>
                                  h.span
                                      .key(`${offset}`)
                                      .attrs({ class: 'part-unit part-SplitText-unit', 'data-presence': reveal === 'load' ? 'added' : undefined, 'data-reveal': reveal === 'progress' ? reveal : undefined })
                                      .style({ '--stagger-index': `${start + offset}`, '--stagger-count': `${count}` })
                                      .children(content),
                              ),
                          ),
            );
            const root = h.span.class('part-root', 'part-SplitText-root').children(h.span.attr('data-visually-hidden', '').children(text), h.span.attr('aria-hidden', 'true').children(runViews));
            return unit === 'line' ? root.onMount(Lines()) : root;
        },
    }),
    { Options },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SplitText };
