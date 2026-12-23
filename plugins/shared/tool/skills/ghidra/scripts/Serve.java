import module java.base;

import com.google.common.collect.Lists;

import ghidra.app.script.GhidraState;
import ghidra.framework.model.ProjectLocator;
import ghidra.program.model.listing.Program;

import headless.Result;
import headless.Script;

import server.Programs;
import server.Server;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public class Serve extends Script {
    @Override
    protected String form() {
        return "";
    }

    @Override
    protected String body() throws Exception {
        none(List.of(getScriptArgs()));
        ProjectLocator locator = state.getProject().getProjectLocator();
        Path socket = locator.getMarkerFile().toPath().resolveSibling(locator.getName() + ".sock");
        end(true);
        try (var programs = new Programs(state.getProject(), this, currentProgram)) {
            new Server(
                            socket,
                            request ->
                                    programs.open(request.program())
                                            .flatMap(program -> perform(request, program)),
                            this::println)
                    .listen();
        }
        return "Stopped serving " + locator.getName();
    }

    private Result<Optional<String>> perform(Server.Run request, Program program) {
        String[] arguments = request.arguments().toArray(String[]::new);
        var requested =
                new GhidraState(state.getTool(), state.getProject(), program, null, null, null);
        return Result.attempt(
                () -> {
                    program.withTransaction(
                            request.script(),
                            () -> {
                                runScript(request.script(), arguments, requested);
                                return program;
                            });
                    boolean changed = program.isChanged();
                    if (changed) {
                        program.save(
                                String.join(" ", Lists.asList(request.script(), arguments)),
                                MONITOR.get());
                    }
                    return Optional.of(program.getDomainFile().getPathname()).filter(_ -> changed);
                },
                Exception.class,
                LinkageError.class,
                StackOverflowError.class);
    }
}
