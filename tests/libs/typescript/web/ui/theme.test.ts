import { assert, it } from '@effect/vitest';
import { Theme } from '@rasm/web-ui/theme';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { rule: 'a text role on a step the type scale lacks', rules: { text: { lead: { step: 9 } } }, path: /\["text"\]\["lead"\]\["step"\]/v },
    { rule: 'a part resting in a variant no table holds', rules: { parts: { hero: { variant: 'papr' } } }, path: /\["parts"\]\["hero"\]\["variant"\]/v },
    { rule: 'a variant lifted to a level nobody names', rules: { variants: { paper: { elevation: 'lifted' } } }, path: /\["variants"\]\["paper"\]\["elevation"\]/v },
    { rule: 'a space pair past the last step', rules: { space: { pairs: [[-3, 9]] } }, path: /\["space"\]\["pairs"\]/v },
] satisfies readonly { readonly rule: string; readonly rules: Parameters<typeof Theme.of>[0]; readonly path: RegExp }[])('refuses $rule and names the place', ({ rules, path }) => {
    assert.throws(() => {
        Theme.of(rules);
    }, path);
});
