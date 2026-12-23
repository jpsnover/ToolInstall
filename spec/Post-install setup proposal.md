# Proposal: post-install setup

Status: implemented (see "Implementation notes" at the end) · extends *ToolFault design spec*, sections "Fault lifecycle", "PATH and session refresh", "Auto-consent" and "Security and trust model".

## The problem

ToolFault ends a fault when the binary runs. For many tools that is not the end of the user's work. Publishing this repo hit two cases in a row: `git commit` needed `user.name` and `user.email`, and `gh repo create` needed `gh auth login`. Each one stopped the work, needed the user to find and run a command, and in the email's case carried a privacy decision the user had no prompt for.

The seed catalog shows how common this is. Of 200 tools:

| Kind of setup | Tools | Examples |
| --- | --- | --- |
| Sign-in | 23 | gh, glab, az, azd, aws, gcloud, kubectl, helm, terraform, pulumi, vault, 1password-cli, bitwarden-cli, huggingface-cli, claude-code, codex, gemini-cli, copilot-cli, docker, ngrok, tailscale, cloudflared |
| Identity or config | 7 | git, jj, gpg, openssh, node (npm), python (pip), miniconda |
| Shell init | 8 | fnm, nvm, mise, starship, oh-my-posh, zoxide, fzf, miniconda |
| Service or daemon | 8 | docker-desktop, podman, wsl, ollama, minikube, kind, tailscale |
| First-run download | 3 | rustup, ollama, nvm |
| Restart required (`resume: false`) | 5 | cuda, docker-desktop, lmstudio, vs-buildtools, wsl |

The spec has `env` and `sessionInit` for some of this, but no catalog entry uses them, and nothing covers sign-in, identity, services or first-run downloads.

## The idea: setup is a second kind of fault

A missing binary is a page fault. A binary that is present but not ready is a **setup fault**: same trap-handle-resume shape, different handler. Setup steps are declared in the recipe, each with a cheap **check**, so ToolFault only asks for what is actually missing, and it asks at the moment the user needs it, not at install time.

Six rules keep the friction down:

1. **Check before asking.** Every setup step has a `check`. If `git config --global user.email` already prints a value, or `gh auth status` already exits 0, the step is skipped silently. Most faults on a configured machine ask nothing.
2. **Ask once, inside the existing prompt.** Questions that have an answer (name, email, default region) join the single consent prompt, pre-filled. The user approves install and setup together, which keeps the spec's "one plan, one consent prompt" goal.
3. **Pre-fill from what the machine already knows.** An answer the user saved in their setup profile is used as is. Otherwise the first suggestion comes from what the machine knows: the OS account display name for `git.userName`, and for emails another tool's config (after `gh` signs in, its API supplies the GitHub noreply address). A suggestion is shown, never applied silently.
4. **Sign in lazily, and through what already exists.** Sign-in runs only when the command needs it (see "When steps run"). Order of preference: already signed in, then an OS or broker sign-in that needs no typing (Windows WAM for `az`/`azd`, an existing Git Credential Manager login), then a browser or device-code flow run in the foreground with the terminal attached. ToolFault never sees or stores a secret.
5. **Remember answers, not secrets.** Non-secret answers go into a setup profile in user config, so a second machine asks nothing. Tokens stay in each tool's own credential store.
6. **Never block on setup.** Every setup prompt offers *Skip for now*. A skipped step is recorded as pending, `Get-ToolFaultSetup` lists it, and it is offered again only when the tool next fails for that reason.

## Recipe schema addition

A tool gets an optional `setup` array. Each step:

| Field | Meaning |
| --- | --- |
| `id` | Stable name, for example `git.identity`, `gh.auth` |
| `kind` | `identity`, `auth`, `shellInit`, `service`, `firstRun`, `config` |
| `check` | Command plus expected exit code or output; success means the step is already done |
| `run` | The command that does the step; may reference `inputs` as `{name}` |
| `inputs` | Values the step needs: `name`, `prompt`, `suggest` (ordered pre-fill sources, used when the setup profile has no saved answer), `public` (true when the value becomes visible to others) |
| `when` | `install` (part of the plan), `beforeResume` (run before the first resume), or `onFailure` (only when the tool fails with a matching pattern) |
| `failurePatterns` | stderr patterns that mean this step is missing, for `onFailure` |
| `interactive` | `true` when a person must take part (browser sign-in); such steps never run on the auto-consent timer or unattended |
| `scope` | `user` or `machine`; follows the spec's scope rules and elevation model |

Git, with identity asked once as part of the plan:

