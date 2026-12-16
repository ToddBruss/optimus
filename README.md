# Optimus

A native Mac app for running Claude Code as a background agent across many projects.

- **Sidebar** – your projects, plus the ways to program Claude: skills, subagents, commands,
  memory and settings files (hooks, permissions, MCP servers), and schedules.
- **Tasks** – each task is a headless `claude -p` session. Follow up, queue messages, resume, or
  hand the session off to an interactive terminal. Replies render as formatted Markdown with
  light syntax colouring.
- **Keep going until it's done** – Optimus re-prompts Claude after every pass until it reports
  the task complete or blocked, up to a pass limit and an optional spend limit. A failed pass is
  retried after a wait.
- **Permissions** – background tasks can't stop to ask, so each task has a permission mode
  (changeable while it runs) and each project a list of MCP servers and tools it may use.
- **Memory between tasks** – each task's closing summary is handed to later tasks in the project.
- **Status window and menu bar** – everything running, queued or waiting on you, in one place.
  Finished cards can be dragged into any order.
- **Survives quitting** – each task runs in its own session, detached from the app, writing to
  log files; Optimus re-attaches to it the next time it opens.

## Build

Requires Xcode and the `claude` CLI.

    ./build.sh            # builds build/Optimus.app
    ./build.sh --open     # build and launch
    ./build.sh --install  # build and copy to /Applications

## Where things live

- `Sources/Optimus/Store.swift` – the engine: launching runs, following their logs, continuous
  passes, retries, schedules, persistence.
- `Sources/Optimus/StreamParser.swift` – reads Claude Code's `stream-json` output.
- `Sources/Optimus/Database.swift` – SQLite storage.
- `Sources/Optimus/Views/` – the interface.

Projects, tasks, schedules and settings are stored in a SQLite database at
`~/Library/Application Support/Optimus/optimus.db`; each task's raw output is kept as log files in
`logs/` beside it. Set `OPTIMUS_HOME` to run against a different folder (useful for testing).
