# *BUCKAL-ONLY* Structured sub-errors for a failing build script.
#
# `tool/buildscript_run.py` prints a failing build script's output, so what went
# wrong is readable only as prose. This handler turns that prose into one
# `ActionSubError`, which `--build-report` records under `sub_errors`.
#
# Categories:
#   buildscript_tool   a program the build script ran failed or was not found;
#                      the message's first line names it
#   buildscript_panic  the crate's own `build.rs` panicked
#   buildscript_exit   neither shape was recognised

# `cc` prints the failed command as a sequence of quoted words after these.
_CC_FAILED = "command did not execute successfully (status code "
_CC_NOT_STARTED = "command `"
_CC_NOT_STARTED_END = "` failed to start: "
_CC_NOT_FOUND = "failed to find tool "

# `cmake` prints the command on a `running:` line and the status separately.
_CMAKE_FAILED = "command did not execute successfully, got: "
_CMAKE_NOT_STARTED = "failed to execute command: "
_RUNNING = "running: "

# The runner prints the script's captured stdout to stderr under this heading.
_STDOUT_HEADING = "\nStdout:\n"

_MAX_LINES = 40

def _first_quoted(text: str) -> str | None:
    """The first `"..."` word of `text`, unescaped.

    An error that was itself Debug-formatted (`.unwrap()` on a `cc::Error`)
    escapes its quotes and backslashes a second time.
    """
    parts = text.split('"')
    if len(parts) < 3:
        return None
    word = parts[1]
    if parts[0].endswith("\\"):
        word = word.removesuffix("\\").replace("\\\\", "\\")
    return word.replace("\\\\", "\\") or None

def _running_program(stderr: str) -> str | None:
    """The program on the last `running:` line, past any `cd` or `K="v"`."""
    lines = [line for line in stderr.splitlines() if line.startswith(_RUNNING)]
    if not lines:
        return None
    command = lines[-1].removeprefix(_RUNNING)
    if command.startswith("cd "):
        command = command.split(" && ", 1)[-1]
    for _ in range(command.count('" ')):
        if command.startswith('"'):
            break
        command = command.split('" ', 1)[1]
    return _first_quoted(command)

def _rest_of_line(text: str, marker: str) -> str:
    return text.split(marker, 1)[1].split("\n", 1)[0].strip()

def _failed_tool(stderr: str) -> (str | None, str) | None:
    """`(program, what happened to it)` when a program the script ran failed."""
    if _CC_FAILED in stderr:
        status, _, command = _rest_of_line(stderr, _CC_FAILED).partition("): ")
        return (_first_quoted(command), "failed ({})".format(status))
    if _CC_NOT_FOUND in stderr:
        return (_first_quoted(_rest_of_line(stderr, _CC_NOT_FOUND)), "was not found")
    for line in stderr.splitlines():
        if _CC_NOT_STARTED in line and _CC_NOT_STARTED_END in line:
            command, _, reason = _rest_of_line(line, _CC_NOT_STARTED).partition(_CC_NOT_STARTED_END)
            return (_first_quoted(command), "failed to start ({})".format(reason))
    if _CMAKE_FAILED in stderr:
        return (_running_program(stderr), "failed ({})".format(_rest_of_line(stderr, _CMAKE_FAILED)))
    if _CMAKE_NOT_STARTED in stderr:
        return (_running_program(stderr), "failed to start ({})".format(_rest_of_line(stderr, _CMAKE_NOT_STARTED)))
    return None

def _panic_message(stderr: str) -> str | None:
    if "panicked at " not in stderr:
        return None
    text = "panicked at " + stderr.split("panicked at ", 1)[1]
    for end in ("\nstack backtrace:", "\nnote: ", "\nBuild script "):
        text = text.split(end, 1)[0]
    return text.strip()

def _diagnostics(stdout: str) -> list[str]:
    """The script's `cargo:warning=` lines and plain output, bounded.

    Plain lines count: `cl.exe` writes its errors to stdout, which `cc` passes
    through unprefixed. Other directives and the `NAME = Some(..)` / `= None`
    lines `cc` and `cmake` print for each variable they read do not.
    """
    lines = []
    for line in stdout.splitlines():
        line = line.strip().removeprefix("cargo:warning=").removeprefix("cargo::warning=")
        if not line or line.startswith("cargo:") or line.endswith(" = None") or " = Some(" in line:
            continue
        lines.append(line)
    if len(lines) <= _MAX_LINES:
        return lines
    kept = [line for line in lines if "error" in line.lower()][:_MAX_LINES] or lines[-_MAX_LINES:]
    return kept + ["({} of {} lines shown)".format(len(kept), len(lines))]

def buildscript_error_handler(ctx: ActionErrorCtx) -> list[ActionSubError]:
    # Only the script's own stderr says why it failed: its stdout can carry a
    # tool failure the script tolerated.
    stderr, _, stdout = ctx.stderr.replace("\r\n", "\n").partition(_STDOUT_HEADING)
    tool = _failed_tool(stderr)
    panic = _panic_message(stderr)
    if tool:
        category = "buildscript_tool"
        head = "`{}` {}".format(tool[0] or "unknown program", tool[1])
    elif panic:
        category = "buildscript_panic"
        head = panic
    else:
        category = "buildscript_exit"
        head = "the build script failed without naming a program or panicking"
    return [ctx.new_sub_error(
        category = category,
        message = "\n".join([head] + _diagnostics(stdout + "\n" + ctx.stdout)),
    )]
