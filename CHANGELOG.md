# Changelog

All notable changes to this project are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
While the version stays below `1.0.0`, breaking changes to configuration and
commands may land in a minor release; they will always be listed here.

## [Unreleased]

## [0.3.0] - 2026-12-27

### Added

- `T` in the panel and `:DotnetCounters trace [seconds]` trace the process shown
  with `dotnet-trace`, an optional tool. The panel shows the time elapsed and the
  total. `:DotnetCounters cancel` stops a trace early and keeps its file, unlike
  that of a GC dump; it can take long for a large app, and a second one forces
  it, losing the file. A trace that misses its end, as the process was killed, is
  reported as incomplete. `capture.trace.duration` sets the seconds (30),
  `capture.trace.format` `"NetTrace"` or `"Speedscope"`, and `capture.trace.cmd`
  the executable; `:checkhealth` says whether it is found
  ([#4](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/4)).
- `D` in the panel and `:DotnetCounters gcdump` take a GC dump of the process
  shown with `dotnet-gcdump`, an optional tool. The panel shows the time elapsed
  and the result, a notification gives the path, and `:DotnetCounters cancel`
  cancels it. `capture.output_dir` sets the directory (the working directory by
  default), `capture.gcdump.timeout` the seconds before giving up and
  `capture.gcdump.cmd` the executable; `:checkhealth` says whether it is found.
  A dump that leaves objects out, past 10 million, is reported as incomplete
  ([#4](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/4)).
- A process that has sent no data after ten refresh intervals says so in the
  panel, and in one notification, until its first data arrives. It is still
  waited for: with few counters `dotnet-counters` takes longer to write. Time
  paused in the debugger does not count
  ([#9](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/9)).
- A process whose data stops arriving says so too, instead of only reading
  "running": after ten refresh intervals, or twice the longest wait so far if
  that is more
  ([#9](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/9)).

### Fixed

- Metrics no longer stop when the output file passes `max_file_size`:
  `dotnet-counters` is started again until the runtime lets go of the previous
  session (for about 5 seconds), instead of the process reading "stopped" at the
  first refusal
  ([#9](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/9)).
- A `dotnet-counters` that does not exit when it is restarted for
  `max_file_size` is killed after 5 seconds, and one that cannot be killed or
  started again is reported, instead of reading "running" with no new data. If
  the process itself has ended meanwhile, it reads "stopped"
  ([#9](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/9)).
- The last samples `dotnet-counters` writes, such as those right before the
  process exits, are shown instead of being deleted with its file
  ([#9](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/9)).
- "Another metrics collection session is already in progress" is reported as an
  error; the process used to read "stopped" with no reason, as
  `dotnet-counters` exits with code 0
  ([#9](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/9)).
- `:DotnetCounters attach` without a pid reports why `dotnet-counters ps`
  failed, or that it did not answer within 15 seconds, instead of "No .NET
  processes found"
  ([#9](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/9)).
- Closing the panel when it is the last window leaves an empty window, instead
  of a panel that stayed on screen and was no longer updated
  ([#9](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/9)).
- `:edit` in the panel's window no longer replaces the panel ('winfixbuf'), and
  after `:edit!` the window is yours: toggling opens the panel again instead of
  closing your file
  ([#9](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/9)).
- The panel opens with debug sessions also when nvim-dap's `plugin/` files ran
  before `setup()` without nvim-dap being loaded, and an nvim-dap that fails to
  load is reported, here and by `:checkhealth`, instead of counting as not
  installed
  ([#9](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/9)).
- Collectors no longer keep running after Neovim exits when `setup()` was not
  called, or when they were stopped right before, as quitting during a debug
  session does. Neovim waits for all of them together, for up to 2 seconds
  ([#9](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/9)).
- `:checkhealth` reports a `dotnet-counters --version` that fails or times out,
  instead of OK with version "?"
  ([#9](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/9)).
- A `dotnet-counters` whose .NET runtime is missing is reported with the version
  it needs, instead of only "You must install or update .NET"
  ([#9](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/9)).

## [0.2.0] - 2026-11-14

### Added

- Counters from providers the panel has no section for, such as your own
  `System.Diagnostics.Metrics` meters added to `counters`, show in a Custom
  section: one line per instrument and tag set, with the last value in its unit
  and a sparkline. Histograms show their 95th percentile, and rates are shown
  per second whatever `refresh_interval` is. `custom.max_tag_sets` limits the
  tag sets shown and `custom.graphs` gives chosen instruments a full graph
  ([#3](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/3)).
- Several processes are collected at once, each with its own graphs: every
  .NET debug session adds its process, and `:DotnetCounters attach` adds one
  too. The panel shows one, listing the others under its header; `<Tab>` /
  `<S-Tab>` and `:DotnetCounters next` / `prev` switch, and the process that
  stops at a breakpoint is shown (`dap.follow`). `:DotnetCounters detach all`
  stops them all ([#2](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/2)).

### Changed

- `:DotnetCounters attach` and a new debug session add a process instead of
  replacing the one collected. When a session ends, only its process stops;
  with `dap.close_on_exit` it also leaves the panel, which closes once none is
  still collected. `:DotnetCounters detach` and `reset` act on the process
  shown.

### Fixed

- A collector that fails says why: the error of `dotnet-counters` is shown,
  where it used to read "stopped" with no message when it printed an
  exception.
- `dotnet-counters` no longer keeps running after Neovim exits, holding the
  process's session so that the next attach failed.

## [0.1.2] - 2026-11-07

### Fixed

- With two .NET debug sessions running at once (an API and a worker, say), the
  panel only reacts to the session whose process it is collecting from. Ending
  the other session no longer stops the metrics and closes the panel, and a
  breakpoint hit in the other process no longer shows this one as paused. A
  process attached by hand with `:DotnetCounters attach` is no longer stopped
  when a debug session ends
  ([#1](https://github.com/alessandropietrobelli/dotnet-counters.nvim/issues/1)).

## [0.1.1] - 2026-11-02

No change to the plugin's code.

### Added

- `:help dotnet-counters`: the help file, generated from the README with panvimdoc, so the
  documentation is there inside Neovim. Sections have short tags, such as
  `dotnet-counters-usage` and `dotnet-counters-configuration`.
- A "See also" section pointing to dotnet-tree.nvim and nuget.nvim.

## [0.1.0] - 2026-11-02

First public release.

### Added

- A side panel with live .NET runtime metrics, drawn as btop-style graphs:
  CPU (as a share of the whole machine), working set, GC heap and committed
  memory, allocation rate and time spent in the GC; GC collections per
  generation; thread pool and lock contention; exceptions per second, with a
  running count per exception type.
- ASP.NET Core: requests in flight and the p95 latency of every route, with its
  status code coloured (4xx, 5xx).
- nvim-dap integration: the panel opens when a debug session of a `coreclr` or
  `netcoredbg` adapter starts a process, says when the debugger has paused it,
  and closes when the session ends.
- `:DotnetCounters attach [pid]` for any running .NET process, with or without a
  debugger; without a pid, a picker over `dotnet-counters ps`.
- `:DotnetCounters toggle`, `open`, `close`, `detach` and `reset`; `q` and `r` in
  the panel.
- Both runtime generations: .NET 8 EventCounters and .NET 9+ `System.Runtime`
  meters are mapped onto the same metrics.
- Graph heights relative to the visible maximum, colours from absolute
  thresholds (`thresholds`), so a steady value is not red for being at its own
  top.
- Highlight groups linked to standard ones, and `:checkhealth dotnet-counters`.

### Known limitations

- The runtime accepts one metrics session per process: attaching fails while
  another `dotnet-counters`, `dotnet-monitor` or IDE profiler is collecting.
- Samples land about one refresh interval late: `dotnet-counters` writes its
  output in chunks.
- On .NET 9+ the thread pool's thread and queue counts are reported as deltas,
  so the panel shows work items per second instead.

[Unreleased]: https://github.com/alessandropietrobelli/dotnet-counters.nvim/compare/v0.3.0...HEAD
[0.3.0]: https://github.com/alessandropietrobelli/dotnet-counters.nvim/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/alessandropietrobelli/dotnet-counters.nvim/compare/v0.1.2...v0.2.0
[0.1.2]: https://github.com/alessandropietrobelli/dotnet-counters.nvim/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/alessandropietrobelli/dotnet-counters.nvim/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/alessandropietrobelli/dotnet-counters.nvim/releases/tag/v0.1.0
