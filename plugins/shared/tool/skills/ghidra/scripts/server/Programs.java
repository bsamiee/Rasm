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

// --- [SERVICES] ------------------------------------------------------------------------

public final class Programs implements AutoCloseable {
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
        if (opened.get(path) instanceof Program cached) {
            return new Result.Success<>(cached);
        }
        Result<Program> loaded =
                Result.ofNullable(
                                project.getProjectData()
                                        .getFile(path, new DefaultDomainFileFilter(Program.class, true)),
                                () -> new Fault.Invalid("Program", path, "is absent from the project"))
                        .flatMap(file ->
                                Result.<Program>attempt(
                                                () -> (Program) file.getDomainObject(
                                                        consumer, true, false, Script.MONITOR.get()),
                                                IOException.class,
                                                UsrException.class)
                                        .mapFaults(fault -> new Fault.Within("Program", path, fault)));
        if (loaded instanceof Result.Success(var program)) {
            opened.put(path, program);
        }
        return loaded;
    }

    // --- [RELEASE]

    @Override
    public void close() {
        opened.sequencedValues().reversed().stream()
                .filter(Predicate.not(current::equals))
                .forEach(program -> program.release(consumer));
    }
}
