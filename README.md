# ToolFault

ToolFault is a PowerShell module that treats a missing command as a page fault. When you type a
command that isn't installed, ToolFault maps it to an install recipe, shows you one plan, asks for
consent, installs the tool (and anything the install needs), then runs your original command with
its arguments and pipeline intact.

```text
PS> tsc --version
tsc is not installed. Plan (CurrentUser, arm64):
  1. Node.js LTS   winget   OpenJS.NodeJS.LTS   provides node, npm, npx
  2. TypeScript    npm -g   typescript          provides tsc
Proceed?  [Y] Yes  [N] No  [V] Never for tsc  [S] Change scope  [D] Details
```

> **Status: preview.** The resolution, planning, consent and resume paths are covered by tests, but
> no catalog recipe has been install-tested on real hardware yet, so every recipe shows as
> *untested* in the consent prompt.

## Install

Requires PowerShell 7.4 or later, or Windows PowerShell 5.1 with .NET Framework 4.7.1 or later. Windows is
the first supported platform. Recipes that use winget need winget on the machine, and Windows Sandbox, for
example, lacks it. In an administrator session ToolFault adds winget as the first step of the plan, from Microsoft's
`Microsoft.WinGet.Client` module; otherwise it tells you how.

```powershell
Install-PSResource ToolFault
Enable-ToolFault            # hook command lookup for this session
Enable-ToolFault -Persist   # ...and add the line to your $PROFILE
```

In Windows PowerShell 5.1, install with `Install-Module ToolFault -Scope CurrentUser`. Scripts must be allowed
to run (`Set-ExecutionPolicy RemoteSigned -Scope CurrentUser`), `Enable-ToolFault -SuggestOnly` is not
available, and prompts need a console window, not the ISE.

Importing the module does not change anything; only `Enable-ToolFault` hooks command lookup.

## How it works

| Page fault | ToolFault |
| --- | --- |
| Trap | `$ExecutionContext.InvokeCommand.CommandNotFoundAction` returns a shim; no work happens in the handler |
| Handler | Resolver chain: shipped catalog, learned catalog, package indexes, then an optional LLM whose candidates must be confirmed by an index |
| Backing store | `Catalog/windows.json`: 291 tools, 390 commands (232 winget, 32 uv, 26 npm) |
| Mapping | Fit by OS, OS version, architecture and scope, then plan `requires` depth-first |
| Restart | The shim runs the installed binary by absolute path, streaming pipeline input when there is any |

Every verified install is recorded in your learned catalog (`%LOCALAPPDATA%\ToolFault\learned.json`),
and every fault writes one line to an audit log you can read with `Get-ToolFaultHistory`.

## Post-install setup

Many tools need more than a binary: git needs a commit identity, gh needs a sign-in, starship needs a
line in your profile, Docker needs its engine running. ToolFault handles these as setup steps declared
in `Catalog/windows.setup.json`, each with a cheap check, so a machine that is already set up is asked
nothing:

- Identity and config questions join the one consent prompt, pre-filled (`[E] Edit setup`, `[K] Skip setup`).
- Sign-in waits until a command fails for lack of it. ToolFault spots the error, runs the tool's own
  sign-in in your terminal, and offers to retry the command. It never sees or stores a token.
- Shell init goes into one ToolFault-managed block in your profile.
- Answers are remembered in a setup profile (`Export-ToolFaultSetupProfile`), so a second machine asks nothing.

### Notepad

Windows Sandbox has no Notepad, and Windows offers no way to add it there. When `notepad` is missing, ToolFault says so
and installs Notepad++ instead. It then adds an alias to your PowerShell profile so that `notepad` starts Notepad++.
Where Notepad exists, nothing is installed and no alias is made, and the alias steps aside if Notepad appears later.

## Reporting failures

