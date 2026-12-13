import { Session } from '@rasm/web-hosting/auth/session';
import { ErrorSummary } from '@rasm/web-ui/form/error-summary';
import { FormField } from '@rasm/web-ui/form/field';
import { Option, Record, type SchemaIssue } from 'effect';
import type { Renderer } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { PlacementFields } from '#/editor/placement-fields';
import type { EditorState } from '#/editor/state';
import { MediaFigure } from '#/media/figure';
import type { Asset } from '#/model/asset';
import type { Placement } from '#/model/placement';
import type { Portfolio } from '#/model/portfolio';

// --- [CONSTANTS] -----------------------------------------------------------------------

const profileFields = {
    name: { label: 'Display name', placeholder: 'Name or studio' },
    introduction: { label: 'Introduction', placeholder: 'Optional', type: 'textarea' },
    email: { label: 'Public contact email', placeholder: 'Optional', type: 'email' },
} as const satisfies Record.ReadonlyRecord<typeof EditorState.ProfileField.Type, { readonly label: string; readonly placeholder: string; readonly type?: string }>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Profile = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly portfolio: Portfolio;
        readonly assets: typeof Asset.Library.Service;
        readonly issue: Option.Option<SchemaIssue.Issue>;
        readonly heroHeadingRef: Renderer.Ref<HTMLHeadingElement>;
        readonly onField: (name: typeof EditorState.ProfileField.Type, value: string) => Msg;
        readonly onHero: (placement: typeof Placement.Type | undefined) => Msg;
        readonly onChooseHero: Msg;
    },
) => {
    const { portfolio, assets, issue, heroHeadingRef, onField, onHero, onChooseHero } = options;
    return [
        ...Record.collect(profileFields, (name, row) => {
            const path = [name];
            return FormField(h, {
                key: `profile-${name}`,
                props: { ...row, name, path, value: portfolio[name] ?? '', errors: Option.match(issue, { onNone: () => [], onSome: (current) => ErrorSummary.at(current, path) }) },
                onEmit: { Edited: ({ value }) => onField(name, value), Left: () => undefined },
            });
        }),
        h.h3.ref(heroHeadingRef).attr('tabindex', '-1').children('Hero'),
        portfolio.hero === undefined
            ? h.div.attr('data-row', '').children(h.p.class('hint').children('Choose library file or upload new one'), Button(h, { onPress: onChooseHero }).class('button', 'button-outline').children('Choose hero file'))
            : [
                  h.div
                      .class('profile-hero')
                      .attr('data-center', '')
                      .children(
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
        h.a.class('quiet-link').attrs({ href: Session.paths.signOut, target: '_top' }).children('Sign out'),
    ];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Profile };
