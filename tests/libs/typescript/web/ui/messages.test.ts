import { assert, it } from '@effect/vitest';
import { Messages } from '@rasm/web-ui/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const messages = Messages.make(
    'en',
    { heading: 'Default', items: { one: (count: string) => `${count} file`, other: (count: string) => `${count} files` }, summary: ({ list }: { readonly list: string }) => list },
    { 'zh-Hant': { heading: 'Traditional', items: { other: (count) => count }, summary: ({ list }) => list }, 'zh-TW': { heading: 'Taiwan', items: { other: (count) => count }, summary: ({ list }) => list }, zh: { heading: 'Chinese', items: { other: (count) => count }, summary: ({ list }) => list } },
);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    ['zh-TW-u-nu-latn', 'Taiwan'],
    ['zh-Hant-HK', 'Traditional'],
    ['zh-CN', 'Chinese'],
    ['de-DE', 'Default'],
])('resolves locale %s through regional, script and source fallbacks', (locale, heading) => {
    assert.strictEqual(messages(new Intl.Locale(locale)).heading, heading);
});

it('memoizes message tables across distinct Intl.Locale instances with the same baseName', () => {
    assert.strictEqual(messages(new Intl.Locale('zh-TW')), messages(new Intl.Locale('zh-TW')));
});

it('formats fallback plurals and list templates in the source language', () => {
    const fallback = messages(new Intl.Locale('de-DE'));
    assert.deepStrictEqual([fallback.items(1), fallback.items(1234), fallback.summary({ list: ['doors', 'windows', 'walls'] })], ['1 file', '1,234 files', 'doors, windows, and walls']);
});

it('selects the Arabic CLDR plural and formats its count in Arabic digits', () => {
    assert.strictEqual(Messages.builtin(new Intl.Locale('ar-EG')).selected(11), '١١ عنصرًا محددًا');
});

it('formats Persian counts in Persian digits and English counts in English digits', () => {
    assert.strictEqual(Messages.builtin(new Intl.Locale('fa-IR')).selected(123), '۱۲۳ مورد انتخاب شد');
    assert.strictEqual(Messages.builtin(new Intl.Locale('en-GB')).selected(123), '123 selected');
});
