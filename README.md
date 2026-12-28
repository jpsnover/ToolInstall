# ToolInstall

[![Tests](https://github.com/jpsnover/ToolInstall/actions/workflows/tests.yml/badge.svg)](https://github.com/jpsnover/ToolInstall/actions/workflows/tests.yml)

ToolInstall is a PowerShell module that treats a missing command as a page fault. When you type a
command that isn't installed, ToolInstall maps it to an install recipe, shows you one plan, asks for
consent, installs the tool (and anything the install needs), then runs your original command with
its arguments and pipeline intact.

```text
PS> tsc --version
ToolInstall: tsc is not installed. Plan (CurrentUser, arm64):
  1. Node.js LTS   winget   OpenJS.NodeJS.LTS   provides node, npm, npx, corepack [elevates self; Shipped; untested]
  2. TypeScript   npm   typescript   provides tsc [Shipped; untested]
  Warning: Dependency 'Node.js LTS' is only available in AllUsers scope.
Proceed?  [Y] Yes  [N] No  [V] Never for tsc  [S] Change scope  [D] Details
```

You can also name the tools you want, and they install without a prompt:

```powershell
Install-Tool ripgrep, jq, gh
```

> **Status: preview.** The test suite runs on x64 and ARM64, in PowerShell 7 and Windows PowerShell 5.1, on every push.
> Only a small part of the catalog has been installed for real so far; a
> [weekly run](https://github.com/jpsnover/ToolInstall/actions/workflows/catalog.yml) is set up to install all but a few tools that
> are not practical to test that way. The consent prompt marks a recipe *untested* until it has worked on your machine.

## Install

Requires PowerShell 7.0 or later, or Windows PowerShell 5.1 with .NET Framework 4.7.1 or later. Windows is
the only supported platform for now, on x64 and ARM64.

In PowerShell 7 (before 7.4, use `Install-Module` instead):

```powershell
Install-PSResource ToolInstall
Enable-TI -Persist   # hook command lookup now, and in new sessions through your $PROFILE
```

In Windows PowerShell 5.1:

```powershell
Set-ExecutionPolicy RemoteSigned -Scope CurrentUser   # if scripts are not allowed to run yet
Install-Module ToolInstall -Scope CurrentUser
Enable-TI -Persist
```

Leave out `-Persist` to try it in one session. Importing the module does not change anything; only `Enable-TI` hooks
command lookup, and `Install-Tool` works without it. `Enable-TI -SuggestOnly` needs PowerShell 7.4 or later. In 5.1,
prompts need a console window, not the ISE.

To update, run `Update-PSResource ToolInstall` in PowerShell 7 or `Update-Module ToolInstall` in 5.1 and before 7.4, then open a new window.

### Keeping the catalog up to date

New tools are added to the catalog between module releases. When you type a command that your catalog lacks, ToolInstall
looks for a newer one here on GitHub, at most once a day. If that has the command, it offers to update and carries on with
the install. Nothing about your command is sent. `Update-TICatalog` gets the newest catalog at any time.

Each catalog has a format number (`schema`). If the format changes, older modules refuse the new catalog and ask you to
update the module. To stop the check, use `Set-TIConfig -CatalogUpdates Off`; machine policy `ForbidCatalogUpdates` blocks
updates completely.

### PCs without winget

Most recipes use winget, and some PCs lack it; Windows Sandbox is one. In an administrator session ToolInstall adds
winget as the first step of the plan, from Microsoft's `Microsoft.WinGet.Client` module; otherwise it tells you how.

### Coming from ToolFault

ToolInstall was called ToolFault until version 0.3.2. It is a separate package now, and it does not read ToolFault's
settings or learned catalog. Remove the old one first:

```powershell
Disable-ToolFault -Persist      # takes its line out of your profile
Uninstall-PSResource ToolFault  # Uninstall-Module ToolFault in 5.1
```

Command names now use `TI`: `Enable-ToolFault` is `Enable-TI`, for example. `Install-Tool` kept its name.

## Install tools by name

```powershell
Find-TIRecipe kube                              # search the catalog; kube* finds what starts with kube
Install-Tool ripgrep, jq, gh                    # install by id, with whatever they need
Install-Tool powershell -Scope AllUsers -WhatIf # see what would happen
```

[CATALOG.md](ToolInstall/CATALOG.md) lists every tool with its id and commands. A command name works in place of an id when only one tool
provides it. If one tool fails, the rest are still installed. Windows may still ask for elevation.

## Update your tools

```powershell
Get-TIUpdate               # which tools have a newer version
Update-Tool                # show the updates, ask once, install them
Update-Tool jq, gh         # only these, whoever installed them
Update-Tool -Hold node     # keep Node.js at its version; -Unhold ends that
```

Both cover the tools that ToolInstall installed. Add `-All` for every catalog tool on the PC. The updates come from the
package managers: winget, npm, uv and .NET. After each update ToolInstall runs the tool's check again, and it says so if
the version did not change. Major version changes are marked, because they are the most likely to break something.

Once a week, `Enable-TI` checks in the background and the next window shows one line if there are updates. Nothing is
updated without you. To stop the check, use `Set-TIConfig -UpdateNotices Off`, or machine policy `ForbidUpdateNotices`.

## How it works

| Page fault | ToolInstall |
| --- | --- |
| Trap | `$ExecutionContext.InvokeCommand.CommandNotFoundAction` returns a shim; no work happens in the handler |
| Handler | Resolver chain: shipped catalog, learned catalog, package indexes, then an optional LLM whose candidates must be confirmed by an index |
| Backing store | `Catalog/windows.json`: 310 tools, 416 commands (237 winget, 36 npm, 35 uv, 1 dotnet tool, and winget itself) |
| Mapping | Fit by OS, OS version, architecture and scope, then plan `requires` depth-first |
| Restart | The shim runs the installed binary by absolute path, streaming pipeline input when there is any |

Every verified install is recorded in your learned catalog (`%LOCALAPPDATA%\ToolInstall\learned.json`),
and every fault writes one line to an audit log you can read with `Get-TIHistory`.

## Post-install setup

Many tools need more than a binary: git needs a commit identity, gh needs a sign-in, starship needs a
line in your profile, Docker needs its engine running. ToolInstall handles these as setup steps declared
in `Catalog/windows.setup.json`, each with a cheap check, so a machine that is already set up is asked
nothing:

- Identity and config questions join the one consent prompt, pre-filled (`[E] Edit setup`, `[K] Skip setup`).
- Sign-in waits until a command fails for lack of it. ToolInstall spots the error, runs the tool's own
  sign-in in your terminal, and offers to retry the command. It never sees or stores a token.
- Shell init goes into one ToolInstall-managed block in your profile.
- Answers are remembered in a setup profile (`Export-TISetupProfile`), so a second machine asks nothing.

### Notepad

Windows Sandbox has no Notepad, and Windows offers no way to add it there. When `notepad` is missing, ToolInstall says so
and installs Notepad++ instead. It then adds an alias to your PowerShell profile so that `notepad` starts Notepad++.
Where Notepad exists, nothing is installed and no alias is made, and the alias steps aside if Notepad appears later.

## Reporting failures

When an install fails for a reason that looks like a ToolInstall or catalog problem, ToolInstall saves a report in
`%LOCALAPPDATA%\ToolInstall\failures` and offers to file it as an issue. You see the full text first, and nothing
is sent unless you say yes. Issues are public and come from your own GitHub account: through `gh` when it is
signed in, otherwise through a pre-filled page in your browser. An open issue for the same failure is not filed twice.

A report holds the ToolInstall and catalog versions, Windows build, architecture, PowerShell and package manager
versions, the install command, its exit code and output, and the end of winget's logs. It never holds the
arguments you typed. User and computer names, profile paths, email addresses and common token formats are
removed, but check the text: a log can hold things no filter knows about.

`Get-TIFailure` lists saved reports and `Submit-TIIssue` files one later. To stop the question, use
`Set-TIConfig -IssueReports Off`; machine policy `ForbidIssueReports` turns reporting off completely.

The catalog has its own `version` (`yyyy.M.d`, plus `.n` for more than one a day), because it can update without the
module. Raise it with every data change: clients use it to pick the newer file, and to retry recipes that failed
with an older one. **A catalog change reaches users as soon as it is on `main`.** If modules already in use could not read
it correctly, raise `schema` too, and publish a new module; a test fails if the catalog holds something they do not know.

Every error says what was being done, what went wrong, where, and what to do next. ToolInstall tries temporary
failures again by itself. When it uses a fallback, it writes that, with the reason, to `toolinstall.log` in its data
folder (`%LOCALAPPDATA%\ToolInstall`, or `TOOLINSTALL_DATA_DIR` if you set it). Secrets are removed from both.

PowerShell 7 puts an error that comes from a script on one line. To see it laid out, run `Get-Error`.

## Safety

- Nothing installs without consent. Running `Install-Tool` is that consent: it installs the catalog ids you
  name, and what they need, with no ToolInstall prompt, in scripts too. Machine policy still applies.
- Auto-consent (`Set-TIConfig -AutoConsent CurrentUser`) is a 10-second veto window, not unattended mode: Enter installs
  at once, and any other key opens the full prompt. By default it never applies to recipes an LLM proposed.
- Faults fire for commands that you type, and in scripts and functions that you run from the prompt. They do not fire in
  modules, the prompt function, tab completion, event actions or a loading profile, nor when PowerShell was started just
  to run a script (`pwsh -File`, scheduled tasks). `Set-TIConfig -FaultOrigin Runspace` limits them to what you type;
  `Any` allows them everywhere.
- If you say no in a script, the script goes on with its next line, as PowerShell does for any missing command. In a
  pipeline, or with `$ErrorActionPreference = 'Stop'`, it ends there.
- Names within edit distance 2 of an existing command are treated as typos and never installed.
- Only command names and platform facts are ever sent to an LLM resolver; arguments are not.
- Faults in non-interactive sessions never install unless machine policy allows it from an allowlist.

## Commands

Every command has full help with examples, for instance `Get-Help Find-TIRecipe -Full`.

| Command | Purpose |
| --- | --- |
| `Enable-TI`, `Disable-TI` | Register or remove the handler |
| `Invoke-TI -Name <cmd>` | Run the full fault path without typing the command |
| `Install-Tool -Id <id>,<id>` | Install catalog tools by id (or by a command only one tool provides) without prompts |
| `Resolve-TI -Name <cmd>` | Dry run: return the plan, install nothing |
| `Get-TIRecipe`, `Find-TIRecipe` | Read catalog entries |
| `Test-TIRecipe` | Install, verify and uninstall a recipe on this machine |
| `Export-TIRecipe` | Emit a learned entry as a sanitized fragment for a pull request |
| `Update-TICatalog` | Get the newest catalog from this project, without updating the module |
| `Get-TIUpdate` | List installed tools that have a newer version |
| `Update-Tool` | Update tools after asking once, or keep them at a version with `-Hold` |
| `Get-TIHistory` | Read the audit log |
| `Get-TIFailure`, `Submit-TIIssue` | List saved failure reports, and file one as a GitHub issue |
| `Get-TIConfig`, `Set-TIConfig` | Read and write configuration |
| `Register-TIResolver` | Add a resolver, including the OpenAI, Anthropic and Ollama LLM adapters |
| `Get-TISetup`, `Invoke-TISetup` | See and run post-install setup (identity, sign-in, shell init, services) |
| `Get-`, `Set-`, `Export-`, `Import-TISetupProfile` | Remembered non-secret setup answers, portable to a new machine |

## Repository layout

- `ToolInstall/`: the module (this folder is what gets published)
- `ToolInstall/CATALOG.md`: human-readable catalog, generated by `Scripts/Build-CatalogDoc.ps1`
- `Data/`: the source data file for the Windows seed catalog
- `spec/`: the design spec, and the [x64 test plan](<spec/x64 test plan.md>)
- `Tests/`: Pester suite; run `Tests/Invoke-Tests.ps1` in both `pwsh` and `powershell` (needs Pester 5)
- `Scripts/Test-Catalog.ps1`: installs, checks and uninstalls catalog tools for real; only for GitHub Actions or a throwaway machine
- `.github/workflows/`: `tests.yml` runs the suite on x64 and ARM64 for every push; `catalog.yml` installs the catalog every Monday, or the tools you name
- `CLAUDE.md`: the rules for error messages. `Scripts/Test-ErrorMessages.ps1` checks them in the tests and before every build
- `Scripts/Find-CatalogChange.ps1`: compares the catalog with winget, npm, PyPI and NuGet. `catalog-changes.yml` runs it every Thursday and opens a pull request; nothing reaches users until that is merged
- `Scripts/Build-Module.ps1`: builds the release copy in `out/ToolInstall`, with every script inlined into one `.psm1` for faster import. Publish from there:
  `Publish-PSResource -Path .\out\ToolInstall -Repository PSGallery -ApiKey ...`
