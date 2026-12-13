import { ActionMenu } from '@rasm/web-ui/collection/action-menu';
import { Choice } from '@rasm/web-ui/form/choice';
import { FormField } from '@rasm/web-ui/form/field';
import { Array, Match, Option, Record, Schema, String, Struct } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button, Slider } from 'effect/ui/kit';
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
    const specific = Match.value(value).pipe(
        Match.discriminatorsExhaustive('kind')({
            pdf: (pdf) =>
                SheetMenu(h, {
                    key: `${prefix}-sheet`,
                    props: {
                        label: Labels.sheetLabel(pdf.page, pdf.asset.pages.length),
                        ariaLabel: 'Sheet',
                        items: Array.map(pdf.asset.sheets, (page) => ({ value: page, label: Labels.sheetLabel(page, pdf.asset.pages.length) })),
                    },
                    onEmit: { Picked: ({ value: page }) => onChange({ ...pdf, page }) },
                }),
            image: (image) => {
                const cover = image.role === 'photograph' && image.framing.mode === 'cover' ? image.framing : undefined;
                return [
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
                    ...(image.role === 'photograph'
                        ? [
                              FramingChoice(h, {
                                  key: `${prefix}-framing`,
                                  props: { label: 'Framing', value: image.framing.mode, options: Array.map(framings, Struct.pick(['value', 'label'])) },
                                  onEmit: {
                                      Changed: (picked) =>
                                          Array.findFirst(framings, (row) => row.value === picked.value).pipe(
                                              Option.map((row) => onChange({ ...image, framing: row.framing })),
                                              Option.getOrUndefined,
                                          ),
                                  },
                              }),
                              ...(cover === undefined
                                  ? []
                                  : [
                                        h.div.class('field-pair').children(
                                            Record.collect({ x: 'Horizontal', y: 'Vertical' } as const, (axis, direction) =>
                                                Slider(h, {
                                                    key: `${prefix}-focus-${axis}`,
                                                    props: { value: cover[axis], min: Placement.focus.minimum, max: Placement.focus.maximum },
                                                    onEmit: {
                                                        Moved: ({ value: position }) => (typeof position === 'number' ? onChange({ ...image, framing: { ...cover, [axis]: position } }) : undefined),
                                                        Committed: ({ value: position }) => (typeof position === 'number' ? onChange({ ...image, framing: { ...cover, [axis]: position } }) : undefined),
                                                    },
                                                    view: (slider) =>
                                                        slider
                                                            .root(h.div.class('slider'))
                                                            .children(
                                                                h.span.attr('data-field-label', '').children(`${direction} focal point`),
                                                                slider.value(h.output).children(`${cover[axis]}`),
                                                                slider.control(slider.track(h.div.class('slider-track'))).children(slider.thumb({ element: h.div.class('slider-thumb'), input: h.input.attr('aria-label', `${direction} focal point`) })),
                                                            ),
                                                }),
                                            ),
                                        ),
                                    ]),
                          ]
                        : []),
                ];
            },
            video: (video) => {
                const images = Record.values(assets).filter(Asset.guards.image);
                return h.div
                    .class('placement-poster')
                    .attr('data-stack', 'xs')
                    .children(
                        Array.isReadonlyArrayNonEmpty(images) &&
                            PosterMenu(h, {
                                key: `${prefix}-poster`,
                                props: {
                                    label: video.poster === undefined ? 'Choose poster image' : Labels.joinDetails(['Poster', video.poster.name]),
                                    ariaLabel: 'Video poster',
                                    items: Array.map(images, (asset) => ({ value: asset, label: asset.name })),
                                },
                                onEmit: { Picked: ({ value: poster }) => onChange({ ...video, poster }) },
                            }),
                        video.poster === undefined
                            ? undefined
                            : Button(h, { onPress: onChange(Struct.omit(video, ['poster'])) })
                                  .class('button', 'button-ghost')
                                  .children('Clear poster'),
                        h.p.class('hint').children('Poster shows before playback. Videos with speech or meaningful audio need burned-in captions. Transcripts do not replace captions'),
                    );
            },
        }),
    );
    return h.div
        .class('placement-fields')
        .attr('data-stack', 'xs')
        .children(
            h.span.class('caption').children(value.asset.name),
            FormField(h, {
                key: `${prefix}-caption`,
                props: { label: 'Caption', value: value.caption ?? '' },
                onEmit: {
                    Edited: ({ value: caption }) => {
                        const { caption: _, ...rest } = value;
                        return onChange({ ...rest, ...present('caption', caption) });
                    },
                    Left: () => undefined,
                },
            }),
            specific,
            FormField(h, {
                key: `${prefix}-alt`,
                props: { label: 'Accessible description', placeholder: 'What image or sheet conveys', value: value.alt ?? '' },
                onEmit: {
                    Edited: ({ value: alt }) => {
                        const { alt: _, ...rest } = value;
                        return onChange({ ...rest, ...present('alt', alt) });
                    },
                    Left: () => undefined,
                },
            }),
            FormField(h, {
                key: `${prefix}-description`,
                props: { label: Labels.descriptionLabel(value), type: 'textarea', value: value.description ?? '' },
                onEmit: {
                    Edited: ({ value: description }) => {
                        const { description: _, ...rest } = value;
                        return onChange({ ...rest, ...present('description', description) });
                    },
                    Left: () => undefined,
                },
            }),
            children,
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PlacementFields };