When an install fails for a reason that looks like a ToolFault or catalog problem, ToolFault saves a report in
`%LOCALAPPDATA%\ToolFault\failures` and offers to file it as an issue. You see the full text first, and nothing
is sent unless you say yes. Issues are public and come from your own GitHub account: through `gh` when it is
signed in, otherwise through a pre-filled page in your browser. An open issue for the same failure is not filed twice.

A report holds the ToolFault and catalog versions, Windows build, architecture, PowerShell and package manager
versions, the install command, its exit code and output, and the end of winget's logs. It never holds the
arguments you typed. User and computer names, profile paths, email addresses and common token formats are
removed, but check the text: a log can hold things no filter knows about.

`Get-ToolFaultFailure` lists saved reports and `Submit-ToolFaultIssue` files one later. To stop the question, use
`Set-ToolFaultConfig -IssueReports Off`; machine policy `ForbidIssueReports` turns reporting off completely.

The catalog has its own `version` (`yyyy.M.d`, plus `.n` for more than one a day), because it can update without the
module. Raise it with every data change: clients use it to pick the newer file, and to retry recipes that failed
with an older one.

## Safety

- Nothing installs without consent. Running `Install-Tool` is that consent: it installs the catalog ids you
  name, and what they need, with no ToolFault prompt, in scripts too. Machine policy still applies. Auto-consent (`Set-ToolFaultConfig -AutoConsent CurrentUser`) is a
  10-second veto window (Enter installs at once, any other key opens the full prompt), not unattended mode, and it never applies to LLM-proposed recipes by default.
- Faults fire only for commands typed at the prompt, never inside scripts, unless you opt in.
- Names within edit distance 2 of an existing command are treated as typos and never installed.
- Only command names and platform facts are ever sent to an LLM resolver; arguments are not.
- Faults in non-interactive sessions never install unless machine policy allows it from an allowlist.

## Commands

| Command | Purpose |
| --- | --- |
| `Enable-ToolFault`, `Disable-ToolFault` | Register or remove the handler |
| `Invoke-ToolFault -Name <cmd>` | Run the full fault path without typing the command |
| `Install-Tool -Id <id>,<id>` | Install catalog tools by id (or by a command only one tool provides) without prompts |
| `Resolve-ToolFault -Name <cmd>` | Dry run: return the plan, install nothing |
| `Get-ToolFaultRecipe`, `Find-ToolFaultRecipe` | Read catalog entries |
| `Test-ToolFaultRecipe` | Install, verify and uninstall a recipe on this machine |
| `Export-ToolFaultRecipe` | Emit a learned entry as a sanitized fragment for a pull request |
| `Update-ToolFaultCatalog` | Fetch a newer shipped catalog |
| `Get-ToolFaultHistory` | Read the audit log |
| `Get-ToolFaultFailure`, `Submit-ToolFaultIssue` | List saved failure reports, and file one as a GitHub issue |
| `Get-ToolFaultConfig`, `Set-ToolFaultConfig` | Read and write configuration |
| `Register-ToolFaultResolver` | Add a resolver, including the OpenAI, Anthropic and Ollama LLM adapters |
| `Get-ToolFaultSetup`, `Invoke-ToolFaultSetup` | See and run post-install setup (identity, sign-in, shell init, services) |
| `Get-`, `Set-`, `Export-`, `Import-ToolFaultSetupProfile` | Remembered non-secret setup answers, portable to a new machine |

## Repository layout

- `ToolFault/`: the module (this folder is what gets published)
- `ToolFault/CATALOG.md`: human-readable catalog, generated by `Scripts/Build-CatalogDoc.ps1`
- `Data/`: the source data file for the Windows seed catalog
- `spec/`: the design spec
- `Tests/`: Pester suite; run `Tests/Invoke-Tests.ps1` in both `pwsh` and `powershell` (needs Pester 5)
- `Scripts/Build-Module.ps1`: builds the release copy in `out/ToolFault`, with every script inlined into one `.psm1` for faster import. Publish from there:
  `Publish-PSResource -Path .\out\ToolFault -Repository PSGallery -ApiKey ...`
