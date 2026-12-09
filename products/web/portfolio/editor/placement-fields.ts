import { ActionMenu } from '@rasm/web-ui/collection/action-menu';
import { Choice } from '@rasm/web-ui/form/choice';
import { Array, Match, Option, Record, Schema, String, Struct } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button, Field, Input, Slider } from 'effect/ui/kit';
import { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { Placement } from '#/model/placement';
import type { Portfolio } from '#/model/portfolio';

// --- [CONSTANTS] -----------------------------------------------------------------------

const roles = [
    { value: 'drawing', label: 'Drawing (full sheet)' },
    { value: 'photograph', label: 'Photograph' },
] as const satisfies Array.NonEmptyReadonlyArray<{ readonly value: Extract<(typeof Portfolio.Composition)['Type']['items'][number], { readonly kind: 'image' }>['role']; readonly label: string }>;

const framings = [
    { value: 'contain', label: 'Fit whole image', framing: { mode: 'contain' } },
    { value: 'cover', label: 'Crop to frame', framing: { mode: 'cover', x: 50, y: 50 } },
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const present = <K extends 'caption' | 'alt' | 'description'>(key: K, input: string) => (String.isNonEmpty(input) ? Record.singleton(key, input) : undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

const SheetMenu = ActionMenu.of(Asset.Sheet);

const PosterMenu = ActionMenu.of(Asset.cases.image);

const RoleChoice = Choice.of(Schema.Literals(Array.map(roles, Struct.get('value'))));

const FramingChoice = Choice.of(Schema.Literals(Array.map(framings, Struct.get('value'))));

const PlacementFields = <Msg, R = never>(
    h: Html.H<Msg>,
    options: {
        readonly prefix: string;
        readonly value: (typeof Portfolio.Composition)['Type']['items'][number];
        readonly assets: typeof Asset.Library.Service;
        readonly onChange: (value: (typeof Portfolio.Composition)['Type']['items'][number]) => Msg;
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
                    SheetMenu(h, {
                        key: `${prefix}-sheet`,
                        props: {
                            label: Labels.sheetLabel(sheet.page, sheet.asset.pages.length),
                            ariaLabel: 'Sheet',
                            items: Array.map(sheet.asset.sheets, (page) => ({ value: page, label: Labels.sheetLabel(page, sheet.asset.pages.length) })),
                        },
                        onEmit: { Picked: ({ value: page }) => onChange({ ...sheet, page }) },
                    }),
                image: (image) => [
                    RoleChoice(h, {
                        key: `${prefix}-role`,
                        props: { label: 'Image use', value: image.role, options: roles },
                        onEmit: {
                            Changed: (picked) =>
                                onChange({
                                    ...Struct.pick(image, ['kind', 'asset', 'caption', 'alt', 'description']),
                                    ...(picked.value === 'photograph' ? { role: picked.value, framing: { mode: 'contain' as const } } : { role: picked.value }),
                                }),
                        },
                    }),
                    ...Match.value(image).pipe(
                        Match.discriminatorsExhaustive('role')({
                            drawing: () => [],
                            photograph: ({ framing, ...photograph }) => [
                                FramingChoice(h, {
                                    key: `${prefix}-framing`,
                                    props: { label: 'Framing', value: framing.mode, options: Array.map(framings, Struct.pick(['value', 'label'])) },
                                    onEmit: {
                                        Changed: (picked) =>
                                            Array.findFirst(framings, (row) => row.value === picked.value).pipe(
                                                Option.map((row) => onChange({ ...photograph, framing: row.framing })),
                                                Option.getOrUndefined,
                                            ),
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
                        Array.isReadonlyArrayNonEmpty(images) &&
                            PosterMenu(h, {
                                key: `${prefix}-poster`,
                                props: {
                                    label: film.poster === undefined ? 'Choose poster image' : Labels.joinDetails(['Poster', film.poster.name]),
                                    ariaLabel: 'Video poster',
                                    items: Array.map(images, (asset) => ({ value: asset, label: asset.name })),
                                },
                                onEmit: { Picked: ({ value: poster }) => onChange({ ...film, poster }) },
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
