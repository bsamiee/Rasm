import { Session } from '@rasm/web-hosting/auth/session';
import { String } from 'effect';
import type { Renderer } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button, Field, Input } from 'effect/ui/kit';
import { PlacementFields } from '#/editor/placement-fields';
import type { EditorState } from '#/editor/state';
import { MediaFigure } from '#/media/media-figure';
import type { Asset } from '#/model/asset';
import type { Placement } from '#/model/placement';
import type { Portfolio } from '#/model/portfolio';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Profile = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly portfolio: Portfolio;
        readonly assets: typeof Asset.Library.Service;
        readonly fieldErrors: Readonly<Record<string, readonly string[]>>;
        readonly heroHeadingRef: Renderer.Ref<HTMLHeadingElement>;
        readonly onField: (name: typeof EditorState.ProfileField.Type, value: string) => Msg;
        readonly onHero: (placement: typeof Placement.Type | undefined) => Msg;
        readonly onChooseHero: Msg;
    },
) => {
    const { portfolio, assets, fieldErrors, heroHeadingRef, onField, onHero, onChooseHero } = options;
    const errorFor = (name: string) => fieldErrors[name]?.join('. ');
    return [
        Field(h, {
            key: 'profile-name',
            props: { filled: String.isNonEmpty(portfolio.name ?? ''), invalid: errorFor('name') === undefined ? undefined : true },
            view: (field) =>
                field.root(h.div.class('field')).children(
                    field.label(h.label.class('field-label')).children('Display name'),
                    Input(h, {
                        element: field.control(h.input).class('field-input').attrs({ name: 'name', placeholder: 'Name or studio' }),
                        props: { value: portfolio.name ?? '' },
                        onUpdate: ({ value }) => onField('name', value),
                    }),
                    field.error(h.div.class('field-error'))?.children(errorFor('name') ?? ''),
                ),
        }),
        Field(h, {
            key: 'profile-introduction',
            props: { filled: String.isNonEmpty(portfolio.introduction ?? ''), invalid: errorFor('introduction') === undefined ? undefined : true },
            view: (field) =>
                field.root(h.div.class('field')).children(
                    field.label(h.label.class('field-label')).children('Introduction'),
                    field
                        .control(h.textarea)
                        .class('field-textarea')
                        .attrs({ name: 'introduction', placeholder: 'Optional' })
                        .value(portfolio.introduction ?? '')
                        .on('input', ({ value }) => onField('introduction', value)),
                    field.error(h.div.class('field-error'))?.children(errorFor('introduction') ?? ''),
                ),
        }),
        Field(h, {
            key: 'profile-email',
            props: { filled: String.isNonEmpty(portfolio.email ?? ''), invalid: errorFor('email') === undefined ? undefined : true },
            view: (field) =>
                field.root(h.div.class('field')).children(
                    field.label(h.label.class('field-label')).children('Public contact email'),
                    Input(h, {
                        element: field.control(h.input).class('field-input').attrs({ name: 'email', placeholder: 'Optional', type: 'email' }),
                        props: { value: portfolio.email ?? '' },
                        onUpdate: ({ value }) => onField('email', value),
                    }),
                    field.error(h.div.class('field-error'))?.children(errorFor('email') ?? ''),
                ),
        }),
        h.h3.ref(heroHeadingRef).attr('tabindex', '-1').children('Hero'),
        portfolio.hero === undefined
            ? h.div.class('actions').children(h.p.class('hint').children('Choose library file or upload new one'), Button(h, { onPress: onChooseHero }).class('button', 'button-outline').children('Choose hero file'))
            : [
                  h.div.class('profile-hero').children(
                      MediaFigure(h, {
                          key: `profile-hero-${portfolio.hero.asset.id}`,
                          props: { active: true, placement: portfolio.hero, presentation: 'full', priority: false, renderMedia: true },
                      }),
                  ),
                  PlacementFields(h, {
                      prefix: 'hero',
                      assets,
                      value: portfolio.hero,
                      onChange: (placement) => onHero(placement),
                      children: Button(h, { onPress: onHero(undefined) })
                          .class('button', 'button-outline')
                          .children('Clear hero'),
                  }),
              ],
        h.a.class('profile-signout').attrs({ href: Session.paths.signOut, target: '_top' }).children('Sign out'),
    ];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Profile };
