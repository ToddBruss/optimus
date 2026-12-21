# Optimus

A native Mac app for running [Claude Code](https://claude.com/claude-code) as a background agent
across many projects.

Give a project a task, and Optimus runs it as a headless Claude Code session: it keeps Claude
going until the work is done, asks you when it needs permission, and shows you what changed.
Tasks keep running when you quit the app.

## Features

- **Sidebar** – your projects, plus the ways to program Claude: skills, subagents, commands,
  memory and settings files (hooks, permissions, MCP servers), and schedules.
- **Tasks** – each task is a headless `claude -p` session. Follow up, queue messages, attach
  images, resume, or hand the session off to an interactive terminal. Replies render as
  formatted Markdown with light syntax colouring.
- **Keep going until it's done** – Optimus re-prompts Claude after every pass until it reports
  the task complete or blocked, up to a pass limit and an optional spend limit. A failed pass is
  retried after a wait; one stopped by your usage limit waits until the limit resets. All of
  this, and the model and reasoning effort, can be changed while the task runs.
- **A copy of its own** – in a git repository a task can work in its own copy of the project
  (a worktree, started from the files as they are, uncommitted changes included), so tasks
  can't collide with each other or with you. Its **Changes** page shows what it did, file by
  file, and applies it to the project when you're ready. Tasks working in the project itself
  show the files they edited.
- **Permissions** – each task has a permission mode (changeable while it runs) and each project
  a list of MCP servers and tools it may use. When a task needs something its mode doesn't
  cover, it asks, in the window and in a notification; unanswered, the question is refused
  after a wait you choose and the task carries on.
- **Memory between tasks** – each task's closing summary is handed to later tasks in the project.
- **Long tasks** – a task's history is compacted once it passes a size you set, and `/clear`
  empties it.
- **Schedules** – at an interval or at a set time on chosen days, each with its own permissions,
  model, limits and tidying of old runs.
- **Search and Archive** – search every task's title, your messages and what Claude said and did
  from the sidebar (⌥⌘F). Put finished tasks away in the Archive, one or many at a time.
- **Usage** – what your tasks have cost, by project and by model, and how much of your account's
  usage credits is left (⌘U, or type `/usage`).
- **Status window and menu bar** – everything running, queued or waiting on you, in one place
  (⇧⌘S). Finished cards can be dragged into any order.
- **Survives quitting** – each task runs in its own session, detached from the app, writing to
  log files; Optimus re-attaches to it the next time it opens.

## Requirements

- macOS 15 or later
- Xcode 16 or later, to build
- The `claude` CLI, installed and signed in. Optimus looks for it in `~/.local/bin`,
  `~/.claude/local`, `/opt/homebrew/bin` and `/usr/local/bin`; set another path in Settings.

## Build and install

There is no packaged download yet; build it from source.

    git clone https://github.com/ToddBruss/optimus.git
    cd optimus

    ./build.sh            # builds build/Optimus.app
    ./build.sh --open     # build and launch
    ./build.sh --install  # build and copy to /Applications

The app is signed ad hoc, for running on the Mac that built it.

## Getting started

1. Open Optimus and add a project (⌘O): any folder you'd run Claude Code in.
2. Type what you want done, choose a permission mode and model, and start the task (⌘↩).
3. Carry on with something else. Optimus notifies you when the task finishes or needs you.

Tasks run with your own Claude Code account, settings and permissions, and can read and change
files in the project just as `claude` would in a terminal. Choose the permission mode with that
in mind.

## Development

    xcrun swift test      # run the tests

The tests run the real engine against a stand-in for `claude` and real git in temporary folders.
They use a data folder of their own and never touch yours.

Where things live:

- `Sources/Optimus/Store.swift` – the engine: launching runs, following their logs, continuous
  passes, retries, schedules, persistence.
- `Sources/Optimus/StreamParser.swift` – reads Claude Code's `stream-json` output.
- `Sources/Optimus/Git.swift` – task copies (worktrees), and what changed in them.
- `Sources/Optimus/Search.swift` – search across tasks and their logs.
- `Sources/Optimus/Database.swift` – SQLite storage.
- `Sources/Optimus/Views/` – the interface.
- `Tests/OptimusTests/` – logic, git and engine tests.

Projects, tasks, schedules and settings are stored in a SQLite database at
`~/Library/Application Support/Optimus/optimus.db`; each task's raw output is kept as log files in
`logs/` beside it, and task copies in `worktrees/`. Set `OPTIMUS_HOME` to run against a different
folder (useful for testing).

## License

Optimus is released under the [MIT License](LICENSE).

Optimus is an independent project and is not affiliated with or endorsed by Anthropic. Claude and
Claude Code are trademarks of Anthropic.
