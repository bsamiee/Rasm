import { Session } from '@rasm/web-hosting/auth/session';
import { InputErrorSummary } from '@rasm/web-ui/input/error-summary';
import { InputText } from '@rasm/web-ui/input/text';
import type { Localized } from '@rasm/web-ui/localized';
import { Record, type StandardSchema } from 'effect';
import type { Renderer } from 'effect/ui';
import { Button } from 'effect/ui/kit';
import { EditorMessage } from '#/editor/message';
import { PlacementFields } from '#/editor/placement-fields';
import type { EditorState } from '#/editor/state';
import { PlacementFigure } from '#/media/placement-figure';
import type { Asset } from '#/model/asset';
import { Labels } from '#/model/labels';
import type { Portfolio } from '#/model/portfolio';

// --- [VALUES] --------------------------------------------------------------------------

const signOut = Labels.confirm('Sign out without saving', 'Edits stay on this device. Files not uploaded have to be added again');

const profileFields = { name: { label: 'Display name', placeholder: 'Name or studio' }, introduction: { label: 'Introduction', placeholder: 'Optional', rows: 3 }, email: { label: 'Public contact email', placeholder: 'Optional', type: 'email' } } as const satisfies Record.ReadonlyRecord<
    typeof EditorState.ProfileField.Type,
    Pick<Extract<InputText<never>, { readonly value: string | null }>, 'label' | 'type' | 'placeholder' | 'rows'>
>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const ProfileFields = (h: Localized<typeof EditorMessage.Type>, options: { readonly portfolio: Portfolio; readonly assets: typeof Asset.Library.Service; readonly issues: readonly StandardSchema.StandardSchemaV1.Issue[]; readonly heroHeadingRef: Renderer.Ref<HTMLHeadingElement>; readonly unsaved: boolean }) => {
    const { portfolio, assets, issues, heroHeadingRef, unsaved } = options;
    return [
        ...Record.collect(profileFields, (name, row) => {
            const path = [name];
            return InputText(h, { key: `profile-${name}`, ...row, name, path, value: portfolio[name] ?? '', errors: InputErrorSummary.at(issues, path), onUpdate: (value) => EditorMessage.UpdatedProfileField({ name, value }) });
        }),
        h.h3.ref(heroHeadingRef).attr('tabindex', '-1').children('Hero'),
        portfolio.hero === undefined
            ? h.div.attr('data-row', '').children(
                  h.p.class('hint').children('Choose library file or upload new one'),
                  Button(h, { onPress: EditorMessage.SetUploadDestination({ destination: { _tag: 'Hero' } }) })
                      .class('button', 'button-outline')
                      .children('Choose hero file'),
              )
            : [
                  h.div
                      .class('profile-hero')
                      .attr('data-center', '')
                      .children(PlacementFigure(h, { key: `profile-hero-${portfolio.hero.asset.id}`, props: { active: true, placement: portfolio.hero, presentation: 'full' } })),
                  PlacementFields(h, {
                      prefix: 'hero',
                      assets,
                      value: portfolio.hero,
                      onChange: (placement) => EditorMessage.SetHero({ placement }),
                      children: Button(h, { onPress: EditorMessage.SetHero({ placement: null }) })
                          .class('button', 'button-outline')
                          .children('Clear hero'),
                  }),
              ],
        h.a
            .class('quiet-link')
            .attrs({ href: Session.paths.signOut, rel: 'external' })
            .on('click', unsaved ? EditorMessage.RequestedConfirmation({ prompt: signOut, action: EditorMessage.ConfirmedSignOut() }) : EditorMessage.ConfirmedSignOut(), { preventDefault: true })
            .children('Sign out'),
    ];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProfileFields };
