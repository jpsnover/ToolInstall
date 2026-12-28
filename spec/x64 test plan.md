# What to do when we have an x64 PC

Written 2026-12-28, for ToolInstall 0.3.4 and catalog data version 2026.12.28.2.

ToolInstall has been built and tested on one ARM64 PC. Most users probably have x64 (Intel or AMD) PCs. On
x64, we have tested full installs of only a few small tools, on GitHub's hosted machines. "x86 PC" here means a 64-bit Intel or AMD PC: Windows 11 has no
32-bit edition.

The work is in priority order. If there is only an hour, do parts 1 to 3.

## Before starting

- Use Windows 11 24H2 (build 26100) or later. MXC needs it.
- Turn on Windows Sandbox. It runs the same architecture as the PC, so an x64 Sandbox needs an x64 PC.
- Test in Sandbox, or in a Hyper-V virtual machine with a checkpoint to go back to. Real installs change PATH,
  the PowerShell profile and the list of installed programs.
- A Sandbox loses everything when it closes. Copy out `%LOCALAPPDATA%\ToolInstall` first: it holds the
  learned catalog and the audit log.

## 1. Run the automated tests

- [x] Run `Tests/ToolInstall.Tests.ps1` with Pester 5 in PowerShell 7 and in Windows PowerShell 5.1. GitHub now does
  this on x64 and ARM64 for every push. The first run found two tests that assumed ARM64; they are fixed.

A few tests are skipped on GitHub's machines, mostly because the session there has administrator rights. Run the suite once in a
normal window on the PC to cover them.

## 2. Test a bare machine

Start a new Sandbox for each line. These are the cases users have hit, and we have not confirmed any of the fixes there.

- [ ] **Install from the gallery in 5.1:** `Install-Module ToolInstall -Scope CurrentUser`. This has never been
  tested, because the ARM64 PC has no NuGet provider.
- [ ] **Add winget:** in an administrator window, run `Install-Tool wt`. winget should be added without a
  question, then Windows Terminal installed.
- [ ] **No administrator rights:** do the same in a normal window. It should print the instructions, one step per line.
- [ ] **Notepad:** type `notepad`. It should offer Notepad++, say why, and add the alias. Open a new window and
  check that `notepad` still works.
- [ ] **PowerShell 7:** `Install-Tool pwsh`. The package is an MSIX, which is the installer type most likely to fail in Sandbox.
- [ ] **Chrome:** `Install-Tool chrome`, then type `chrome`.

## 3. Test tools where x64 takes a different path

Install each one, open a new window, and run the command there. The new window proves that PATH was saved.

| Tool | What to check |
|---|---|
| `mxc` | `wxc-exec --help` runs, and the folder added to PATH ends in `bin\x64`, not `bin\arm64` |
| `fab` | The install command has no `--python` option. That option is only for ARM64 |
| `agy`, `aspire`, `winapp`, `gemini-api` | winget is given `--architecture x64` |
| `gws` | It runs natively. On ARM64 it runs under emulation |
| `a365` | The .NET SDK is installed first if it is missing. This is the only `dotnet tool` entry |
| `gwscli` | The first run downloads the program from Google and then works |

- [ ] Go beyond `--help` with MXC. Run `wxc-exec --probe`, then run a real command in a container. No container
  has been run on any PC yet.
- [ ] Test an x64 PowerShell on the ARM64 PC as well. ToolInstall should still choose ARM64 tools.

## 4. Fix what ARM64 hid

- [ ] **`ngrok` cannot be installed on x64.** Our entry lists only ARM64, and winget has no x64 installer either
  (checked 2026-12-28). Find another official source.
- [ ] **AWS Amplify (`amplify`) is missing.** It refuses to run on ARM64, so it was left out. Test it on x64 and add it.
  ToolInstall also needs a way to say "not on ARM64": today, an entry marked x64 is still offered there, to run under emulation.
- [ ] **Kiro CLI (`kiro-cli`) is missing.** AWS offers it only as an x64 MSI at a "latest" address. The module accepts direct
  downloads only with a fixed SHA-256, and cannot run an MSI. Check for a winget package first. If there is none, decide
  whether MSI support is worth adding.
- [ ] **Entries that are x86 only:** `choco`, `dvc`, `gcloud`, `intunewinapputil`, `make`, `nmap`, `nvm`,
  `smartmontools`, `winscp` and `yarn`. Check that each installs, and whether an x64 build now exists.

## 5. Test the whole catalog

Of the 310 tools, 89 have an x64 build but no ARM64 build. Start with those:

```powershell
Import-Module ToolInstall
$catalog = Get-Content .\ToolInstall\Catalog\windows.json -Raw | ConvertFrom-Json
$ids = ($catalog.tools | Where-Object { $_.recipes.arch -contains 'x64' -and $_.recipes.arch -notcontains 'arm64' }).id
$ids | ForEach-Object { Test-TIRecipe -Id $_ -Confirm:$false } |
    Select-Object ToolId, Package, PlannedArch, BinArch, Passed, UninstallSucceeded, @{ n = 'Errors'; e = { $_.Errors -join '; ' } } |
    Export-Csv .\x64-results.csv -NoTypeInformation
```

`Test-TIRecipe` installs a tool, checks it, and **uninstalls it**. Run it only in a virtual machine, or it could remove tools
the PC's owner uses. Some installers ask for administrator rights, so use an administrator window. It does not install
prerequisites, so run `Install-Tool node, uv, dotnet` first.

- [ ] Run the 89 tools above, then the rest.
- [ ] Look hard at the 119 entries that only check that a file exists. Give them a real version check where one works.
- [ ] Fix or remove entries that fail.
- [ ] Decide how to put successful results into the catalog's `observations`, which are empty for every tool.
  A catalog test currently requires them to be empty, so it has to change too.

## 6. Test failure reports

- [ ] Make an install fail on purpose, then run `Get-TIFailure` and `Submit-TIIssue`. The report should show x64, the
  data version, the exact command and the error, with no user name in it.
- [ ] File one real issue and close it. This has never been done for real.

## What we can do without the PC

GitHub's hosted runners include x64 Windows (`windows-latest`) and Windows 11 on ARM64 (`windows-11-arm`), and standard
runners are free for public repositories.

- [x] Run the tests on both, in both editions of PowerShell, on every push (`.github/workflows/tests.yml`). This covers part 1.
- [x] Run `Test-TIRecipe` over the catalog every Monday (`.github/workflows/catalog.yml`). This covers most of part 5 and
  catches packages that are renamed or withdrawn.
- [ ] Go through the first full catalog run, and fix or remove what failed. So far only `clasp`, `gws`, `cfn-lint`, `mxc`, `a365`
  and `jq` have been tried; one of the six was already on the machine and was skipped.

Runners do not replace the PC. The x64 ones run Windows Server, not Windows 11, and come with many tools already
installed, so parts 2 and 3 still need an x64 PC with Sandbox.

## Not specific to x64, but easy to test at the same time

- [ ] **Git's `notepad` script:** if Git's `usr\bin` folder is on PATH, ToolInstall takes the script there for the real
  Notepad and does not offer Notepad++. Only real programs should count.
