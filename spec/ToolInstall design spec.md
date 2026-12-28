# ToolInstall design spec

Dec 23, 2026 · @Jeffrey

## Summary

ToolInstall is a PowerShell 7 module that treats a missing command as a page fault. Command lookup fails, a handler maps the command name to an install recipe, the user approves a plan, ToolInstall installs the tool and anything the install itself needs, then resumes the original command with its arguments and pipeline intact. Each resolved fault is written to a catalog, so the next machine installs from a known recipe instead of repeating the lookup.

The name carries the design. A page fault has a trap, a handler, a backing store, a mapping step and a restart of the faulting instruction. ToolInstall has the same five parts: `CommandNotFoundAction`, the fault engine, the catalog, the installer, and re-invocation by absolute path. Cmdlet nouns use the `ToolInstall` prefix.

| Prior art | What it does on a missing command | Gap ToolInstall fills |
| --- | --- | --- |
| [Microsoft.WinGet.CommandNotFound](https://devblogs.microsoft.com/commandline/winget-commandnotfound/) | Suggests a winget package after the error | No install, no resume, Windows only |
| [PowerShell `command-not-found` module](https://devblogs.microsoft.com/powershell/what-are-feedback-providers/) | Relays Ubuntu’s suggestion after the error | Suggestion only |
| [aqua lazy install](https://aquaproj.github.io/docs/reference/lazy-install) | Installs on first run, through shims for tools already declared in `aqua.yaml` | Needs prior declaration; no consent step |
| [pkgx shell integration](https://docs.pkgx.sh/appendix/deeper-dives/shellcode) | Runs the tool from its own store via a not-found handler | Own package universe; nothing lands in the system package manager |

## Goals and non-goals

Goals:

- A missing native tool typed at the prompt becomes one plan, one consent prompt, an install, and the original command running.
- ToolInstall delegates to the platform’s package managers. It does not become one.
- Nothing installs without consent, either an explicit answer or an auto-consent window the user configured and did not interrupt, and nothing faults in a non-interactive session unless policy allows it.
- Every successful install adds evidence to the catalog: mechanism, package, architecture, OS version, scope and install location.
- The catalog ships with the module, so a new machine resolves common tools with no search and no LLM.
- Target is PowerShell 7.0 or later on Windows first, then macOS and Linux.

Non-goals:

- Version pinning and per-project environments. aqua and mise own that.
- PowerShell cmdlets and modules. A `Verb-Noun` miss belongs to PSResourceGet; `Find-PSResource -CommandName` is a later resolver.
- Upgrade and uninstall management. The package manager that installed the tool owns its lifecycle.
- Tools that are shell functions rather than executables, such as `nvm` on Unix.

## Fault mechanism

The trap is `$ExecutionContext.InvokeCommand.CommandNotFoundAction`, and the handler must do no work. It only decides whether the name is a candidate and, if so, returns a shim scriptblock through `CommandScriptBlock`. All resolving, prompting and installing happens later, when the shim executes.

That split is forced by how the engine calls the handler. The behaviors below were read from [CommandDiscovery.cs](https://github.com/PowerShell/PowerShell/blob/master/src/System.Management.Automation/engine/CommandDiscovery.cs) and [GetCommandCommand.cs](https://github.com/PowerShell/PowerShell/blob/master/src/System.Management.Automation/engine/GetCommandCommand.cs), then confirmed with a prototype on PowerShell 7.5.4 (Linux x64). They need repeating on Windows 11 x64 and ARM64.

| Engine behavior | Consequence for the design |
| --- | --- |
| The handler fires twice per miss: first for `get-git`, then for `git` | Ignore any name starting with `get-`; never fault on `Verb-Noun` names |
| `Get-Command git -ErrorAction Ignore` fires the handler, then discards its result | A prompt or network call in the handler would fire on every probe in every profile and script |
| Exceptions thrown in the handler are swallowed | The handler cannot report errors; the shim reports them, and the module keeps its own trace log |
| All handlers for a pipeline fire before any stage runs | `a \| b` with two missing tools yields two shims; the first shim to run plans both |
| The handler fires for `./tool`, `/path/tool` and `tool.exe` | Skip names containing a path separator; strip a trailing `.exe` before lookup |
| `CommandOrigin` is `Runspace` for statements typed at the prompt, including `foreach` and `if` bodies; it is `Internal` inside scriptblocks, functions and script files | Default policy faults on `Runspace`, and on `Internal` when the call stack holds only scripts and functions that the user runs |
| The shim is named `LookupHandlerReplacementFor<<git>>`; `$MyInvocation.InvocationName` is still `git` | Read the command name from `InvocationName` or bake it into the shim |
| `GetNewClosure()` rebinds the shim to a new dynamic module | Build the shim bound to the ToolInstall module, or `$script:` state is lost |
| The handler is one delegate slot, not a list | Save the previous handler, call it first, restore it in the module’s `OnRemove`; warn if another module overwrites the slot |

```powershell
$previous = $ExecutionContext.InvokeCommand.CommandNotFoundAction
$ExecutionContext.InvokeCommand.CommandNotFoundAction = {
    param($name, $e)
    if ($previous) { $previous.Invoke($name, $e); if ($e.StopSearch) { return } }
    if (Test-TICandidate -Name $name -Origin $e.CommandOrigin) {   # pure, in-memory, no I/O
        $e.CommandScriptBlock = $shim                                     # work happens when this runs
    }
}
```

The shim resolves and installs in `begin`, then resumes the tool by absolute path. Resuming by name would re-enter lookup and loop if the install did not land on `PATH`.

```powershell
$shim = {
    begin {
        $tool = Invoke-TI -Name $MyInvocation.InvocationName      # resolve, plan, consent, install, verify
        if ($MyInvocation.ExpectingInput) {
            $sp = { & $tool.Path @args }.GetSteppablePipeline($MyInvocation.CommandOrigin, $args)
            $sp.Begin($true)
        }
    }
    process { if ($sp) { $sp.Process($_) } }
    end     { if ($sp) { $sp.End() } else { & $tool.Path @args } }
}
```

The two resume paths exist because of the terminal. In the prototype, both paths preserved arguments, `$LASTEXITCODE` and `$?`, and the steppable path streamed pipeline input. The steppable path cost the tool its stdout TTY; the plain `& $tool.Path @args` path kept it. Interactive tools such as `python`, `ssh` and `vim` need the TTY, so the shim uses the steppable pipeline only when input is piped in.

If the user declines or the install fails, the shim throws the same `CommandNotFoundException` the engine would have thrown.

PowerShell’s feedback providers (`IFeedbackProvider`, trigger `CommandNotFound`) are not the primary mechanism. They run after the command line has failed and can only print suggestions, so they cannot resume a pipeline. The feature is [experimental in 7.4 and 7.5](https://learn.microsoft.com/en-us/powershell/scripting/learn/experimental-features). ToolInstall registers one only for its suggest-only mode.

## Fault lifecycle

A fault runs eight steps, and any failure before step 8 ends with the engine’s normal command-not-found error.

1. **Trap.** Lookup fails; the handler filters the name and returns the shim. No I/O.
2. **Resolve.** The shim asks the resolver chain for recipes that provide the command.
3. **Fit.** Recipes are filtered by OS, OS version, architecture and requested scope, then ranked.
4. **Plan.** The chosen recipe’s `requires` are resolved recursively into an ordered install plan.
5. **Consent.** The user sees the whole plan once: packages, mechanisms, scope, elevation, and where each recipe came from. With auto-consent set, the plan proceeds after a 10-second window unless a key is pressed.
6. **Install.** Steps run in dependency order; the session `PATH` is refreshed after each.
7. **Verify and record.** ToolInstall locates the binary, checks its architecture, runs the recipe’s verify command, and writes an observation to the learned catalog.
8. **Resume.** The original command runs by absolute path with its original arguments and pipeline.

The consent prompt offers Yes, No, Never for this command, Change scope, and Details. Details prints the exact commands that will run.

## Resolution: command to package

Resolution is a chain of four resolvers, tried in order of trust, and the LLM is last. The LLM proposes candidates; a package index must confirm each one before the user ever sees it.

| Order | Resolver | Answers from | Trust |
| --- | --- | --- | --- |
| 1 | Shipped catalog | `Catalog/<os>.json` inside the signed module | Reviewed and released |
| 2 | Learned catalog | Recipes this user has already approved and installed | User’s own history |
| 3 | Package indexes | [`winget search --command`](https://learn.microsoft.com/en-us/windows/package-manager/winget/search), `scoop search`, `brew which-formula`, `apt-file`, `dnf provides`, `pacman -F` | The index’s own vetting |
| 4 | LLM | A structured candidate list: mechanism, package id, reason | None until an index confirms it |

Rules for the LLM resolver:

- It receives the command name, OS, OS version and architecture. It never receives arguments, which carry URLs, paths and tokens.
- Its output is schema-constrained data. Nothing it returns is executed.
- Each candidate is checked against the named package manager: the package exists, and where the index records commands, it claims this one.
- It may not return a download URL or an install script in v1. Those recipes exist only in the reviewed shipped catalog.
- The consent prompt labels the recipe as LLM-proposed and shows the publisher from the index.
- The provider is pluggable through `Register-TIResolver`. Adapters ship for an OpenAI-compatible endpoint, the Anthropic API and a local Ollama model.

Typos must not become installs or LLM calls. A name within edit distance 2 of an existing command is treated as a typo and not faulted. A name that misses resolvers 1 to 3 prompts “Search for an installer?” before any network call.

The mapping is many-to-many. One package provides several commands (`node`, `npm`, `npx`), and one command has several providers (`python`, `java`). When more than one recipe fits, the prompt lists them and remembers the choice in the learned catalog.

A bare machine has no API key and possibly no index, so the shipped catalog has to cover the bootstrap set by itself. That is the purpose of the seed file of 310 Windows tools.

## Catalog: the generated data file

The catalog is JSON in two layers: a shipped file per OS inside the module, and a learned file per user that every install appends to. The learned layer cannot live in the module directory, and learned recipes reach other users through a release, not through self-modification.

| Layer | Location | Written by | Read order |
| --- | --- | --- | --- |
| Shipped | `<module>/Catalog/windows.json`, `macos.json`, `linux.json` | The release pipeline only | First |
| Learned | `%LOCALAPPDATA%\ToolInstall\learned.json` or `~/.config/toolinstall/learned.json` | ToolInstall, after each verified install | Second |

Three facts rule out writing into the module at runtime. An `AllUsers` module directory is read-only to the user. A signed module’s catalog signature breaks when a file changes. A module update replaces the directory.

Promotion closes the loop. `Export-TIRecipe` emits a learned entry as a pull-request-ready fragment with paths rewritten to environment-variable form and user names removed. CI runs `Test-TIRecipe` on an OS and architecture matrix. A merged recipe ships in the next module release, or sooner through `Update-TICatalog` if the catalog is published as its own signed data package.

A tool entry holds the commands it provides, one recipe per install mechanism, and the observations that prove the recipe worked. This example uses values from the current [Git.Git manifest](https://github.com/microsoft/winget-pkgs/tree/master/manifests/g/Git/Git) in winget-pkgs; the observation is illustrative.

```json
{
  "id": "git",
  "name": "Git",
  "category": "vcs",
  "commands": ["git"],
  "commandsSource": "manifest",
  "verify": { "type": "run", "command": "git", "args": ["--version"] },
  "recipes": [
    {
      "mechanism": "winget",
      "package": "Git.Git",
      "source": "winget",
      "requires": ["winget"],
      "arch": ["x64", "arm64"],
      "scopes": ["CurrentUser", "AllUsers"],
      "installerTypes": ["inno"],
      "minOS": null,
      "elevation": ["elevatesSelf"],
      "path": { "hints": ["%ProgramFiles%\\Git\\cmd", "%LOCALAPPDATA%\\Programs\\Git\\cmd"], "persist": "installer" },
      "provenance": { "source": "winget-pkgs", "manifestVersion": "2.56.1.2", "checked": "2026-12-23" }
    }
  ],
  "observations": [
    {
      "date": "2027-01-04", "osVersion": "10.0.26100", "arch": "arm64", "binArch": "arm64",
      "scope": "CurrentUser", "mechanism": "winget", "package": "Git.Git", "toolVersion": "2.56.1",
      "location": "%LOCALAPPDATA%\\Programs\\Git\\cmd\\git.exe", "pathAdded": ["%LOCALAPPDATA%\\Programs\\Git\\cmd"],
      "result": "ok"
    }
  ]
}
```

| Field | Meaning |
| --- | --- |
| `commands` | Every command name the tool provides; the index from command to tool is built from this at load |
| `commandsSource` | `manifest` when the package’s own metadata names every command, `partial` when it names some, `curated` when the mapping is a person’s or a model’s claim |
| `verify` | `run` a command and expect exit code 0, or `exists` for GUI tools: locate the binary and check its architecture only |
| `recipes[].mechanism` | `winget`, `scoop`, `brew`, `apt`, `dnf`, `npm`, `uv`, `dotnet-tool`, `cargo`, `preinstalled`, or `url` (shipped catalog only) |
| `recipes[].requires` | Tool ids that must be present first; drives recursion |
| `recipes[].arch` | Architectures the package publishes natively; `any` for script-based tools |
| `recipes[].scopes` | Scopes the package declares; empty means the installer decides |
| `recipes[].minOS` | Lowest OS version or build the package declares. When it comes from the publisher's documentation instead of the winget manifest, `provenance.minOSSource` holds the address |
| `recipes[].windowsType` | Optional. `client` or `server`, when the publisher rules out the other kind of Windows. `windowsTypeHint` says what to do instead |
| `recipes[].path` | Where the binary lands and who persists `PATH`: `installer`, `manager`, `toolinstall` or `none` |
| `recipes[].resume` | `false` when the tool cannot run straight after install, for example after a required restart |
| `observations[]` | One row per verified install: platform, scope, binary architecture, tool version, location, result |

Recipes describe how to install; observations record that it worked on a specific platform. A recipe with no observation for the current platform is shown as untested in the consent prompt. A failed install is recorded too, so the same recipe is not offered again on that platform.

The module also renders `CATALOG.md` from the JSON at build time, as the human-readable document of commands, mechanisms and locations.

The Windows seed, `Catalog/windows.json`, holds 310 tools and 416 commands chosen for developers, AI coders, IT pros, security and data work on Windows 11. 237 recipes use winget, 35 use `uv tool`, 36 use npm, 1 uses `dotnet tool`, and winget itself is the preinstalled root. 141 packages publish a native ARM64 build. Every package id was matched against winget-pkgs, the npm registry or PyPI on 2026-12-23. No recipe has been install-tested, so `observations` is empty throughout.

Building the seed tested the resolution rules. Of 266 winget ids written from a model’s recall, 15 did not exist: 3 had moved to another publisher and 12 were dropped. One npm package no longer shipped a command it was assumed to provide. Validation against the index caught every one.

## Platform fit: architecture and OS version

ToolInstall checks platform fit twice: before install against what the recipe declares, and after install against the binary that actually landed. The second check is the one that counts, and its result is what the catalog records.

Detecting the machine:

- Architecture is the OS architecture, never the process architecture. An x64 `pwsh` runs emulated on ARM64 Windows.
- On Windows, `IsWow64Process2` supplies the native machine type and confirms `RuntimeInformation.OSArchitecture`.
- OS version is the Windows build number, the macOS product version, or on Linux the distro id and version from `/etc/os-release` plus the libc family and version.

Choosing an architecture uses a fixed preference order, and any fallback is shown in the consent prompt.

| Machine | Order tried |
| --- | --- |
| Windows ARM64 | arm64, then x64 under emulation, then x86 |
| Windows x64 | x64, then x86 |
| macOS arm64 | arm64, then x64 only if Rosetta is installed |
| macOS x64, Linux | exact match only |

Verifying after install:

- ToolInstall resolves launchers to their target first: winget links, Scoop shims, and the `.cmd` wrappers npm writes.
- It reads the machine field from the binary header: PE `Machine`, ELF `e_machine`, or Mach-O `cputype` including universal binaries.
- A script-based tool has no architecture of its own; the observation records `binArch: "script"` and the runtime it depends on.
- A mismatch with the plan fails the install step, even if the package manager reported success.

OS version is enforced in three places. The recipe’s `minOS` and libc constraint filter recipes before the plan. The package manager applies its own rules, such as the minimum OS version in a winget manifest. The recipe’s verify command then runs the tool once, which catches what declarations miss. A verify failure records a failed observation for that platform and offers to uninstall through the same package manager.

## Scope and elevation

Scope is `CurrentUser` or `AllUsers`, matching PSResourceGet, and the default is `CurrentUser`. The user can change it at the consent prompt, per call with `-Scope`, or in configuration.

Scope is a property of the recipe, not a switch ToolInstall can force. Each mechanism supports it differently.

| Mechanism | CurrentUser | AllUsers | Elevation for AllUsers |
| --- | --- | --- | --- |
| winget | `--scope user`, only if the manifest declares it | `--scope machine`, only if declared | Installer elevates itself or needs an elevated caller |
| Scoop | Default | `--global` | Administrator |
| Homebrew | Single shared prefix; no scope choice | Same prefix | None |
| apt, dnf, pacman | Not available | Only mode | `sudo` |
| npm `-g` | When the prefix is user-writable | When the prefix is system-wide | Depends on the prefix |
| uv tool, cargo, dotnet tool | Only mode | Not available | None |

Rules:

- Recipes that cannot satisfy the requested scope are filtered out during the fit step.
- If none remain, ToolInstall says so and offers the other scope. It never widens to `AllUsers` silently.
- A winget package that declares no scope is shown as “installer decides”, with an elevation warning.
- The session never elevates itself. An elevated step runs in a child process: `sudo` on Unix and on Windows where it is enabled, otherwise `Start-Process -Verb RunAs`.
- The elevated child runs only the package manager command shown in the plan.
- The scope actually used and the resulting install location go into the observation.

## Auto-consent

Auto-consent replaces the consent prompt with a 10-second veto window, and the same setting names the scope to install into. It is off by default.

```powershell
Set-TIConfig -AutoConsent CurrentUser   # per-user installs proceed after the window
Set-TIConfig -AutoConsent AllUsers      # system-wide installs proceed after the window
Set-TIConfig -AutoConsent Off           # always prompt
```

When a plan is ready, ToolInstall prints it with a countdown instead of a question:

```text
ToolInstall: git is not installed.
  Installing Git (winget Git.Git, AllUsers, arm64) in 10s.
  Press Enter to install now, any other key to review, Ctrl+C to cancel.
```

| What the user does | Result |
| --- | --- |
| Nothing for 10 seconds | The install proceeds exactly as if the user had answered Yes |
| Presses Enter | The install proceeds at once, recorded as explicit consent |
| Presses any other key | The countdown stops and the standard consent prompt appears, with every option, as though auto-consent were not set |
| Presses Ctrl+C | The fault is cancelled, the same as answering No |

Rules:

- A key other than Enter is discarded, never read as an answer, and the input buffer is flushed before the prompt appears. Type-ahead cannot approve an install.
- The buffer is also flushed when the countdown starts. Keys typed before the notice was visible are not a response to it.
- One window covers the whole plan, dependencies included. A dependency discovered during install gets its own window.
- The window needs a console that can report a keypress. If input is redirected, or the host cannot poll for keys, ToolInstall falls back to the standard prompt.
- Auto-consent is not unattended mode. It assumes a person is watching and can veto. Sessions with no person are governed by `Unattended` and its allowlist.
- If no recipe supports the auto-consent scope, ToolInstall shows the standard prompt. It does not switch scope on a timer.
- `AllUsers` auto-consent does not bypass the operating system. A UAC or `sudo` prompt still appears. In a session that is already elevated, nothing else stands between the timer and a system-wide install.
- When several recipes fit and no choice is remembered, ToolInstall prompts. A timer cannot pick a provider.
- `AutoConsentTrust` limits which recipes may proceed on the timer. The default, `Catalog`, covers shipped and learned recipes only. An LLM-proposed recipe always gets the standard prompt unless the user sets `Any`.
- The typo check and the `NeverFault` list run before the window. A name that fails either never reaches a countdown.
- Machine policy can forbid auto-consent or cap it at `CurrentUser`.
- The audit log records whether consent was explicit or automatic, and whether a countdown was interrupted.

## PATH and session refresh

The resumed command never depends on `PATH`, because the shim invokes the binary by absolute path. `PATH` still has to be fixed for the tool’s own child processes and for the next call. In the prototype, a tool installed outside `PATH` faulted again on every later use.

Locating the binary, in order:

1. The recipe’s `path.hints`, expanded for the scope used. `{arch}` in a hint becomes the machine's own architecture (`x64`, `arm64`), and npm hints are also tried under `npm prefix -g`.
2. The package manager’s own answer: the winget links directory, `scoop which`, `brew --prefix`, `npm prefix -g`, `uv tool dir --bin`.
3. On Windows, a before-and-after diff of the user and machine `Path` values in the registry.
4. A bounded search of the install root reported by the package manager.

Refreshing the session: every directory found is appended to `$env:PATH` for the current process immediately. An installer’s registry change does not reach a process that is already running.

Persisting: the recipe’s `path.persist` names who owns the permanent entry.

| Value | Meaning |
| --- | --- |
| `installer` | The installer adds its directory to `PATH`; ToolInstall only refreshes the session |
| `manager` | The package manager’s shared bin directory is already on `PATH` |
| `toolinstall` | Nothing adds it; ToolInstall appends the directory to the user `Path` through the registry API and broadcasts `WM_SETTINGCHANGE` |
| `none` | Session only; the user declined a permanent change |

ToolInstall does not use `setx`, which truncates long values. On Unix it does not edit shell rc files; persistence there is one line in `$PROFILE`, added only by `Enable-TI -Persist`.

Other terminals opened before the install still hold the old `PATH`. At import, ToolInstall adds any install directory recorded in the learned catalog that exists on disk and is missing from the session.

Some tools need more than `PATH`. A recipe can declare `env` (for example `JAVA_HOME`) and `sessionInit` (a command whose output must be evaluated, such as `fnm env`). Both are shown in the plan and recorded in the observation.

## Recursion and dependency planning

Recursion is planned before consent wherever it can be, so the user approves one complete plan instead of a chain of nested prompts. Install mechanisms are themselves catalog tools: `winget`, `npm`, `uv` and `dotnet` each have an entry, and a recipe names them in `requires`.

Declared dependencies. The planner resolves `requires` depth-first into an ordered list, skips anything already installed, detects cycles, and stops at depth 5. `tsc` on a clean Windows machine produces:

```text
tsc is not installed. Plan (CurrentUser, arm64):
  1. Node.js LTS   winget   OpenJS.NodeJS.LTS   provides node, npm, npx
  2. TypeScript    npm -g   typescript          provides tsc
Proceed?  [Y] Yes  [N] No  [V] Never for tsc  [S] Change scope  [D] Details
```

The engine does not rely on the handler re-firing for its own install commands. Those lookups have origin `Internal` and are filtered by default. Before running `npm install -g typescript`, the engine resolves `npm` through the same resolver chain explicitly.

Undeclared dependencies. An installer can shell out to a tool the recipe did not list. ToolInstall cannot trap a miss inside a native process, so it detects the failure from the exit code and a not-found pattern in stderr. It proposes the missing tool as a nested fault with its own consent, retries the failed step once, and adds the dependency to the recipe’s `requires` in the learned catalog.

Loop protection. Each runspace keeps a stack of in-flight command names. A fault for a name already on the stack fails at once. This covers the case where an install reports success but the command still cannot be found.

Bootstrap roots. The chain ends at a package manager that is already present or has a pinned bootstrap recipe. winget ships with Windows 11. Scoop and Homebrew install from scripts, so their recipes are `url` recipes in the shipped catalog with a pinned hash.

## Security and trust model

ToolInstall turns a typed word into code execution, possibly elevated, so the catalog is a supply-chain artifact and the LLM is an untrusted advisor. The design holds one line: only a reviewed catalog entry or a package index can name what gets installed.

| Threat | Control |
| --- | --- |
| The LLM invents a package or names a squatted one | Every candidate must exist in the named index; the prompt shows publisher and source and labels the recipe LLM-proposed |
| A typo becomes an install (`gti`, `pythno`) | Edit-distance check against existing commands; unknown names need an explicit “search” answer first; nothing installs without consent |
| A poisoned shipped catalog | Pull-request review, CI install tests, signed module; `url` recipes require a pinned SHA-256 |
| A poisoned learned catalog | User-writable only; holds only what that user approved; never loaded from a shared or world-writable path |
| Arguments leak to an LLM provider | Only the command name and platform facts are sent |
| Index text steers the LLM | Package descriptions are passed as data; output is schema-validated; nothing from the LLM is executed |
| Elevation is abused | The elevated child runs only the package manager command shown under Details |
| Installs fire in automation | Disabled when the host is non-interactive, input is redirected, or `-NonInteractive` is set, unless policy allows it |
| The catalog cannot name the installed version in advance | Recipes install the manager’s current version; the observation records what landed |

Enterprise policy is a machine-level file, writable only by administrators, that overrides user configuration. It can restrict mechanisms and sources, deny commands, require catalog-only mode with no index search and no LLM, and allow unattended installs from an allowlist.

Every fault writes one JSON line to an audit log: the command name, plan, decision, commands run, exit codes and result. `Get-TIHistory` reads it.

## Command surface and configuration

Importing the module does not hook command lookup; `Enable-TI` does, normally from the profile. A module that auto-loads should not change what a missing command means.

| Command | Purpose |
| --- | --- |
| `Enable-TI`, `Disable-TI` | Register or remove the handler, chaining any previous one; `-Persist` adds the profile line |
| `Invoke-TI -Name <cmd> [-Scope]` | Run the full fault path for a command without typing it; the shim calls this |
| `Resolve-TI -Name <cmd>` | Return the plan object and install nothing; the dry run |
| `Get-TIRecipe`, `Find-TIRecipe` | Read catalog entries by command, tool id or text |
| `Test-TIRecipe` | Install, verify and uninstall a recipe on this machine; CI uses it |
| `Export-TIRecipe` | Emit a learned entry as a sanitized fragment for a pull request |
| `Update-TICatalog` | Fetch the newest shipped catalog over HTTPS. A catalog whose `schema` is not the one the module reads is refused |
| `Get-TIUpdate` | List tools with a newer version, as reported by winget, npm, uv and .NET |
| `Update-Tool` | Update after one consent, verify, and re-query the package manager. `-Hold` and `-Unhold` keep a version |
| `Get-TIHistory` | Read the audit log |
| `Get-TIConfig`, `Set-TIConfig` | Read and write user configuration |
| `Register-TIResolver` | Add or replace a resolver, including the LLM adapter |

State-changing commands support `-WhatIf` and `-Confirm`. `Resolve-TI` returns objects, so a plan can be inspected, filtered or approved by another tool.

| Setting | Default | Controls |
| --- | --- | --- |
| `Scope` | `CurrentUser` | Scope requested when none is given and auto-consent is off |
| `AutoConsent` | `Off` | `Off`, `CurrentUser` or `AllUsers`; turns on the veto window and sets the scope it installs into |
| `AutoConsentDelaySeconds` | `10` | Length of the veto window; 0 is rejected |
| `AutoConsentTrust` | `Catalog` | Recipes allowed to proceed on the timer: `Catalog`, `Index` or `Any` |
| `FaultOrigin` | `Script` | `Script` faults on typed commands and in scripts and functions run from the prompt, not in modules, the prompt function, tab completion, event actions, a loading profile or `pwsh -File`; `Runspace` on typed commands only; `Any` everywhere |
| `Mechanisms` | Per OS, for example `winget, scoop, npm, uv, dotnet-tool` | Allowed mechanisms and their preference order |
| `Resolvers` | `Shipped, Learned, Index, Llm` | Resolver chain; removing `Llm` or `Index` narrows it |
| `LlmArguments` | `false` | Whether arguments may be sent to the LLM resolver |
| `Unattended` | `false` | Whether faults may install with no person present, from an allowlist |
| `MaxDepth` | `5` | Dependency recursion limit |
| `NeverFault` | Empty | Command names that never fault; the “Never” answer appends here |

## Risks, open questions, milestones

The largest risk is not technical: the catalog only gets better if learned recipes flow back through review. Without that loop, every user outside the seed set depends on the LLM path, which is the least trustworthy one.

Risks:

- **Handler slot contention.** Another module can overwrite `CommandNotFoundAction` after ToolInstall chains it. ToolInstall can detect this at the next prompt and warn, but cannot prevent it.
- **Lost TTY with piped input.** A faulted tool that receives pipeline input and is last in the pipeline sees a non-terminal stdout on its first run.
- **winget scope.** Many manifests declare no scope, and some installers ignore the request. The observation records the truth, but the first install can land in the other scope.
- **Installers with side effects.** GUI installers, reboots, and services that need a new logon session break the resume step. Recipes need a `resume: false` flag for these.
- **Constrained environments.** Behavior under Constrained Language Mode, AppLocker and WDAC is untested; the shim is a dynamic scriptblock.
- **Stale recipes.** Package ids get renamed and retired. CI must re-run `Test-TIRecipe` on a schedule, not only on pull requests.

Open questions:

- [ ] Is the shipped catalog released with the module, or as a separate signed data package on a faster cadence?
- [ ] Who reviews recipe pull requests, and what is the bar for a `url` recipe?
- [ ] Should `FaultOrigin = Any` exist at all, given that scripts probing for tools would trigger prompts?
- [ ] Does Windows PowerShell 5.1 matter? The handler exists there; the test matrix doubles.
- [ ] Should a `Verb-Noun` miss route to PSResourceGet in v1 instead of being ignored?
- [ ] Is the module name free on the PowerShell Gallery? A web search found no existing ToolInstall module; confirm with `Find-PSResource` before publishing.

Milestones:

1. **M0, spike.** Repeat the handler and shim experiments on Windows 11 x64 and ARM64, including Constrained Language Mode.
2. **M1, Windows catalog-only.** Handler, shim, shipped and learned catalogs, winget mechanism, `CurrentUser`, session `PATH` refresh, audit log, 200-tool seed.
3. **M2, recursion and scope.** `requires` planning, `npm`, `uv` and `dotnet-tool` mechanisms, `AllUsers` with elevation, persistent `PATH`, `Export-TIRecipe`.
4. **M3, discovery.** Index resolvers, the LLM resolver with index validation, typo handling, ambiguity chooser.
5. **M4, reach.** macOS and Linux mechanisms, enterprise policy, suggest-only feedback provider, recipe CI on a schedule.

## Sources

- [CommandDiscovery.cs](https://github.com/PowerShell/PowerShell/blob/master/src/System.Management.Automation/engine/CommandDiscovery.cs), PowerShell source: lookup order, `get-` retry, handler invocation and swallowed exceptions
- [GetCommandCommand.cs](https://github.com/PowerShell/PowerShell/blob/master/src/System.Management.Automation/engine/GetCommandCommand.cs), PowerShell source: `Get-Command` calling full lookup
- [IFeedbackProvider.cs](https://github.com/PowerShell/PowerShell/blob/master/src/System.Management.Automation/engine/Subsystem/FeedbackSubsystem/IFeedbackProvider.cs), PowerShell source: feedback triggers
- [Using experimental features in PowerShell](https://learn.microsoft.com/en-us/powershell/scripting/learn/experimental-features), Microsoft Learn
- [What are feedback providers?](https://devblogs.microsoft.com/powershell/what-are-feedback-providers/), PowerShell team blog
- [winget search command](https://learn.microsoft.com/en-us/windows/package-manager/winget/search), Microsoft Learn
- [WinGet Command Not Found](https://devblogs.microsoft.com/commandline/winget-commandnotfound/), Windows Command Line blog
- [aqua lazy install](https://aquaproj.github.io/docs/reference/lazy-install) and [pkgx shellcode](https://docs.pkgx.sh/appendix/deeper-dives/shellcode)
- [winget-pkgs](https://github.com/microsoft/winget-pkgs), the manifest repository used for the catalog example and the seed file
- Prototype runs on PowerShell 7.5.4, Linux x64, 2026-12-23: handler firing order, origins, shim argument and pipeline behavior, TTY behavior
