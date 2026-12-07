import { ActionMenu } from '@rasm/web-ui/interaction/action-menu';
import { Match, Record, String, Struct } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button, Field, Input, Slider } from 'effect/ui/kit';
import { Choice } from '#/editor/choice';
import { Labels } from '#/media/labels';
import { Asset, type Assets } from '#/model/asset';
import { type Composition, Placement } from '#/model/placement';

// --- [CONSTANTS] -----------------------------------------------------------------------

const imageRoles = Record.collect({ drawing: 'Drawing (full sheet)', photograph: 'Photograph' } satisfies Record.ReadonlyRecord<Extract<Composition['items'][number], { readonly kind: 'image' }>['role'], string>, (id, label) => ({ id, label }));

const framings = [
    { id: 'contain', label: 'Fit whole image', framing: { mode: 'contain' } },
    { id: 'cover', label: 'Crop to frame', framing: { mode: 'cover', x: 50, y: 50 } },
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const present = <K extends 'caption' | 'alt' | 'description'>(key: K, input: string) => (String.isNonEmpty(input) ? Record.singleton(key, input) : undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

const PlacementFields = <Msg, R = never>(
    h: Html.H<Msg>,
    options: {
        readonly prefix: string;
        readonly value: Composition['items'][number];
        readonly assets: Assets['Service'];
        readonly onChange: (value: Composition['items'][number]) => Msg;
        readonly children?: View.Content<Msg, R>;
    },
) => {
    const { prefix, value, assets, onChange, children } = options;
    return h.div.class('placement-fields').children(
        h.span(value.asset.name),
        Field(h, {
            key: `${prefix}-caption`,
            props: { filled: String.isNonEmpty(value.caption ?? '') },
            view: (field) =>
                field.root(h.div.class('field')).children(
                    field.label(h.label.class('field-label')).children('Caption'),
                    Input(h, {
                        element: field.control(h.input).class('field-input'),
                        props: { value: value.caption ?? '' },
                        onUpdate: ({ value: caption }) => {
                            const { caption: _, ...rest } = value;
                            return onChange({ ...rest, ...present('caption', caption) });
                        },
                    }),
                ),
        }),
        Match.value(value).pipe(
            Match.discriminatorsExhaustive('kind')({
                pdf: (sheet) =>
                    ActionMenu(h, {
                        key: `${prefix}-sheet`,
                        props: {
                            label: Labels.sheetLabel(sheet.page, sheet.asset.pages.length),
                            ariaLabel: 'Sheet',
                            items: sheet.asset.sheets.map((page) => ({ value: page.number.toString(), label: Labels.sheetLabel(page, sheet.asset.pages.length) })),
                            triggerClass: 'menu-trigger',
                            positionerClass: 'popup-positioner',
                            popupClass: 'popup-surface',
                            itemClass: 'popup-item',
                        },
                        onEmit: {
                            Picked: ({ value: picked }) => {
                                const page = sheet.asset.sheets.find((candidate) => candidate.number.toString() === picked);
                                return page === undefined ? undefined : onChange({ ...sheet, page });
                            },
                        },
                    }),
                image: (image) => [
                    Choice(h, {
                        key: `${prefix}-role`,
                        props: { label: 'Image use', value: image.role, options: imageRoles },
                        onEmit: {
                            Picked: ({ id }) =>
                                onChange({
                                    ...Struct.pick(image, ['kind', 'asset', 'caption', 'alt', 'description']),
                                    ...(id === 'photograph' ? { role: 'photograph' as const, framing: { mode: 'contain' as const } } : { role: 'drawing' as const }),
                                }),
                        },
                    }),
                    ...Match.value(image).pipe(
                        Match.discriminatorsExhaustive('role')({
                            drawing: () => [],
                            photograph: ({ framing, ...photograph }) => [
                                Choice(h, {
                                    key: `${prefix}-framing`,
                                    props: { label: 'Framing', value: framing.mode, options: framings.map(({ id, label }) => ({ id, label })) },
                                    onEmit: {
                                        Picked: ({ id }) => {
                                            const chosen = framings.find((item) => item.id === id);
                                            return chosen === undefined ? undefined : onChange({ ...photograph, framing: chosen.framing });
                                        },
                                    },
                                }),
                                ...(framing.mode === 'cover'
                                    ? [
                                          h.div.class('field-pair').children(
                                              Record.collect({ x: 'Horizontal', y: 'Vertical' } as const, (axis, direction) =>
                                                  Slider(h, {
                                                      key: `${prefix}-focus-${axis}`,
                                                      props: { value: framing[axis], min: Placement.focus.minimum, max: Placement.focus.maximum },
                                                      onEmit: {
                                                          Moved: ({ value: position }) => (typeof position === 'number' ? onChange({ ...photograph, framing: { ...framing, [axis]: position } }) : undefined),
                                                          Committed: ({ value: position }) => (typeof position === 'number' ? onChange({ ...photograph, framing: { ...framing, [axis]: position } }) : undefined),
                                                      },
                                                      view: (slider) =>
                                                          slider
                                                              .root(h.div.class('slider'))
                                                              .children(
                                                                  h.span.class('field-label').children(`${direction} focal point`),
                                                                  slider.value(h.output).children(`${framing[axis]}`),
                                                                  slider.control(slider.track(h.div.class('slider-track'))).children(slider.thumb({ element: h.div.class('slider-thumb'), input: h.input.attr('aria-label', `${direction} focal point`) })),
                                                              ),
                                                  }),
                                              ),
                                          ),
                                      ]
                                    : []),
                            ],
                        }),
                    ),
                ],
                video: (film) => {
                    const images = Record.values(assets).filter(Asset.guards.image);
                    return h.div.class('placement-poster').children(
                        ActionMenu(h, {
                            key: `${prefix}-poster`,
                            props: {
                                label: film.poster === undefined ? 'Choose poster image' : Labels.joinDetails(['Poster', film.poster.name]),
                                ariaLabel: 'Video poster',
                                items: images.map((asset) => ({ value: asset.id, label: asset.name })),
                                triggerClass: 'menu-trigger',
                                positionerClass: 'popup-positioner',
                                popupClass: 'popup-surface',
                                itemClass: 'popup-item',
                            },
                            onEmit: {
                                Picked: ({ value: picked }) => {
                                    const poster = images.find((asset) => asset.id === picked);
                                    return poster === undefined ? undefined : onChange({ ...film, poster });
                                },
                            },
                        }),
                        film.poster === undefined
                            ? undefined
                            : Button(h, { onPress: onChange(Struct.omit(film, ['poster'])) })
                                  .class('button', 'button-ghost')
                                  .children('Clear poster'),
                        h.p.class('hint').children('Poster shows before playback. Videos with speech or meaningful audio need burned-in captions. Transcripts do not replace captions'),
                    );
                },
            }),
        ),
        Field(h, {
            key: `${prefix}-alt`,
            props: { filled: String.isNonEmpty(value.alt ?? '') },
            view: (field) =>
                field.root(h.div.class('field')).children(
                    field.label(h.label.class('field-label')).children('Accessible description'),
                    Input(h, {
                        element: field.control(h.input).class('field-input').attr('placeholder', 'What image or sheet conveys'),
                        props: { value: value.alt ?? '' },
                        onUpdate: ({ value: alt }) => {
                            const { alt: _, ...rest } = value;
                            return onChange({ ...rest, ...present('alt', alt) });
                        },
                    }),
                ),
        }),
        Field(h, {
            key: `${prefix}-description`,
            props: { filled: String.isNonEmpty(value.description ?? '') },
            view: (field) =>
                field.root(h.div.class('field')).children(
                    field.label(h.label.class('field-label')).children(Labels.descriptionLabel(value)),
                    field
                        .control(h.textarea)
                        .class('field-textarea')
                        .value(value.description ?? '')
                        .on('input', ({ value: description }) => {
                            const { description: _, ...rest } = value;
                            return onChange({ ...rest, ...present('description', description) });
                        }),
                ),
        }),
        children,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PlacementFields };