```json
"setup": [{
  "id": "git.identity", "kind": "identity", "when": "install",
  "check": { "command": "git", "args": ["config", "--global", "user.email"], "expect": "nonEmpty" },
  "inputs": [
    { "name": "userName",  "prompt": "Commit author name", "suggest": ["os:displayName"] },
    { "name": "userEmail", "prompt": "Commit email", "public": true,
      "suggest": ["tool:gh:noreplyEmail"] }
  ],
  "run": [
    { "command": "git", "args": ["config", "--global", "user.name",  "{userName}"] },
    { "command": "git", "args": ["config", "--global", "user.email", "{userEmail}"] }
  ]
}]
```

GitHub CLI, with sign-in deferred until a command needs it:

```json
"setup": [{
  "id": "gh.auth", "kind": "auth", "when": "onFailure", "interactive": true,
  "check": { "command": "gh", "args": ["auth", "status"], "expect": "exit0" },
  "failurePatterns": ["You are not logged into any GitHub hosts", "gh auth login"],
  "run": [{ "command": "gh", "args": ["auth", "login", "--web", "--git-protocol", "https"] },
          { "command": "gh", "args": ["auth", "setup-git"] }]
}]
```

## What the user sees

Install plus identity, one prompt:

```text
git is not installed. Plan (CurrentUser, arm64):
  1. Git   winget   Git.Git   provides git
     then: set commit identity
           name   Jeffrey Snover                        (from your Windows account)
           email  12345+jpsnover@users.noreply.github.com (GitHub noreply; your real address would be public in commits)
Proceed?  [Y] Yes  [N] No  [E] Edit setup  [K] Skip setup  [V] Never for git  [S] Change scope  [D] Details
```

A sign-in fault, when the command needs it:

```text
PS> gh repo create jpsnover/Toolfault --private --source . --push
ToolFault: gh needs you to sign in to GitHub first.
  Run: gh auth login --web   (opens your browser; ToolFault does not see the token)
Sign in now and retry the command?  [Y] Yes  [N] No  [L] Later
```

## When steps run

- **`install`**: part of the plan and the consent prompt. Used for identity and config that has a good default and is cheap to check.
- **`beforeResume`**: run after install, before the first resume, for steps the faulting command cannot work without. Examples: shell init for `fnm` and `starship`, starting the Docker service and waiting for `docker info` to pass. A readiness wait with a timeout and progress turns some of today's `resume: false` recipes into recipes that resume.
- **`onFailure`**: sign-in. The trap is the tool's own failure. The shim captures stderr while it resumes the tool, matches the recipe's `failurePatterns`, runs the matching step, and retries. This catches an expired or missing sign-in on the first run, including cases a pre-check would pass: the wrong host, tenant or token permission.

### Capturing stderr during resume

Decision: capture it, under these rules, so the cost to terminal behaviour stays small.

- **Only where declared.** Capture applies only to tools whose recipe has `failurePatterns`. Every other tool resumes exactly as the spec describes today.
- **Tee, don't swallow.** stderr is copied to the terminal as it arrives, so the user sees errors and stderr prompts live. A bounded in-memory buffer (the last 64 KB) keeps a copy for matching. stdout and stdin stay attached to the terminal, so interactive tools keep their terminal.
- **Never persisted.** The buffer is matched and discarded. It is never written to the audit log, the learned catalog, an observation, or an LLM request, because tools sometimes echo tokens in error text. The audit log records only which step id matched.
- **Ask before retrying.** After the fix, ToolFault retries the original command once, but asks first unless the recipe marks the command `retrySafe`. A half-finished `gh repo create` is not safe to repeat silently.
- **Recipe opt-out.** A tool known to change behaviour when stderr is not a terminal (colour, progress bars, prompts) sets `captureStderr: false`. It falls back to a `check` before the first resume.
- **Later runs.** Once the tool is on PATH, the shim is no longer in the call path. On later runs, the suggest-only feedback provider (already in the spec) matches `failurePatterns` after the command fails and suggests `Invoke-ToolFaultSetup gh`. It cannot retry, but it saves the search. Keeping ToolFault in the call path for every run would need a proxy function per tool, and is out of scope.
- **Later milestone.** Capturing through a pseudo-terminal (ConPTY) would keep stderr a real terminal too. It is heavier and can replace the tee later without changing recipes.

Recipe fields added: `captureStderr` (default `true` when `failurePatterns` is present) and `retrySafe` (default `false`).

## Shell init and environment

`sessionInit` and `env` apply to the current session at once, as the spec says today. Persisting them goes into one ToolFault-managed block in `$PROFILE`, shown in the plan and added only with consent:

```powershell
# >>> ToolFault managed: do not edit inside this block >>>
fnm env --use-on-cd --shell powershell | Out-String | Invoke-Expression
Invoke-Expression (&starship init powershell)
# <<< ToolFault managed <<<
```

