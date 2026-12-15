---
name: host
description: "Use when driving a Rhino document, .3dm file, Grasshopper 2 canvas or Grasshopper 1 Compute job, or writing C++ against the Rhino SDK"
---

# [RHINO_HOST]

Covers Rhino and Grasshopper 2 work through the `rhino-mcp-platform` server, with every application left in the background.

[REFERENCES]:
- [01]-[CPP_SDK](references/cpp-sdk.md): Build settings, types, ownership, threads, and interop of the C++ SDK

[SCRIPTS]:
- [01]-[INSTANCES](scripts/Instances.cs): Documents, slots, and Grasshopper definitions of each Rhino the router reaches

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

## [03]-[GRASSHOPPER_COMPUTE]

Use a RhinoAI slot for an open Rhino document or GH2 canvas. Use Hops or Compute for a GH1 definition with named inputs and outputs. Read its `/io` schema before posting trees to `/grasshopper`. Hops with Rhino 9 on both ends carries Model Objects and their attributes through Grasshopper serialization. Open the working file for an explicit Content Cache push after reviewing the returned objects. [Hops wire format and room plan](https://discourse.mcneel.com/t/hops-version-9-0-0-is-now-available-for-rhino-9/224067)

Rhino 9.2 and Hops 9.0.2 add a native Mac worker. Confirm the proxy has an active child and answers `/version` before asking Hops to solve. When proxy health succeeds and worker admission stalls, the packaged `compute.geometry` executable accepts a loopback listener with `-port:<port>` and `-rhinosysdir:<Rhino.app>/Contents/Frameworks`. Point Hops at that URL with local proxy mode off. Keep the process tied to the attended job and save results to a working copy. [Mac Hops release](https://discourse.mcneel.com/t/hops-9-0-2-rhino-compute-now-runs-on-your-mac/225751) · [Worker arguments](https://github.com/mcneel/compute.rhino3d/blob/f7c4be13857d3543b6d4130f4646fe311d7c22f2/src/compute.geometry/Program.cs)
