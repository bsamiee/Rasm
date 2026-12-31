import { Component } from 'effect/ui';
import { Locale } from '#/locale';

// --- [VALUES] --------------------------------------------------------------------------

const LocaleKey = Component.sharedKey({ name: 'Locale', schema: Locale });

// --- [EXPORTS] -------------------------------------------------------------------------

export { LocaleKey };
