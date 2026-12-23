import { assert, it } from '@effect/vitest';
import { Messages } from '@rasm/web-ui/messages';

// --- [FIXTURES] ------------------------------------------------------------------------

const messages = Messages.make(
    'en',
    { heading: 'Default', items: { one: (count: string) => `${count} file`, other: (count: string) => `${count} files` }, summary: ({ list }: { readonly list: string }) => list },
    { 'zh-Hant': { heading: 'Traditional', items: { other: (count) => count }, summary: ({ list }) => list }, 'zh-TW': { heading: 'Taiwan', items: { other: (count) => count }, summary: ({ list }) => list }, zh: { heading: 'Chinese', items: { other: (count) => count }, summary: ({ list }) => list } },
);

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    ['zh-TW-u-nu-latn', 'Taiwan'],
    ['zh-Hant-HK', 'Traditional'],
    ['zh-CN', 'Chinese'],
    ['de-DE', 'Default'],
])('resolves locale %s through regional, script and source fallbacks', (locale, heading) => {
    assert.strictEqual(messages(new Intl.Locale(locale)).heading, heading);
});

it('formats fallback plurals and list templates in the source language', () => {
    const fallback = messages(new Intl.Locale('de-DE'));
    assert.deepStrictEqual([fallback.items(1), fallback.items(1234), fallback.summary({ list: ['doors', 'windows', 'walls'] })], ['1 file', '1,234 files', 'doors, windows, and walls']);
});

it.each([
    ['ar-EG', 11, '١١ عنصرًا محددًا'],
    ['fa-IR', 123, '۱۲۳ مورد انتخاب شد'],
    ['en-GB', 123, '123 selected'],
])('counts in the plural form and digits of %s', (locale, count, text) => {
    assert.strictEqual(Messages.builtin(new Intl.Locale(locale)).selected(count), text);
});
