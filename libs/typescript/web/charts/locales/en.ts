import type { Format } from '@rasm/format/format';

// --- [VALUES] --------------------------------------------------------------------------

const en = { missing: 'No data', table: 'Data table', series: 'Series', reading: ({ title, rows }: { readonly title: string; readonly rows: readonly string[] }, format: Format) => `${title}: ${format.list(rows)}` };

// --- [EXPORTS] -------------------------------------------------------------------------

export { en };
