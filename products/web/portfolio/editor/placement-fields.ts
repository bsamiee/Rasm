import { InputChoice } from '@rasm/web-ui/input/choice';
import { InputSelect } from '@rasm/web-ui/input/select';
import { InputText } from '@rasm/web-ui/input/text';
import type { Localized } from '@rasm/web-ui/localized';
import { Array, Match, Record, String, Struct } from 'effect';
import type { View } from 'effect/ui';
import { FocalPoint } from '#/editor/focal-point';
import { Asset } from '#/model/asset';
import { Placement } from '#/model/placement';

// --- [VALUES] --------------------------------------------------------------------------

const roles = { drawing: 'Drawing (full sheet)', photograph: 'Photograph' } as const satisfies Record.ReadonlyRecord<Extract<typeof Placement.Type, { readonly kind: 'image' }>['role'], string>;

const framings = { contain: { mode: 'contain' }, cover: { mode: 'cover', x: 50, y: 50 } } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const PlacementFields = <Msg, R = never>(h: Localized<Msg>, options: { readonly prefix: string; readonly value: typeof Placement.Type; readonly assets: typeof Asset.Library.Service; readonly onChange: (value: typeof Placement.Type) => Msg; readonly children?: View.Content<Msg, R> }) => {
    const { prefix, value, assets, onChange, children } = options;
    const textField = (key: 'caption' | 'alt' | 'description', label: string, attributes: Pick<Extract<InputText<Msg>, { readonly value: string | null }>, 'placeholder' | 'rows'> = {}) =>
        InputText(h, {
            key: `${prefix}-${key}`,
            label,
            ...attributes,
            value: value[key] ?? '',
            onUpdate: (input) => {
                const { [key]: _, ...rest } = value;
                return onChange(String.isNonEmpty(input) ? { ...value, [key]: input } : rest);
            },
        });
    const kindFields = Match.value(value).pipe(
        Match.discriminatorsExhaustive('kind')({
            pdf: (pdf) => {
                const sheets = Asset.sheets(pdf.asset);
                return InputSelect(h, { key: `${prefix}-sheet`, label: 'Sheet', value: pdf.page.number, options: sheets.map((page) => ({ value: page.number, label: Asset.sheetLabel(page, pdf.asset) })), onCommit: (number) => onChange({ ...pdf, page: sheets[number - 1] ?? pdf.page }) });
            },
            image: (image) => [
                InputChoice(h, { key: `${prefix}-role`, label: 'Image use', value: image.role, options: roles, onCommit: (role) => onChange({ ...Struct.pick(image, ['kind', 'asset', 'caption', 'alt', 'description']), ...(role === 'photograph' ? { role, framing: framings.contain } : { role }) }) }),
                image.role === 'photograph' ? InputChoice(h, { key: `${prefix}-framing`, label: 'Framing', value: image.framing.mode, options: { contain: 'Fit whole image', cover: 'Crop to frame' }, onCommit: (mode) => onChange({ ...image, framing: framings[mode] }) }) : undefined,
                image.role === 'photograph' && image.framing.mode === 'cover' ? FocalPoint(h, { key: `${prefix}-focus`, props: { asset: image.asset, ...Struct.pick(image.framing, ['x', 'y']) }, onEmit: { Moved: ({ x, y }) => onChange({ ...image, framing: { mode: 'cover', x, y } }) } }) : undefined,
            ],
            video: (video) => {
                const images = Record.values(assets).filter(Asset.guards.image);
                return h.div
                    .class('placement-poster')
                    .attr('data-stack', 'xs')
                    .children(
                        Array.isReadonlyArrayNonEmpty(images) &&
                            InputSelect(h, {
                                key: `${prefix}-poster`,
                                label: 'Video poster',
                                placeholder: 'Choose poster image',
                                value: video.poster?.id ?? null,
                                options: images.map(({ id, name }) => ({ value: id, label: name })),
                                onCommit: (id) => onChange({ ...video, poster: images.find((image) => image.id === id) ?? images[0] }),
                                onClear: onChange(Struct.omit(video, ['poster'])),
                            }),
                        h.p.class('hint').children('Poster shows before playback. Videos with speech or meaningful audio need burned-in captions. Transcripts do not replace captions'),
                    );
            },
        }),
    );
    return h.div
        .class('placement-fields')
        .attr('data-stack', 'xs')
        .children(h.span.class('caption').children(value.asset.name), textField('caption', 'Caption'), kindFields, textField('alt', 'Accessible description', { placeholder: 'What image or sheet conveys' }), textField('description', Placement.descriptionLabel(value), { rows: 3 }), children);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PlacementFields };
