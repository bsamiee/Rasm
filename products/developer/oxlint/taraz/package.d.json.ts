// --- [VALUES] --------------------------------------------------------------------------

declare const metadata: Readonly<Record<'name' | 'version', string> & { repository: Readonly<Record<'directory' | 'url', string>> }>;

// --- [EXPORTS] -------------------------------------------------------------------------

export = metadata;
