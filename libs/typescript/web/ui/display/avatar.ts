import { Array, Function, Result, Schema, Struct } from 'effect';
import { Html } from 'effect/ui/html';
import { AvatarProps, Avatar } from 'effect/ui/kit';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const runtime = new Intl.Locale(new Intl.Segmenter().resolvedOptions().locale);

// --- [OPERATIONS] ----------------------------------------------------------------------

const segmentersOf = Function.memoize((locale: Intl.Locale) => ({ grapheme: new Intl.Segmenter(locale, { granularity: 'grapheme' }), word: new Intl.Segmenter(locale, { granularity: 'word' }) }));

const DisplayAvatar = Html.component({ name: 'DisplayAvatar', props: Schema.Struct({ ...AvatarProps.fields, name: Schema.String }), model: Schema.Null, message: Schema.Never, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { name } = h.props;
        const { locale } = h.reads;
        const { grapheme, word } = segmentersOf(locale ?? runtime);
        const leads = Array.filterMap(Array.fromIterable(word.segment(name)), ({ isWordLike, segment }) => {
            const first = isWordLike === true ? grapheme.segment(segment).containing(0)?.segment : undefined;
            return first === undefined ? Result.failVoid : Result.succeed(first);
        });
        return Avatar(h, {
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

export { DisplayAvatar };
