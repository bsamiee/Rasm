import type messages from '#/_locales/en/messages.json';

// --- [OPERATIONS] ----------------------------------------------------------------------

const message = (name: keyof typeof messages, ...substitutions: readonly string[]): string => browser.i18n.getMessage(name, [...substitutions]);

const localize = (document: Document): void => {
    Object.assign(document.documentElement, { lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir') } satisfies Partial<HTMLElement>);
    [document, ...Array.from(document.querySelectorAll('template'), ({ content }) => content)].forEach((root) => {
        root.querySelectorAll<HTMLElement>('[data-message]').forEach((element) => {
            element.textContent = browser.i18n.getMessage(element.dataset['message'] ?? '');
        });
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { localize, message };
