import module java.base;

import ghidra.app.script.GhidraState;
import ghidra.framework.model.DomainFile;
import ghidra.framework.model.ProjectLocator;
import ghidra.program.model.listing.Program;
import ghidra.util.exception.CancelledException;

import headless.Fault;
import headless.Result;
import headless.Script;
import headless.Usage;

import server.Message;
import server.Programs;
import server.Reply;
import server.Server;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Serve extends Script {
    @Override
    protected String body() throws Exception {
        new Usage(getScriptName(), "").none(getScriptArgs());
        ProjectLocator locator = state.getProject().getProjectLocator();
        end(true);
        try (var programs = new Programs(state.getProject(), this, currentProgram)) {
            new Server(
                            locator.getMarkerFile().toPath().resolveSibling(locator.getName() + ".sock"),
                            request -> answer(programs, request),
                            this::println)
                    .listen();
        }
        return "Stopped serving " + locator.getName();
    }

    // --- [REQUESTS]

    private Reply answer(Programs programs, Message.Run request) {
        long start = System.nanoTime();
        Result<Optional<DomainFile>> outcome =
                programs.open(request.program()).flatMap(program -> perform(request, program));
        Duration elapsed = Duration.ofNanos(System.nanoTime() - start);
        return switch (outcome) {
            case Result.Success(var saved) -> new Reply.Ok(elapsed, saved.map(DomainFile::getPathname));
            case Result.Failure(var faults)
            when faults.stream().anyMatch(fault -> fault instanceof Fault.Thrown(CancelledException _)) ->
                    new Reply.Cancelled(elapsed);
            case Result.Failure(var faults) -> new Reply.Failed(elapsed, faults);
        };
    }

    private Result<Optional<DomainFile>> perform(Message.Run request, Program program) {
        return Result.<Boolean>attempt(
                        () -> {
                            program.withTransaction(
                                    request.script(),
                                    () -> runScript(
                                            request.script(),
                                            request.arguments().toArray(String[]::new),
                                            new GhidraState(
                                                    state.getTool(), state.getProject(), program, null, null, null)));
                            return program.isChanged();
                        },
                        Exception.class)
                .flatMap(changed ->
                        changed
                                ? Result.<Optional<DomainFile>>attempt(
                                        () -> {
                                            program.save(
                                                    Stream.concat(
                                                                    Stream.of(request.script()),
                                                                    request.arguments().stream())
                                                            .collect(Collectors.joining(" ")),
                                                    Script.MONITOR.get());
                                            return Optional.of(program.getDomainFile());
                                        },
                                        IOException.class,
                                        CancelledException.class)
                                : new Result.Success<>(Optional.empty()));
    }
}
