# [MODEL_CONTEXT_PROTOCOL]

## [01]-[SERVER]

Start the experimental `ModelContextProtocol` server with the toolsets the task needs. Enable the `AllToolsets` plug-in for the full set:

```text
-EnablePlugins=ModelContextProtocol,AllToolsets -ModelContextProtocolStartServer -ModelContextProtocolPort=<port>
```

- Connect with Streamable HTTP at `http://127.0.0.1:<port>/mcp` with the default bind address and path. The default port is 8000
- In a running editor, use `ModelContextProtocol.StartServer [<port>]` and `ModelContextProtocol.StopServer`
- Enable Auto Start Server (`bAutoStartServer`) in the Model Context Protocol editor preferences to start with the editor
- Pass `-ModelContextProtocolStartServer` to start the server in a commandlet

After `initialize`, send `notifications/initialized`. Include the returned `Mcp-Session-Id` and negotiated `MCP-Protocol-Version` in subsequent requests. Reinitialize if the session returns HTTP 404 after an editor restart.

## [02]-[TOOLS]

With `bEnableToolSearch` enabled, call `list_toolsets` for qualified names and `describe_toolset` for their schemas, then dispatch through `call_tool`. With it disabled, `tools/list` exposes the tools directly. Pass these parameters to `tools/call` to filter script logs:

```json
{
    "name": "call_tool",
    "arguments": {
        "toolset_name": "EditorToolset.LogsToolset",
        "tool_name": "GetLogEntries",
        "arguments": { "Category": "LogScript", "Pattern": "Accessed None", "MaxEntries": 100 }
    }
}
```

- Use `AutomationTestToolset.DiscoverTests` before `RunTests`. Read progress with `GetTestStatus` and outcomes with `GetTestResults`
- Use `EditorAppToolset.StartPIE` and `StopPIE` to reproduce inside Play In Editor
- Use `ProgrammaticToolset.execute_tool_script` to compose tool calls in a restricted Python environment
