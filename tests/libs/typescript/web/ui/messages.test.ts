import { assert, it } from '@effect/vitest';
import { Messages } from '@rasm/web-ui/messages';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    ['ar-EG', 11, '١١ عنصرًا محددًا'],
    ['fa-IR', 123, '۱۲۳ مورد انتخاب شد'],
    ['en-GB', 123, '123 selected'],
])('counts in the plural form and digits of %s', (locale, count, text) => {
    assert.strictEqual(Messages.builtin(new Intl.Locale(locale)).selected(count), text);
});