`Disable-ToolFault -Persist` removes the block. The catalog entries for fnm, nvm, mise, starship, oh-my-posh, zoxide, fzf and miniconda should get their `sessionInit` lines as part of this work.

## Setup profile

```powershell
Set-ToolFaultSetupProfile -Value @{ 'identity.name' = 'Jeffrey Snover'; 'identity.email' = '12345+jpsnover@users.noreply.github.com' }
Export-ToolFaultSetupProfile -Path .\setup.json    # carry to a new machine; holds no secrets
Get-ToolFaultSetup                                 # done, pending and skipped steps per tool
Invoke-ToolFaultSetup -Name gh                     # run a tool's pending steps now
```

The profile lives next to `config.json`, is user-writable only, and is never sent to an LLM resolver.

## Elevated setup steps

Machine-scope steps (turning on Windows features, starting a machine service, an `AllUsers` install) follow the spec's elevation model: this session never elevates itself, and an elevated child runs only the exact command shown under Details.

**Detecting the need.** In order: the recipe declares it (`elevation`, copied from the winget manifest's `ElevationRequirement`); the kind of step implies it (optional features, `HKLM`, `Program Files`, machine services); a probe without elevation where one exists (open the service with start rights, `wsl --status`, a write test); and, last, an access-denied result. The session's own state comes from its token. A standard user, who cannot answer a UAC prompt, should be told up front that an administrator is needed. This uses the token elevation type and is not built yet.

**Spawning the child.** Implemented in `Mechanisms.ps1`:

- Windows `sudo` is used only in inline mode, the one mode whose output comes back.
- Otherwise ToolFault starts a hidden, elevated `pwsh -NoProfile -NonInteractive -EncodedCommand` through UAC. The child runs the one command and returns its exit code, stdout and stderr over a named pipe, restricted to the current user. Nothing is read from disk, so failure-pattern and undeclared-dependency detection work for elevated steps too.
- The target is resolved to its real path first. App aliases such as `winget.exe`, which sit in a user-writable folder, are resolved to the binary inside their package. ToolFault refuses to elevate anything outside the folders only administrators can modify. The PowerShell host must pass the same check, or ToolFault falls back to elevating the command itself and gets the exit code only.
- A declined UAC prompt ends the fault as a cancel. It is recorded in the audit log and never as a failed observation, so the recipe is still offered next time.
- Afterwards the non-elevated session refreshes PATH. Changes that need a new sign-in, such as `docker-users` group membership, are `resume: false`.

**Auto-consent.** The UAC prompt is itself a consent gate, so a timer that leads up to UAC is not "installing on a timer". What may run on the timer depends on the step and on whether a UAC prompt is still coming:

| Step | Session not elevated (UAC will ask) | Session already elevated (nothing will ask) |
| --- | --- | --- |
| Start an installed service, wait until ready | Timer allowed | Explicit prompt only |
| Machine-scope install (`AllUsers`) | Timer allowed, as the spec already says | Explicit prompt only |
| Turn on a Windows feature (WSL, Hyper-V) | Explicit prompt only | Explicit prompt only |
| Anything that requires a reboot | Explicit prompt only | Explicit prompt only |
| User is a standard user | Never: they cannot answer UAC | Not applicable |

## Security and privacy rules

- Inputs marked `public` show what becomes visible and offer the privacy-preserving alternative first (the noreply email).
- Secrets never pass through ToolFault: no token prompts, no reading credential stores, and no piping tokens between tools. Sign-in always happens inside the tool's own flow, in the foreground.
- `setup` steps come only from the shipped or learned catalog, follow the same review bar as recipes, and are never proposed by the LLM resolver.
- The audit log records step id, decision and result. It never records input values or captured stderr.
- `Export-ToolFaultRecipe` keeps `setup` declarations and drops profile answers.
- Interactive steps never run on the auto-consent timer and never run unattended. Non-interactive steps with saved answers may, within the same `AutoConsentTrust` rules.
- Each setup step result is recorded in the observation: `setup: [{ id, result: ok | skipped | failed }]`.

## Command surface additions

| Command | Purpose |
| --- | --- |
| `Get-ToolFaultSetup [-Name]` | List setup steps per tool with done, pending or skipped status |
| `Invoke-ToolFaultSetup -Name <cmd> [-Step]` | Run pending setup steps now |
| `Get-` / `Set-` / `Export-` / `Import-ToolFaultSetupProfile` | Manage remembered non-secret answers |

| Setting | Default | Controls |
| --- | --- | --- |
| `Setup` | `Prompt` | `Prompt` or `Skip` (never run setup) |

## Milestone fit

- **M2**: schema, `check`/`run` for `identity`, `config` and `shellInit`, the managed `$PROFILE` block, and setup profile. Seed git, jj, the shell-init tools and npm.
- **M3**: `auth` steps with `beforeResume` checks, failure patterns in the feedback provider, and service readiness waits. Seed the 23 sign-in tools and the Docker and WSL family.

## Decisions

- **Capture stderr during resume:** yes, under the rules in "Capturing stderr during resume".
- **Default for `git.userName`:** the OS account display name is the first suggestion.
- **Machine-scope setup under auto-consent:** the table in "Elevated setup steps".

## Open questions

- Does the 64 KB stderr buffer cover the tools that print long progress output to stderr before their error, such as `docker pull` and `az` with `--debug`?

## Implementation notes

Built as proposed, with these specifics and differences:

- **Where declarations live.** Shipped setup steps are in `ToolFault/Catalog/windows.setup.json`, keyed by tool id and merged into the catalog at load. The seed catalog data file is unchanged. A learned-catalog entry may carry its own `setup` array. The seed covers 27 tools with 28 steps:
  - identity: git, jj
  - sign-in: gh, glab, az, azd, gcloud, aws, 1Password, Bitwarden, Pulumi, Tailscale, HCP Terraform, Vault, cloudflared, Codex, Hugging Face, Copilot CLI, Claude Code
  - shell init: fnm, starship, zoxide, oh-my-posh, mise
  - services: Docker engine, Ollama server

  Each sign-in command and failure message was checked against the tool's source or official docs. Six sign-in tools are deliberately not covered, and `notCovered` in the file records why: Gemini CLI, ngrok, kubectl, helm, and Docker registry sign-in (docker-cli, docker-desktop).
- **A matching message is not proof.** When an error matches a step's pattern but the step's check passes (the user is already signed in), ToolFault offers nothing. This stops a broad pattern like Vault's "permission denied" from prompting a needless sign-in.
- **Shared answers.** An input can name a `profileKey`. git and jj both use `identity.name` and `identity.email`, so one answer serves both.
- **Suggestion order for identity.** The current tool config value comes first (`git:user.name`), so an existing setting is kept. Then the OS display name (decision above). For email, the GitHub noreply address follows the current git value.
- **`check` may be a list.** Every check must pass. git identity checks both name and email.
- **`Setup = Profile` dropped.** Saved answers are already applied without asking, and shown in the consent prompt either way, so the mode would have behaved like `Prompt`. The setting takes `Prompt` or `Skip`.
- **Capture scope.** The shim captures stderr only when the command is a whole statement typed at the prompt (`CommandOrigin` Runspace). It is not used when the output is assigned, piped, redirected, used in a condition, or inside `$( )`. In those cases the shim resumes exactly as before. stdout and stdin stay on the terminal, so output is not part of the PowerShell pipeline on this path.
- **Shell init in the current session is best effort.** It runs in ToolFault's module scope. Environment variables and anything the init defines with `global:` take effect at once, which covers zoxide, Starship and Oh My Posh. Plain definitions wait for the next session, which loads the profile block. Doing better needs reflection that Constrained Language Mode forbids.

- **Hints on later runs use `PostCommandLookupAction`, not a feedback provider.** Tested on PowerShell 7.7: when a native command exits non-zero without writing an error record, the feedback subsystem raises neither its `Error` nor its `Success` trigger, so a provider never hears about the failure. Instead, `Enable-ToolFault` registers a `PostCommandLookupAction` that wraps only the commands of tools with `onFailure` steps, only when typed at the prompt.
  - The wrapper runs the real command exactly as PowerShell would: arguments, pipeline input, the terminal, `$LASTEXITCODE`, and output that is assigned or redirected.
  - It does nothing more unless the command exits non-zero. Then it runs that tool's cheap checks (`gh auth status`, a file test, the engine's ready check). If one fails, it prints one hint naming `Invoke-ToolFaultSetup`, at most once per tool every 5 minutes.
  - `Get-Command`, scripts and ToolFault's own calls are not wrapped; they have origin `Internal`.
  - The previous handler is chained and restored by `Disable-ToolFault`. `Set-ToolFaultConfig -SetupHints $false` turns hints off.
- **Standard users.** The platform info carries `ElevationType` (`Elevated`, `Limited`, `Standard`, `Unknown`), read from the token's elevation type. For a standard user, every plan step that needs elevation is tagged "needs an administrator", with a warning that names the tool and suggests `[S] Change scope`. Such a plan never proceeds on the auto-consent timer or unattended. Machine-scope setup steps say the same before they run. If the native check cannot run (for example under Constrained Language Mode), the type is `Unknown` and no warning is shown.

Not built yet:

- ConPTY capture.
