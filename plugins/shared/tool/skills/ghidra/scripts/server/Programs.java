package server;

import module java.base;

import ghidra.framework.model.DefaultDomainFileFilter;
import ghidra.framework.model.DomainFile;
import ghidra.framework.model.DomainFolder;
import ghidra.framework.model.Project;
import ghidra.program.model.listing.Program;
import ghidra.util.exception.CancelledException;
import ghidra.util.exception.VersionException;
import ghidra.util.task.TaskMonitor;

import headless.Result;

import org.apache.commons.lang3.Strings;

// --- [SERVICES] ------------------------------------------------------------------------

public final class Programs implements AutoCloseable {
    private final Project project;
    private final Object consumer;
    private final Program current;
    private final TaskMonitor monitor;
    private final Map<String, Program> opened = new HashMap<>();

    public Programs(Project project, Object consumer, Program current, TaskMonitor monitor) {
        this.project = project;
        this.consumer = consumer;
        this.current = current;
        this.monitor = monitor;
        opened.put(current.getDomainFile().getPathname(), current);
    }

    // --- [OPENING]

    public Result<Program> open(String name) {
        String path = Strings.CS.prependIfMissing(name, DomainFolder.SEPARATOR);
        return switch (opened.get(path)) {
            case Program cached -> new Result.Success<>(cached);
            case null ->
                    switch (project.getProjectData()
                            .getFile(path, new DefaultDomainFileFilter(Program.class, true))) {
                        case null ->
                                new Result.Failure<>(
                                        "Project holds no program `%s`".formatted(path));
                        case DomainFile file -> load(path, file);
                    };
        };
    }

    private Result<Program> load(String path, DomainFile file) {
        try {
            var program = (Program) file.getDomainObject(consumer, true, false, monitor);
            opened.put(path, program);
            return new Result.Success<>(program);
        } catch (VersionException | IOException | CancelledException exception) {
            return new Result.Failure<>(
                    "Program `%s` did not open, %s".formatted(path, Result.cause(exception)));
        }
    }

    // --- [RELEASE]

    @Override
    public void close() {
        opened.values().stream()
                .filter(Predicate.not(current::equals))
                .forEach(program -> program.release(consumer));
    }
}
