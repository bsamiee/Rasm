import { test, type TestBody, type TestOptions } from 'claude-code/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const it = (name: string, body: TestBody, options: TestOptions = {}): void => {
    test(name, { timeoutMs: 60_000, ...options }, body);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { it };
