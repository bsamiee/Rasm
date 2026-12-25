import { type BrowserContext, type ConsoleMessage, expect, type Request, type Response, test as base, type WebError } from '@playwright/test';

// --- [VALUES] --------------------------------------------------------------------------

const ENGINE_NOTES = /^Failed to load resource: |"The execution of microtasks on this page was reordered to avoid unsafe execution\."|"Fingerprinting Protection is altering |was preloaded using link preload but not used within a few seconds |\{file: "chrome:\/\/juggler\//v;
const CANCELLED = /aborted$|cancelled/iv;
const SEVERE: ReadonlySet<string> = new Set(['assert', 'error', 'warning']);

// --- [FIXTURES] ------------------------------------------------------------------------

const test = base.extend<{ readonly problems: { readonly expect: (problem: RegExp) => void; readonly report: (problem: string) => void } }>({
    problems: [
        async ({ browser }, use) => {
            const watched = new Set<BrowserContext>();
            const expected = new Set<RegExp>();
            const reported = new Set<string>();
            const report = (problem: string): void => {
                reported.add(problem);
            };
            const request = (subject: Request, outcome: string) => report([subject.method(), subject.url(), outcome].join(' '));
            const listeners = {
                console: (message: ConsoleMessage) => (SEVERE.has(message.type()) && !ENGINE_NOTES.test(message.text()) ? report(`console ${message.type()}: ${message.text()}`) : undefined),
                weberror: (error: WebError) => report(`uncaught: ${error.error().message}`),
                requestfailed: (failed: Request) => [failed.failure()?.errorText ?? 'failed'].filter((reason) => !CANCELLED.test(reason)).forEach((reason) => request(failed, reason)),
                response: (response: Response) => (response.status() < 400 ? undefined : request(response.request(), `${response.status()}`)),
            } as const;
            const watch = (context: BrowserContext): void => {
                watched.add(context.on('console', listeners.console).on('weberror', listeners.weberror).on('requestfailed', listeners.requestfailed).on('response', listeners.response));
            };
            browser.contexts().forEach(watch);
            browser.on('context', watch);
            await use({
                expect: (problem) => {
                    expected.add(problem);
                },
                report,
            });
            browser.off('context', watch);
            watched.forEach((context) => {
                context.off('console', listeners.console).off('weberror', listeners.weberror).off('requestfailed', listeners.requestfailed).off('response', listeners.response);
            });
            const matches = (problem: string, pattern: RegExp) => pattern.test(problem);
            expect({ unexpected: [...reported].filter((problem) => ![...expected].some((pattern) => matches(problem, pattern))), missing: [...expected].filter((pattern) => ![...reported].some((problem) => matches(problem, pattern))) }, 'problems the page, its requests and its server reported').toStrictEqual({
                unexpected: [],
                missing: [],
            });
        },
        { auto: true, box: true },
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
