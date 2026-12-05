# [NX]

Nx runs plug-ins and executors in its own process tree, launched through `program` `<workspace>/node_modules/nx/dist/bin/nx.js` with `cwd` `<workspace>` and `children: true`.

## [01]-[INFERENCE]

1. `session` launch with `args` `["show", "projects"]`, `env` `{"NX_DAEMON": "false"}`, and `breakpoints` in the plug-in's `createNodes` source
2. Read the stop in `plugin-worker.js`. With `NX_ISOLATE_PLUGINS=false`, read the stop in program 1

`NX_DAEMON=false` builds the graph in the launched process, as the daemon runs outside it.

## [02]-[EXECUTORS]

1. Launch with breakpoints in the executor source and these options

   ```json
   {
     "args": ["run", "<project>:<target>", "--excludeTaskDependencies", "--skipNxCache", "--skipRemoteCache", "--outputStyle=stream"],
     "env": {"NX_DAEMON": "false", "NX_TUI": "false"}
   }
   ```

2. Answer stops in the task process, `run-batch.js` for an executor that batches tasks and `run-executor.js` for others
3. `evaluate` `{"expression": "new Error().stack"}` names the file that runs, a built `.js` path meaning a rebuild precedes a proof

- `--excludeTaskDependencies` runs the target alone over dependency outputs already built
- Detach at a stop ends the run before Nx stores its result
