import { Session } from '@rasm/web-hosting/auth/session';
import { InputErrorSummary } from '@rasm/web-ui/input/error-summary';
import { InputText } from '@rasm/web-ui/input/text';
import type { Localized } from '@rasm/web-ui/localization';
import { Option, Record, type SchemaIssue } from 'effect';
import type { Renderer } from 'effect/ui';
import { Button } from 'effect/ui/kit';
import { PlacementFields } from '#/editor/placement-fields';
import type { EditorState } from '#/editor/state';
import { PlacementFigure } from '#/media/placement-figure';
import type { Asset } from '#/model/asset';
import type { Placement } from '#/model/placement';
import type { Portfolio } from '#/model/portfolio';

// --- [VALUES] --------------------------------------------------------------------------

const profileFields = { name: { label: 'Display name', placeholder: 'Name or studio' }, introduction: { label: 'Introduction', placeholder: 'Optional', rows: 3 }, email: { label: 'Public contact email', placeholder: 'Optional', type: 'email' } } as const satisfies Record.ReadonlyRecord<
    typeof EditorState.ProfileField.Type,
    { readonly label: string; readonly placeholder: string; readonly type?: 'email'; readonly rows?: number }
>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const ProfileFields = <Msg>(
    h: Localized<Msg>,
    options: {
        readonly portfolio: Portfolio;
        readonly assets: typeof Asset.Library.Service;
        readonly issue: Option.Option<SchemaIssue.Issue>;
        readonly heroHeadingRef: Renderer.Ref<HTMLHeadingElement>;
        readonly onField: (name: typeof EditorState.ProfileField.Type, value: string) => Msg;
        readonly onHero: (placement: typeof Placement.Type | undefined) => Msg;
        readonly onChooseHero: Msg;
        readonly onSignOut: Msg | undefined;
    },
) => {
    const { portfolio, assets, issue, heroHeadingRef, onField, onHero, onChooseHero, onSignOut } = options;
    return [
        ...Record.collect(profileFields, (name, row) => {
            const path = [name];
            return InputText(h, { key: `profile-${name}`, ...row, name, path, value: portfolio[name] ?? '', errors: Option.match(issue, { onNone: () => [], onSome: (current) => InputErrorSummary.at(current, path) }), onUpdate: (value) => onField(name, value) });
        }),
        h.h3.ref(heroHeadingRef).attr('tabindex', '-1').children('Hero'),
        portfolio.hero === undefined
            ? h.div.attr('data-row', '').children(h.p.class('hint').children('Choose library file or upload new one'), Button(h, { onPress: onChooseHero }).class('button', 'button-outline').children('Choose hero file'))
            : [
                  h.div
                      .class('profile-hero')
                      .attr('data-center', '')
                      .children(PlacementFigure(h, { key: `profile-hero-${portfolio.hero.asset.id}`, props: { active: true, placement: portfolio.hero, presentation: 'full' } })),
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
        h.a
            .class('quiet-link')
            .attrs({ href: Session.paths.signOut, rel: 'external' })
            .on('click', () => onSignOut, { preventDefault: true })
            .children('Sign out'),
    ];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProfileFields };
