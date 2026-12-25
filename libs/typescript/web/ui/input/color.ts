import { Color } from '@rasm/color/color';
import { ColorPlane } from '@rasm/color/plane';
import { translate } from '@rasm/intl/translate';
import { NumericScale } from '@rasm/web-interaction/scrubbing/numeric-scale';
import { Array, Effect, Function, Number, Option, Result, Schema, Stream, UndefinedOr } from 'effect';
import { Command, Component, Mount, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { decorate } from '#/decorate';
import { InputField } from '#/input/field';
import { InputSlider } from '#/input/slider';
import { InputXyPad } from '#/input/xy-pad';
import { LocaleProvider, type Localized } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const unitScale = NumericScale.make({ minimum: 0, maximum: 1, step: 0.01 });

const hueScale = NumericScale.make({ minimum: 0, maximum: 360, step: 1 });

const canvasSize = { width: 32, height: 24 };

const gamutNames = { sRGB: 'sRGB', P3: 'Display P3', A98RGB: 'Adobe RGB', REC_2020: 'Rec. 2020' } satisfies Record<typeof Color.Gamut.Type, string>;

const bareHex = /^(?:[\da-f]{3,4}|[\da-f]{6}|[\da-f]{8})$/iv;

const texts = translate(
    'en',
    { plane: 'Chroma and lightness', chroma: 'Chroma', lightness: 'Lightness', hue: 'Hue', opacity: 'Opacity', code: 'Color code', invalid: 'Enter a color, such as #2060c0', gamut: 'Color space', eyeDropper: 'Pick from the screen', contrast: 'Contrast', swatches: 'Swatches' },
    {
        ar: { plane: 'التشبع والإضاءة', chroma: 'التشبع', lightness: 'الإضاءة', hue: 'الصبغة', opacity: 'العتامة', code: 'رمز اللون', invalid: 'أدخل لونًا مثل ‎#2060c0', gamut: 'فضاء اللون', eyeDropper: 'اختيار من الشاشة', contrast: 'التباين', swatches: 'ألوان محفوظة' },
        fa: { plane: 'خلوص و روشنایی', chroma: 'خلوص', lightness: 'روشنایی', hue: 'فام', opacity: 'کدری', code: 'کد رنگ', invalid: 'رنگی وارد کنید، مانند ‎#2060c0', gamut: 'فضای رنگ', eyeDropper: 'برداشتن از صفحه', contrast: 'کنتراست', swatches: 'رنگ‌های آماده' },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    var EyeDropper: (new () => { open(options?: { readonly signal?: AbortSignal }): Promise<{ readonly sRGBHex: string }> }) | undefined;
}

const Swatch = Schema.Struct({ label: Schema.String, color: Color });

const Props = Schema.Struct({ value: Schema.NullOr(Color), opacity: Schema.Boolean, gamuts: Schema.NonEmptyArray(Color.Gamut), backdrop: Schema.optionalKey(Color), swatches: Schema.Array(Swatch), disabled: Schema.Boolean });

const Message = UiSchema.TaggedEnum({
    PlaneMoved: { x: Schema.Finite, y: Schema.Finite, isCommitted: Schema.Boolean },
    HueMoved: { hue: Schema.Finite, isCommitted: Schema.Boolean },
    OpacityMoved: { alpha: Schema.Finite, isCommitted: Schema.Boolean },
    CodeTyped: { code: Schema.String },
    CodeCommitted: {},
    CodeReverted: {},
    SwatchPressed: { color: Color },
    GamutSelected: { gamut: Color.Gamut },
    EyeDropperDetected: { isAvailable: Schema.Boolean },
    EyeDropperPressed: {},
    EyeDropperClosed: { code: Schema.NullOr(Schema.String), previousValue: Schema.NullOr(Color) },
    PropsChanged: {},
});

const Events = UiSchema.TaggedEnum({ Updated: { color: Color }, Committed: { color: Color } });

interface InputColor<Msg, R = never> extends InputField<Color, Msg, R> {
    readonly opacity?: boolean | undefined;
    readonly gamuts?: Array.NonEmptyReadonlyArray<typeof Color.Gamut.Type> | undefined;
    readonly backdrop?: Color | undefined;
    readonly swatches?: readonly (typeof Swatch.Type)[] | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const DetectEyeDropper = Command.make('InputColor.detectEyeDropper', {}, () => Effect.sync(() => Message.EyeDropperDetected({ isAvailable: globalThis.EyeDropper !== undefined })));

const OpenEyeDropper = Command.make('InputColor.openEyeDropper', { args: { previousValue: Schema.NullOr(Color) } }, ({ previousValue }) =>
    Effect.tryPromise({ try: (signal) => (globalThis.EyeDropper === undefined ? Promise.reject(new DOMException()) : new globalThis.EyeDropper().open({ signal })), catch: Function.constNull }).pipe(
        Effect.match({ onFailure: () => Message.EyeDropperClosed({ code: null, previousValue }), onSuccess: ({ sRGBHex }) => Message.EyeDropperClosed({ code: sRGBHex, previousValue }) }),
    ),
);

const Paint = Mount.make('InputColorPaint', { args: { plane: ColorPlane } }, (canvas: HTMLCanvasElement, _, changes) =>
    Stream.runForEach(changes, ({ plane }) =>
        Effect.sync(() => {
            Object.assign(canvas, canvasSize);
            const context = canvas.getContext('2d', { colorSpace: 'display-p3' });
            const { data, width, height, colorSpace } = plane.toImageData({ ...canvasSize, colorSpace: context?.getContextAttributes().colorSpace ?? 'srgb' });
            context?.putImageData(new ImageData(data, width, height, { colorSpace }), 0, 0);
        }),
    ).pipe(Effect.as(Component.noop)),
);

const createHuePlane = (color: Color, gamut: typeof Color.Gamut.Type) => ColorPlane.make({ color, gamut, axes: ColorPlane.Axes.cases.Oklch.make({ x: 'hue' }) });

const getHue = (color: Color, gamut: typeof Color.Gamut.Type) => createHuePlane(color, gamut).locate(color).x * hueScale.highest;

const withHue = (color: Color, gamut: typeof Color.Gamut.Type, hue: number) =>
    hue === getHue(color, gamut)
        ? color
        : createHuePlane(color, gamut)
              .colorAt({ x: hue / hueScale.highest })
              .withAlpha(color.alpha);

const formatCode = (color: Color) => (color.inGamut(Color.gamuts.sRGB.space) ? color.toHex() : color.toCss({ precision: 3 }));

const parseCode = (code: string, { opacity }: typeof Props.Type, gamut: typeof Color.Gamut.Type) =>
    Result.map(Color.parse(bareHex.test(code.trim()) ? `#${code.trim()}` : code), (color) => {
        const { space } = Color.gamuts[gamut];
        const gamutColor = color.inGamut(space) ? color : color.toGamut({ space });
        return opacity ? gamutColor : gamutColor.withAlpha(1);
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Editor = Html.component({
    name: 'InputColor',
    props: Props,
    model: Schema.Struct({ gamut: Color.Gamut, draftColor: Schema.Option(Color), hueDragColor: Schema.Option(Color), codeDraft: Schema.NullOr(Schema.String), isCodeInvalid: Schema.Boolean, hasEyeDropper: Schema.Boolean }),
    message: Message,
    events: Events,
    reads: { locale: { provider: LocaleProvider, optional: true } },
    restore: false,
}).make({
    init: ($) => $.set({ gamut: $.props.gamuts[0], draftColor: Option.none(), hueDragColor: Option.none(), codeDraft: null, isCodeInvalid: false, hasEyeDropper: false }).run(DetectEyeDropper.make()),
    onPropsChange: ({ value, gamuts }, previous) => (value !== previous.value || gamuts !== previous.gamuts ? Message.PropsChanged() : undefined),
    update: ($, message) => {
        const { value, gamuts } = $.props;
        const { gamut, draftColor, hueDragColor, codeDraft } = $.model;
        const color = Option.getOrElse(draftColor, () => value ?? Color.white);
        const update = (next: Color, isCommitted: boolean, dragColor: Option.Option<Color> = Option.none()) =>
            $.evolve({ draftColor: isCommitted ? Option.none() : Option.some(next), hueDragColor: isCommitted ? Option.none() : dragColor, codeDraft: null, isCodeInvalid: false }).emit(Events.Updated({ color: next }), ...(isCommitted ? [Events.Committed({ color: next })] : []));
        const commitCode = (code: string) => Result.match(parseCode(code, $.props, gamut), { onFailure: () => $.evolve({ codeDraft: code, isCodeInvalid: true }), onSuccess: (next) => update(next, true) });
        return Message.match(message, {
            PlaneMoved: ({ x, y, isCommitted }) => update(ColorPlane.make({ color, gamut }).colorAt({ x, y }).withAlpha(color.alpha), isCommitted),
            HueMoved: ({ hue, isCommitted }) => {
                const dragColor = Option.getOrElse(hueDragColor, () => color);
                return update(withHue(dragColor, gamut, hue), isCommitted, Option.some(dragColor));
            },
            OpacityMoved: ({ alpha, isCommitted }) => update(color.withAlpha(alpha), isCommitted),
            CodeTyped: ({ code }) => $.evolve({ codeDraft: code, isCodeInvalid: false }),
            CodeCommitted: () => (codeDraft === null ? $.model : commitCode(codeDraft)),
            CodeReverted: () => $.evolve({ codeDraft: null, isCodeInvalid: false }),
            SwatchPressed: ({ color: next }) => update(next, true),
            GamutSelected: ({ gamut: next }) => $.evolve({ gamut: next }),
            EyeDropperDetected: ({ isAvailable }) => $.evolve({ hasEyeDropper: isAvailable }),
            EyeDropperPressed: () => $.set($.model).run(OpenEyeDropper.make({ previousValue: value })),
            EyeDropperClosed: ({ code, previousValue }) => (code === null || previousValue !== value ? $.model : commitCode(code)),
            PropsChanged: () => $.evolve({ draftColor: Option.none(), gamut: gamuts.includes(gamut) ? gamut : gamuts[0] }),
        });
    },
    view: (h, { gamut, draftColor, codeDraft, isCodeInvalid, hasEyeDropper }) => {
        const { value, opacity, gamuts, backdrop, swatches, disabled } = h.props;
        const text = texts(h.reads.locale);
        const color = Option.getOrElse(draftColor, () => value ?? Color.white);
        const plane = ColorPlane.make({ color, gamut });
        const hue = getHue(color, gamut);
        const formatPercent = (fraction: number) => `${Math.round(fraction * 100)}%`;
        const contrast = UndefinedOr.map(backdrop, (background) => Number.round(color.compositeOver(background).contrast(background), 2));
        const common = { labelHidden: true, disabled };
        const paintedPlane = ColorPlane.make({ color: withHue(Color.black, gamut, hue), gamut });
        const gamutEdge = gamut === 'sRGB' ? Option.none() : paintedPlane.edge('sRGB', canvasSize.height);
        return h.div
            .class('part-InputColor-editor')
            .style({ '--swatch': color.toCss() })
            .children(
                InputXyPad(h, {
                    ...common,
                    key: 'plane',
                    label: text.plane,
                    value: plane.locate(color),
                    x: { label: text.chroma, scale: unitScale, format: (chroma) => (chroma * plane.maxChroma).toFixed(3) },
                    y: { label: text.lightness, scale: unitScale, format: formatPercent },
                    onUpdate: (point) => Message.PlaneMoved({ ...point, isCommitted: false }),
                    onCommit: (point) => Message.PlaneMoved({ ...point, isCommitted: true }),
                    children: [
                        h.canvas
                            .key('paint')
                            .attrs({ class: 'part-InputColor-paint', 'aria-hidden': 'true' })
                            .onMount(Paint({ plane: paintedPlane })),
                        Option.getOrUndefined(
                            Option.map(gamutEdge, (points) =>
                                h.span
                                    .key('gamut-edge')
                                    .attrs({ class: 'part-InputColor-gamutEdge', 'aria-hidden': 'true' })
                                    .children(h.svg.attrs({ viewBox: '0 0 1 1', preserveAspectRatio: 'none', width: '100%', height: '100%' }).children(h.polyline.attrs({ points: points.map(({ x, y }) => `${x},${1 - y}`).join(' '), fill: 'none', 'vector-effect': 'non-scaling-stroke' }))),
                            ),
                        ),
                    ],
                }),
                h.div
                    .key('hue')
                    .class('part-InputColor-hue')
                    .style({ '--hue-gradient': 'linear-gradient(to right in oklch longer hue, oklch(70% 0.15 0deg), oklch(70% 0.15 360deg))' })
                    .children(InputSlider(h, { ...common, key: 'hue', label: text.hue, value: hue, scale: hueScale, format: (degrees) => `${Math.round(degrees)}°`, onUpdate: (next) => Message.HueMoved({ hue: next, isCommitted: false }), onCommit: (next) => Message.HueMoved({ hue: next, isCommitted: true }) })),
                opacity
                    ? h.div
                          .key('opacity')
                          .class('part-InputColor-opacity')
                          .children(InputSlider(h, { ...common, key: 'opacity', label: text.opacity, value: color.alpha ?? 1, scale: unitScale, format: formatPercent, onUpdate: (alpha) => Message.OpacityMoved({ alpha, isCommitted: false }), onCommit: (alpha) => Message.OpacityMoved({ alpha, isCommitted: true }) }))
                    : undefined,
                h.div
                    .key('details')
                    .class('part-InputColor-details')
                    .children(
                        h.span.attrs({ class: 'part-swatch part-InputColor-swatch', 'aria-hidden': 'true' }),
                        decorate(h.input.key('code'), 'inputGroup')
                            .attrs({ 'aria-label': text.code, 'aria-invalid': isCodeInvalid ? 'true' : undefined, 'aria-describedby': isCodeInvalid ? h.id('code-error') : undefined, dir: 'ltr', spellcheck: 'false', autocapitalize: 'off', autocomplete: 'off' })
                            .disabled(disabled)
                            .value(codeDraft ?? (value === null && Option.isNone(draftColor) ? '' : formatCode(color)))
                            .on('input', (event) => Message.CodeTyped({ code: event.value }))
                            .on('keydown', ({ key }) => (codeDraft === null ? undefined : { Enter: Message.CodeCommitted(), Escape: Message.CodeReverted() }[key]), { preventDefault: true })
                            .on('blur', Message.CodeCommitted()),
                        UndefinedOr.map(contrast, (ratio) =>
                            decorate(h.output, 'badge', { tone: ratio >= Color.contrastRequirements.text.WCAG21 ? 'success' : 'warning' })
                                .attr('aria-label', `${text.contrast} ${ratio}:1`)
                                .children(`${ratio}:1`),
                        ),
                        hasEyeDropper ? decorate(h.button, 'button', { size: 's' }).attr('type', 'button').disabled(disabled).on('click', Message.EyeDropperPressed()).children(text.eyeDropper) : undefined,
                        gamuts.length < 2
                            ? undefined
                            : decorate(h.select, 'button', { size: 's' })
                                  .attr('aria-label', text.gamut)
                                  .disabled(disabled)
                                  .value(gamut)
                                  .on('change', (event) =>
                                      Array.findFirst(gamuts, (option) => option === event.value).pipe(
                                          Option.map((next) => Message.GamutSelected({ gamut: next })),
                                          Option.getOrUndefined,
                                      ),
                                  )
                                  .children(gamuts.map((option) => h.option.key(option).attr('value', option).children(gamutNames[option]))),
                    ),
                isCodeInvalid
                    ? decorate(h.p.key('code-error'), 'error')
                          .attrs({ id: h.id('code-error'), role: 'alert' })
                          .children(text.invalid)
                    : undefined,
                Array.match(swatches, {
                    onEmpty: () => undefined,
                    onNonEmpty: (options) =>
                        h.div
                            .key('swatches')
                            .attrs({ class: 'part-InputColor-swatches', role: 'group', 'aria-label': text.swatches })
                            .children(
                                options.map((swatch) =>
                                    h.button
                                        .key(swatch.label)
                                        .attrs({ type: 'button', class: 'part-swatch', 'aria-label': swatch.label, title: swatch.label, 'aria-pressed': `${value?.equals(swatch.color) === true}` })
                                        .style({ '--swatch': swatch.color.toCss() })
                                        .disabled(disabled)
                                        .on('click', Message.SwatchPressed({ color: swatch.color })),
                                ),
                            ),
                }),
            );
    },
});

const InputColor = <Msg, R = never>(h: Localized<Msg>, options: InputColor<Msg, R>): View.Content<Msg, R> => {
    const { key, value, opacity = false, gamuts = ['sRGB'], backdrop, swatches = [], disabled = false, onUpdate, onCommit } = options;
    return InputField<Msg, R>(h, { ...options, labelElement: 'legend', filled: value !== null }, (field) =>
        field.group(h.div.key('group')).children(Editor(h, { ...(key !== undefined && { key }), props: { value, opacity, gamuts, swatches, disabled: disabled !== false, ...(backdrop !== undefined && { backdrop }) }, onEmit: { Updated: ({ color }) => onUpdate?.(color), Committed: ({ color }) => onCommit?.(color) } })),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputColor };
