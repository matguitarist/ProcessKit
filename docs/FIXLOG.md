# Fix log

## 2026-12-09 ./configure not found though the folder was given

Symptom: `Shell.run("./configure", in: source)` threw `ShellError.notFound("./configure")` unless the app's own
current folder happened to hold a `configure`.
Cause: `locate` resolved a relative path against the app's current folder; `options.directory` only reached
posix_spawn's chdir, after the lookup.
Fix: `Shell.locate(_:path:in:)` takes the folder, and `Execution.spawn` passes `options.directory`.
Rule: Resolve a relative program path against the folder the program will run in, never the app's own folder.
