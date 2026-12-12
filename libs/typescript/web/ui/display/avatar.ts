import { Array, Result, Schema, Struct } from 'effect';
import { Html } from 'effect/ui/html';
import { AvatarProps, Avatar as KitAvatar } from 'effect/ui/kit';
import { BoundedCache } from '#/cache';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEGMENTER_CACHE_LIMIT = 32;

// --- [OPERATIONS] ----------------------------------------------------------------------

const segmentersFor = BoundedCache.make(SEGMENTER_CACHE_LIMIT, (tag: string) => {
    const resolved = tag === '' ? undefined : tag;
    return { grapheme: new Intl.Segmenter(resolved, { granularity: 'grapheme' }), word: new Intl.Segmenter(resolved, { granularity: 'word' }) };
});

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
        const { locale } = h.reads;
        const { grapheme, word } = segmentersFor(locale?.baseName ?? '');
        const leads = Array.filterMap(Array.fromIterable(word.segment(name)), ({ isWordLike, segment }) => {
            const first = isWordLike === true ? grapheme.segment(segment).containing(0)?.segment : undefined;
            return first === undefined ? Result.failVoid : Result.succeed(first);
        });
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
