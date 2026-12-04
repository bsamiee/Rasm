# [MODEL_CONTEXT_PROTOCOL]

Covers Epic's experimental `ModelContextProtocol` plug-in, which serves the editor's toolsets over HTTP.

## [01]-[SERVER]

Engines serve once the `ModelContextProtocol` and `AllToolsets` plug-ins are enabled and the server starts:
- `-EnablePlugins=ModelContextProtocol,AllToolsets -ModelContextProtocolStartServer -ModelContextProtocolPort=<port>` serves `http://127.0.0.1:<port>/mcp`
- Console `ModelContextProtocol.StartServer [<port>]` starts it in a running editor, and `ModelContextProtocol.StopServer` stops it
- `[/Script/ModelContextProtocolEngine.ModelContextProtocolSettings]` of `EditorPerProjectUserSettings` holds `bAutoStartServer`, false by default
- Port 8000 serves when no port is given, so a client configured for port 8000 reaches an engine started with none
- Commandlets skip `bAutoStartServer` and serve under `-ModelContextProtocolStartServer` alone
- `initialize` answers with an `Mcp-Session-Id` header, which each later request sends
- Servers tick on the core ticker of the game thread, so a debugger stop or a blocking script holds every answer

## [02]-[TOOLS]

Tool search, on by default through `bEnableToolSearch`, lists `list_toolsets`, `describe_toolset`, and `call_tool` alone:
1. `list_toolsets` prints each toolset's qualified name (`EditorToolset.LogsToolset`)
2. `describe_toolset` prints each tool's arguments
3. `call_tool` runs one:

    ```json
    {
        "name": "call_tool",
        "arguments": {
            "toolset_name": "EditorToolset.LogsToolset",
            "tool_name": "GetLogEntries",
            "arguments": { "Category": "<category>", "Pattern": "<regex>", "MaxEntries": 100 }
        }
    }
    ```

- `AutomationTestToolset` runs tests through `DiscoverTests`, `RunTests`, then `GetTestStatus` or `GetTestResults`
- `EditorAppToolset` `StartPIE` and `StopPIE` start and stop Play In Editor for a reproduction
- `ProgrammaticToolset` `execute_tool_script` runs a sandboxed script over other tools, with no general Python
- No toolset sets a breakpoint, steps, or reads a native stack
