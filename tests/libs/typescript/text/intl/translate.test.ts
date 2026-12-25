import { assert, it } from '@effect/vitest';
import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';

// --- [FIXTURES] ------------------------------------------------------------------------

const en = { heading: 'Default', files: (count: number, format: Format) => format.count(count, { one: 'file', other: 'files' }), chosen: ({ names }: { readonly names: readonly string[] }, format: Format) => `Chosen: ${format.list(names)}` };
const zh: typeof en = { heading: 'Chinese', files: (count, format) => `${format.number(count)} 个文件`, chosen: ({ names }, format) => `已选：${format.list(names)}` };
const messages = translate('en', en, { 'zh-Hant': { ...zh, heading: 'Traditional' }, 'zh-TW': { ...zh, heading: 'Taiwan' }, zh });

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    ['zh-TW-u-nu-latn', 'Taiwan'],
    ['zh-Hant-HK', 'Traditional'],
    ['zh-CN', 'Chinese'],
    ['de-DE', 'Default'],
])('answers locale %s with the texts of its region, script, language or source', (locale, heading) => {
    assert.strictEqual(messages(new Intl.Locale(locale)).heading, heading);
});

it.each([
    { locale: new Intl.Locale('de-DE'), texts: ['1 file', '1,234 files', 'Chosen: doors, windows, and walls'], rule: 'source texts format in the source language' },
    { locale: new Intl.Locale('zh-CN-u-nu-hanidec'), texts: ['一 个文件', '一,二三四 个文件', '已选：doors、windows和walls'], rule: 'translated texts format in the locale asked for, its digits included' },
    { locale: undefined, texts: ['1 file', '1,234 files', 'Chosen: doors, windows, and walls'], rule: 'no locale reads the source' },
])('formats values, $rule', ({ locale, texts }) => {
    const text = messages(locale);
    assert.deepStrictEqual([text.files(1), text.files(1234), text.chosen({ names: ['doors', 'windows', 'walls'] })], texts);
});

it.each([
    { preferred: ['de-DE', 'zh-HK'], heading: 'Traditional', language: 'zh-Hant', files: '12 个文件', rule: 'the first language it has of those preferred' },
    { preferred: ['fr', 'de'], heading: 'Default', language: 'en', files: '12 files', rule: 'the source where it has none' },
    { preferred: [], heading: 'Default', language: 'en', files: '12 files', rule: 'the source without a preference' },
])('answers a reader of $preferred in $language, $rule', ({ preferred, heading, language, files }) => {
    const text = messages(preferred.map((tag) => new Intl.Locale(tag)));
    assert.deepStrictEqual([text.heading, text.locale.baseName, text.files(12)], [heading, language, files]);
});
