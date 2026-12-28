// --- [VALUES] --------------------------------------------------------------------------

const PluginLayout = { manifest: '.claude-plugin/plugin.json', types: '.claude-plugin/types', hooks: 'hooks/hooks.json', module: 'claude-code', supervisor: 'supervisor.mjs' } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { PluginLayout };
