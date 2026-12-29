import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Icon } from '@rasm/web-ui/display/icon';
import { Localized } from '@rasm/web-ui/localized';
import { Option, Predicate, Record, Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Slider } from 'effect/ui/kit';
import { MoveHorizontal } from 'lucide';
import { Picture } from '#/view/picture';

// --- [VALUES] --------------------------------------------------------------------------

const FULL_SHARES = { before: 100, after: 0 };
const MIDPOINT = (FULL_SHARES.before + FULL_SHARES.after) / 2;

const proportions = (shares: readonly { readonly label: string; readonly share: number }[], format: Format) => format.list(shares.map(({ label, share }) => `${label} ${format.number(share / FULL_SHARES.before, { style: 'percent' })}`));

const localization = translate('en', { divider: 'Divider', proportions }, { fa: { divider: 'خط جداکننده', proportions }, ar: { divider: 'الخط الفاصل', proportions } });

// --- [TYPES] ---------------------------------------------------------------------------

const Side = Schema.Struct({ still: Picture.Still, label: Schema.NonEmptyString });

const Share = Schema.Finite.check(Schema.isBetween({ minimum: FULL_SHARES.after, maximum: FULL_SHARES.before }));

const Point = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const Message = UiSchema.TaggedEnum({ Pressed: { touch: Schema.Option(Point) }, Moved: { share: Share }, Settled: { drag: Schema.Literals(['none', 'moving']) }, Cancelled: {}, Dropped: {}, Reported: { name: Schema.Literals(Struct.keys(FULL_SHARES)), failed: Schema.Boolean } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Comparison = Html.component({
    name: 'Comparison',
    props: Schema.Struct({ label: Schema.NonEmptyString, ...Record.map(FULL_SHARES, () => Side), sizes: Schema.NonEmptyString, priority: Picture.Priority, mode: Schema.optionalKey(Schema.Literals(['split', 'blend', 'blink'])), start: Schema.optionalKey(Share) }),
    model: Schema.Struct({ share: Share, touch: Schema.Option(Schema.Struct({ ...Point.fields, share: Share })), drag: Schema.Literals(['none', 'pressed', 'moving']), failed: Schema.Struct(Record.map(FULL_SHARES, () => Schema.Boolean)) }),
    message: Message,
    reads: Localized.reads,
}).make({
    init: ({ props: { start = MIDPOINT } }) => ({ share: start, touch: Option.none(), drag: 'none', failed: Record.map(FULL_SHARES, () => false) }),
    update: {
        Pressed: ($, { touch }) => $.evolve({ drag: 'pressed', touch: Option.map(touch, Struct.assign({ share: $.model.share })) }),
        Moved: ($, { share }) => $.evolve(Option.match($.model.touch, { onNone: () => ({ share }), onSome: (touch) => ({ touch: Option.some({ ...touch, share }) }) })),
        Settled: ($, { drag }) => $.evolve({ drag, share: Option.match($.model.touch, { onNone: () => $.model.share, onSome: Struct.get('share') }), touch: Option.none() }),
        Cancelled: ($) => $.run(HtmlCommand.waitForPaint(() => Message.Dropped())),
        Dropped: ($) => $.evolve({ drag: 'none', touch: Option.none() }),
        Reported: ($, { name, failed }) => $.evolve({ failed: { ...$.model.failed, [name]: failed } }),
    },
    view: (h, model) => {
        const { label, sizes, priority, mode = 'split', start = MIDPOINT, ...sides } = h.props;
        const { width, height } = sides.before.still.image;
        const text = localization(h.reads.locale);
        const form = Record.some(model.failed, Boolean) ? 'stacked' : mode;
        const hasSlider = form === 'split' || form === 'blend';
        const share = form === 'blink' ? Math.round(model.share / FULL_SHARES.before) * FULL_SHARES.before : model.share;
        return Slider(h, {
            key: 'divider',
            props: { value: share },
            onEmit: { Moved: ({ value }) => (Predicate.isNumber(value) ? Message.Moved({ share: value }) : undefined), Committed: () => undefined },
            view: (slider) =>
                slider
                    .root(h.div.attrs({ class: 'part-root part-Comparison-root', 'data-mode': form, 'data-moving': model.drag === 'moving' ? '' : undefined, 'aria-label': label }))
                    .style({ '--media-aspect-ratio': `${width / height}` })
                    .children(
                        ...Struct.keys(FULL_SHARES).map((name) => {
                            const { still, label: caption } = sides[name];
                            const isWhole = share === FULL_SHARES[name];
                            return slider.indicator(h.figure.key(name).attrs({ class: 'part-side part-Comparison-side', 'data-side': name, 'data-whole': isWhole ? '' : undefined })).children(
                                Picture(h, { key: name, props: { ...still, sizes, priority }, onEmit: ({ _tag }) => Message.Reported({ name, failed: _tag === 'FailedLoad' }) }),
                                h.figcaption.children(
                                    hasSlider
                                        ? h.button
                                              .attrs({ type: 'button', 'aria-pressed': `${isWhole}`, 'data-surface': 'elevated' })
                                              .on('click', Message.Moved({ share: isWhole ? start : FULL_SHARES[name] }))
                                              .children(caption)
                                        : h.span.attr('data-surface', 'elevated').children(caption),
                                ),
                            );
                        }),
                        hasSlider &&
                            slider
                                .control(h.div.class('part-control', 'part-Comparison-control'))
                                .on('pointerdown', ({ pointerType, x, y }) => Message.Pressed({ touch: pointerType === 'touch' ? Option.some({ x, y }) : Option.none() }))
                                .on('pointermove', ({ x, y }) => (model.drag === 'pressed' && !Option.exists(model.touch, (from) => Math.abs(x - from.x) <= Math.abs(y - from.y)) ? Message.Settled({ drag: 'moving' }) : undefined))
                                .on('pointerup', Message.Settled({ drag: 'none' }))
                                .on('pointercancel', Message.Cancelled())
                                .children(
                                    slider
                                        .thumb({
                                            element: h.div.class('part-divider', 'part-Comparison-divider'),
                                            input: h.input.attrs({
                                                'aria-label': text.divider,
                                                'aria-valuetext': text.proportions([
                                                    { label: sides.before.label, share },
                                                    { label: sides.after.label, share: FULL_SHARES.before - share },
                                                ]),
                                            }),
                                        })
                                        .children(h.span.attrs({ class: 'part-grip part-Comparison-grip', 'data-surface': 'elevated' }).children(Icon(h, MoveHorizontal))),
                                ),
                        form === 'blink' && h.button.attrs({ type: 'button', 'aria-label': sides.after.label, 'aria-pressed': `${share === FULL_SHARES.after}`, class: 'part-control part-Comparison-control' }).on('click', Message.Moved({ share: FULL_SHARES.before - share })),
                    ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Comparison };
