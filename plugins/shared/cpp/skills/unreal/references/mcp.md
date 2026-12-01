# [MCP]

Covers Epic's experimental `ModelContextProtocol` plug-in, which serves `unreal-mcp` from a running editor.

## [01]-[SERVER]

Editors serve `unreal-mcp` once `<uproject>` enables the `ModelContextProtocol` and `AllToolsets` plug-ins and the editor starts its server, so a refused connection means no editor serves it:
- `[/Script/ModelContextProtocolEngine.ModelContextProtocolSettings]` of `EditorPerProjectUserSettings` defaults to port 8000, path `/mcp`, `bAutoStartServer` false, and `bEnableToolSearch` true
- `-ModelContextProtocolStartServer -ModelContextProtocolPort=<port>` starts the server with an editor, and console `ModelContextProtocol.StartServer [<port>]` starts it in a running one
- Commandlets skip the auto start and serve only under `-ModelContextProtocolStartServer`
- `lsof -nP -iTCP:<port> -sTCP:LISTEN` names the PID owning the port, read before any call while more than one editor runs

## [02]-[TOOLS]

Tool search lists `list_toolsets`, `describe_toolset`, and `call_tool` alone, with fully qualified toolset names, and `describe_toolset` is read before any argument is given:
- `call_tool` `{"toolset_name": "EditorToolset.LogsToolset", "tool_name": "GetLogEntries", "arguments": {"Category": "<category>", "Pattern": "", "MaxEntries": 100}}` reads the session's log
- `AutomationTestToolset` holds `DiscoverTests`, `ListTests`, `RunTests`, `RunTestsByFilter`, `GetTestStatus`, `GetTestResults`, and `StopTests`, and `RunTests` answers once its tests end, so a task apart from the debugger's calls it while a native breakpoint can stop the engine
- `EditorToolset.EditorAppToolset` holds `StartPIE`, `StopPIE`, and `IsPIERunning` for a reproduction in PIE
- `ProgrammaticToolset.execute_tool_script` imports `json`, `math`, `datetime`, `copy`, `re`, and `time` alone and refuses `breakpoint`, so it starts no debugger
- `LiveCodingToolset.CompileLiveCoding` answers that Live Coding is not available, as Live Coding builds for Windows alone
- No toolset sets a breakpoint, steps, or reads a stack
