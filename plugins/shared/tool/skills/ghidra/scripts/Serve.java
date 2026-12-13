import module java.base;

import ghidra.app.script.GhidraScript;
import ghidra.app.script.GhidraState;
import ghidra.framework.model.DomainFile;
import ghidra.framework.model.ProjectLocator;
import ghidra.program.model.listing.Program;
import ghidra.util.exception.CancelledException;

import headless.Result;
import headless.Usage;

import server.Message;
import server.Programs;
import server.Reply;
import server.Server;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Serve extends GhidraScript {
    @Override
    public void run() throws Exception {
        new Usage(getScriptName(), "").none(getScriptArgs());
        ProjectLocator locator = state.getProject().getProjectLocator();
        end(true);
        try (var programs = new Programs(state.getProject(), this, currentProgram, monitor)) {
            new Server(
                            locator.getMarkerFile()
                                    .toPath()
                                    .resolveSibling(locator.getName() + ".sock"),
                            request -> answer(programs, request),
                            this::println)
                    .listen(monitor);
        }
    }

    // --- [REQUESTS]

    private Reply answer(Programs programs, Message.Run request) {
        long start = System.nanoTime();
        Result<Optional<DomainFile>> outcome =
                programs.open(request.program()).flatMap(program -> execute(request, program));
        Duration elapsed = Duration.ofNanos(System.nanoTime() - start);
        return switch (outcome) {
            case Result.Success(var saved) ->
                    new Reply.Ok(elapsed, saved.map(DomainFile::getPathname));
            case Result.Failure(var cause) -> new Reply.Failed(elapsed, cause);
        };
    }

    private Result<Optional<DomainFile>> execute(Message.Run request, Program program) {
        try {
            program.withTransaction(
                    request.script(),
                    () ->
                            runScript(
                                    request.script(),
                                    request.arguments().toArray(String[]::new),
                                    new GhidraState(
                                            state.getTool(),
                                            state.getProject(),
                                            program,
                                            null,
                                            null,
                                            null)));
            return program.isChanged()
                    ? save(request, program)
                    : new Result.Success<>(Optional.empty());
        } catch (Exception exception) {
            return new Result.Failure<>(Result.cause(exception));
        }
    }

    private Result<Optional<DomainFile>> save(Message.Run request, Program program)
            throws IOException, CancelledException {
        program.save(
                Stream.concat(Stream.of(request.script()), request.arguments().stream())
                        .collect(Collectors.joining(" ")),
                monitor);
        return new Result.Success<>(Optional.of(program.getDomainFile()));
    }
}
