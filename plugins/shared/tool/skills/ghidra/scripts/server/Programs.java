package server;

import module java.base;

import ghidra.framework.model.DefaultDomainFileFilter;
import ghidra.framework.model.DomainFolder;
import ghidra.framework.model.Project;
import ghidra.program.model.listing.Program;
import ghidra.util.exception.UsrException;

import headless.Fault;
import headless.Result;
import headless.Script;

import org.apache.commons.lang3.Strings;

// --- [TYPES] ---------------------------------------------------------------------------

public final class Programs implements AutoCloseable {

    // --- [CONSTRUCTION]

    private static final DefaultDomainFileFilter PROGRAM_FILES =
            new DefaultDomainFileFilter(Program.class, true);

    private final Project project;
    private final Object consumer;
    private final Program current;
    private final SequencedMap<String, Program> opened = new LinkedHashMap<>();

    public Programs(Project project, Object consumer, Program current) {
        this.project = project;
        this.consumer = consumer;
        this.current = current;
        opened.put(current.getDomainFile().getPathname(), current);
    }

    // --- [OPENING]

    public Result<Program> open(String name) {
        String path = Strings.CS.prependIfMissing(name, DomainFolder.SEPARATOR);
        return switch (opened.get(path)) {
            case null -> load(path).mapFaults(fault -> new Fault.Within("Program", path, fault));
            case Program cached -> new Result.Success<>(cached);
        };
    }

    private Result<Program> load(String path) {
        return Result.ofNullable(
                        project.getProjectData().getFile(path, PROGRAM_FILES),
                        new Fault.Refused("is absent from the project"))
                .flatMap(file ->
                        Result.attempt(
                                () -> {
                                    var program =
                                            (Program)
                                                    file.getDomainObject(
                                                            consumer,
                                                            true,
                                                            false,
                                                            Script.MONITOR.get());
                                    opened.put(path, program);
                                    return program;
                                },
                                IOException.class,
                                UsrException.class));
    }

    // --- [CLOSING]

    @Override
    public void close() {
        opened.sequencedValues().reversed().stream()
                .filter(Predicate.not(current::equals))
                .forEach(program -> program.release(consumer));
    }
}
