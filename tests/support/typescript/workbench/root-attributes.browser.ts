import { Iterable } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Iterable.forEach(new URLSearchParams(location.search), ([name, value]) => {
    document.documentElement.setAttribute(name, value);
});
