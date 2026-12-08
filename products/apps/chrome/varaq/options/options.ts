import { Record } from 'effect';
import { Colors } from '#/colors';
import { localize } from '#/locale';

// --- [COMPOSITION] ---------------------------------------------------------------------

localize();

document.addEventListener('change', ({ target }) => {
    if (target instanceof HTMLInputElement) {
        browser.storage.sync.set({ [target.name]: target.value }).catch(reportError);
    }
});

document.addEventListener('reset', () => {
    browser.storage.sync.clear().catch(reportError);
});

Record.toEntries(await browser.storage.sync.get<typeof Colors>(Colors)).forEach(([name, value]) => {
    document.getElementsByName(name).forEach((input) => {
        Object.assign(input, { defaultValue: Colors[name], value });
    });
});
