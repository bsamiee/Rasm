---
name: host
description: "Use when driving a Rhino document, .3dm file, Grasshopper 2 canvas or Grasshopper 1 Compute job, or writing C++ against the Rhino SDK"
---

# [RHINO_HOST]

Use `rhino-mcp-platform` for Rhino documents and Grasshopper 2 canvases. Use Compute for Grasshopper 1 HTTP jobs. Leave applications in the background.

[REFERENCES]:
- [01]-[CPP_SDK](references/cpp-sdk.md): Build settings, types, ownership, threads, and interop of the C++ SDK

[SCRIPTS]:
- [01]-[INSTANCES](scripts/Instances.cs): Documents, slots, and Grasshopper definitions of each Rhino the router reaches
- [02]-[STARTHOPS](scripts/StartHops.csx): One packaged GH1 worker per Rhino process at the Hops loopback port, an occupied port left alone

## [01]-[TOOLS]

Tools load through ToolSearch as `mcp__plugin_rhino_rhino-mcp-platform__<tool>`:
- `run_csharp` compiles C# 10 on Rhino's main thread, and `#r "<assembly>"` goes below line 1, where its server inserts `using` lines
- `g2_apply_graph` opens the Grasshopper 2 editor where none is open, then places, connects, and solves a whole definition in one call

Members come from installed assemblies, with `/Applications/Rhino 9.app/Contents/Frameworks/RhCore.framework/Versions/A/Resources` as `<rhcore>`:
- Referenced build of a project -> `inspect_external_assembly` of `roslyn-codelens`, `mode` `namespace` with one `namespaceFilter`
- Installed RhinoCommon -> `ilspycmd -t <Namespace.Type> <rhcore>/RhinoCommon.dll`
- Installed Grasshopper 2 -> `ilspycmd -t <Namespace.Type> <rhcore>/ManagedPlugIns/Grasshopper2Plugin.rhp/Grasshopper2.dll`

## [02]-[SESSION]

Sessions run in order:
1. `dotnet run scripts/Instances.cs` lists each Rhino with its slots, documents, and Grasshopper definitions
2. With none listed, `open -g -a "Rhino 9" --args -nosplash` opens an untitled document in the background, which the router adopts as a slot
3. `close_doc` saves the task's document to `path` or discards it, and Rhino then quits with no prompt

Rhino and its router follow host rules:
- Documents hold the listener a slot names, and a Rhino opened from Dock or Finder waits at its Start window with no document
- Launch arguments reach a new instance alone, so a Rhino at its Start window leaves it through File > New or a quit and the launch above
- Tool calls with no slot listed start a Rhino that takes focus, and one already at its Start window fails that start with `startup_timeout`
- Listeners start where RhinoAI's MCP auto-load option is on and one of its agents is enabled, or where `RHINO_MCP_AUTOSTART_PORT` holds a value
- Start, progress, Settings, and About panels hide while Rhino is inactive, and a window capture still shows them
- Quits with an edited document ask in a file panel, where Delete discards

Slots can change owners, and writes check their document:
- Resolve the `RhinoDoc` by full path and a known object ID inside the `run_csharp` call that writes it
- Write an issue copy with `Write3dmFile` and `UpdateDocumentPath = false`
- Reopen the written file with `File3dm.Read` and compare the changed object's ID, geometry, and units
- `save_doc` success and a matching object count can describe another revision

## [03]-[GRASSHOPPER_COMPUTE]

Hops and Compute run GH1 definitions with named inputs and outputs:
- Read the `/io` schema before posting trees to `/grasshopper`
- Hops with Rhino 9 on both ends carries Model Objects and their attributes through Grasshopper serialization
- Review returned objects, then open the working file for an explicit Content Cache push

When the Hops proxy answers and `/activechildren` stays at zero, start the native Mac worker of Rhino 9.2 and Hops 9.0.2 in order:
1. Set one HTTP loopback address and port in GH1 Hops preferences, with automatic local mode off
2. Run `_-ScriptEditor _R "<absolute path to scripts/StartHops.csx>"` in GH1
3. Confirm the worker answers `/version` before sending a job

Exported requests can hold a worker-local cache key, and moves to another worker follow cache rules:
- Send a self-contained graph as reviewed GH bytes in `algo` (base64), with `pointer` cleared and `cachesolve` off
- Keep referenced files of linked definitions in their original layout
- Compare decoded geometry and units against the source, as equivalent Grasshopper archives can differ in compressed bytes
- Keep requested model units apart from the response envelope
