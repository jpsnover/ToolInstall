# Rules for this repository

## Writing error messages

These rules apply to every error, warning and `catch` in `ToolInstall/`, `Scripts/`, `Tests/Invoke-Tests.ps1` and the
workflows. `Scripts/Test-ErrorMessages.ps1` checks them. It runs in the test suite and in `Scripts/Build-Module.ps1`, so
code that breaks a rule fails the tests and cannot be built for release. Never weaken or bypass the check to get code
through: fix the message.

Try to recover first: retry temporary failures, use a fallback, or accept partial results. If you can't recover, report
an error with four parts:

1. Goal: what was being attempted.
2. Problem: what went wrong, with the actual values (path, ID, status code).
3. Location: the function and file where it happened.
4. Next steps: specific things to do, in order: a command to run, a setting to check, a file to look at. Never just "try
   again" or "contact support".

Example:

```text
  Goal:     Loading taxonomy
  Problem:  File not found: C:\data\accelerationist.json
  Location: Get-Tax (Public/Get-Tax.ps1)
  Next steps:
   1. Run Install-AITriadData to download the data
   2. Check that AI_TRIAD_DATA_ROOT points to the right folder
```

Rules:

- Never throw a bare message such as "something broke".
- Never swallow an error silently. No empty catch blocks.
- When you wrap a caught error, keep the original error and its stack trace.
- When the code takes a fallback, log a WARN that says which fallback was used and why, with the details that triggered it.
- When processing many items, catch errors per item, carry on, and report a summary of the failures at the end.
- Never put passwords, API keys or tokens in an error or a log.

### How to follow them here

Use the helpers in `ToolInstall/Private/Errors.ps1`. They fill in Location, lay out the text and remove secrets.

| Situation | Write |
| --- | --- |
| The command cannot go on | `throw (New-TIError -Goal ... -Problem ... -NextSteps ...)` |
| One item failed, others go on | `Write-Error -ErrorRecord (New-TIError ...)`, and a summary at the end |
| Wrapping a caught error | add `-ErrorRecord $_` |
| Something failed that the user must know, but the command goes on | `Write-TIProblem -Goal ... -Problem ... -NextSteps ...` |
| A fallback was used | `Write-TIFallback 'what went wrong' 'what is used instead' $_`; add `-Show` if the user should see it, or `-ShowOnce` if it can repeat by itself |
| A temporary failure is likely (network) | `Invoke-TIWithRetry 'what' { ... }` |

Fallbacks and problems go to `toolinstall.log` in the data folder. `throw` alone, to pass on an error, is fine.
Exit codes and output of package managers are data, not errors: put them in Problem.
