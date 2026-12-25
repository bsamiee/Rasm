import { Component } from 'effect/ui';
import { Locale } from '#/locale';

// --- [COMPOSITION] ---------------------------------------------------------------------

const LocaleKey = Component.sharedKey({ name: 'Locale', schema: Locale });

// --- [EXPORTS] -------------------------------------------------------------------------

export { LocaleKey };
