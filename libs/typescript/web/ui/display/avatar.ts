import { Array, Option, Schema, Struct } from 'effect';
import { Html } from 'effect/ui/html';
import { AvatarProps, Avatar as KitAvatar } from 'effect/ui/kit';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const undetermined = new Intl.Locale('und');

// --- [COMPOSITION] ---------------------------------------------------------------------

const Avatar = Html.component({
    name: 'DisplayAvatar',
    props: Schema.Struct({ ...AvatarProps.fields, name: Schema.String }),
    model: Schema.Null,
    message: Schema.Never,
    reads: { locale: { provider: Messages.Locale, optional: true } },
}).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { name } = h.props;
        const locale = h.reads.locale ?? undetermined;
        const graphemes = new Intl.Segmenter(locale, { granularity: 'grapheme' });
        const leads = Iterator.from(new Intl.Segmenter(locale, { granularity: 'word' }).segment(name))
            .filter(({ isWordLike }) => isWordLike === true)
            .flatMap(({ segment }) => Option.toArray(Option.fromUndefinedOr(graphemes.segment(segment).containing(0))))
            .map(({ segment }) => segment)
            .toArray();
        return KitAvatar(h, {
            props: Struct.pick(h.props, Struct.keys(AvatarProps.fields)),
            view: (avatar) =>
                avatar
                    .root(h.span.attrs({ 'data-avatar': '', role: 'img', 'aria-label': name }))
                    .children(
                        avatar.image(h.img.attrs({ 'data-avatar-image': '', alt: '' })),
                        avatar.fallback(h.span.attrs({ 'data-avatar-fallback': '', 'aria-hidden': 'true' }))?.children(Array.match(leads, { onEmpty: () => undefined, onNonEmpty: (all) => [Array.headNonEmpty(all), ...Array.takeRight(Array.tailNonEmpty(all), 1)].join('').toLocaleUpperCase(locale) })),
                    ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Avatar };
