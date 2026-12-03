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

const colors = await browser.storage.sync.get<Record<string, string>>(Colors);
Object.entries(Colors).forEach(([name, defaultValue]) => {
    document.getElementsByName(name).forEach((input) => {
        Object.assign(input, { defaultValue, value: colors[name] });
    });
});
