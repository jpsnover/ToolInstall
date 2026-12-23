# ToolFault Shipped Catalog (Windows)

Generated from `Catalog/windows.json` (schema 1, date 2026-12-23).

ToolFault seed catalog: 200 command-line tools for AI developers and IT pros on Windows 11.

## Summary

- **Tools**: 200
- **Unique commands**: 269
- **Native ARM64 packages**: 111

## Tools

| Tool | Commands | Category | Mechanism | Package | Architectures | Scopes | Path Hints |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1Password CLI (`1password-cli`) | `op` | security | winget | `AgileBits.1Password.CLI` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| 7-Zip (`7zip`) | `7z` | cli | winget | `7zip.7zip` | x64, arm64, x86, arm | AllUsers | `%ProgramFiles%\7-Zip` |
| act (`act`) | `act` | ci | winget | `nektos.act` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| age (`age`) | `age`, `age-keygen` | security | winget | `FiloSottile.age` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| AI Shell (`ai-shell`) | `aish` | ai | winget | `Microsoft.AIShell` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| aider (`aider`) | `aider` | ai | uv | `aider-chat` | any | CurrentUser | `%USERPROFILE%\.local\bin` |
| Argo CD CLI (`argocd`) | `argocd` | kubernetes | winget | `argoproj.argocd` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Autoruns (`autoruns`) | `autoruns`, `autorunsc` | sysadmin | winget | `Microsoft.Sysinternals.Autoruns` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| AWS CLI (`aws-cli`) | `aws` | cloud | winget | `Amazon.AWSCLI` | x64 | CurrentUser, AllUsers | *discovered* |
| AWS SAM CLI (`aws-sam`) | `sam` | cloud | winget | `Amazon.SAM-CLI` | x64 | AllUsers | *discovered* |
| AzCopy (`azcopy`) | `azcopy` | cloud | winget | `Microsoft.Azure.AZCopy.10` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Azure Developer CLI (`azd`) | `azd` | cloud | winget | `Microsoft.Azd` | x64 | *installer decides* | *discovered* |
| Azure CLI (`azure-cli`) | `az` | cloud | winget | `Microsoft.AzureCLI` | x64 | AllUsers | *discovered* |
| Azure Functions Core Tools (`azure-functions-core-tools`) | `func` | cloud | winget | `Microsoft.Azure.FunctionsCoreTools` | x64, arm64, x86 | AllUsers | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| bat (`bat`) | `bat` | cli | winget | `sharkdp.bat` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Bicep CLI (`bicep`) | `bicep` | cloud | winget | `Microsoft.Bicep` | x64, arm64 | AllUsers | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Bitwarden CLI (`bitwarden-cli`) | `bw` | security | winget | `Bitwarden.CLI` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Black (`black`) | `black` | python | uv | `black` | any | CurrentUser | `%USERPROFILE%\.local\bin` |
| bottom (`bottom`) | `btm` | cli | winget | `Clement.bottom` | x64, arm64 | AllUsers | *discovered* |
| btop4win (`btop`) | `btop` | cli | winget | `aristocratos.btop4win` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Bun (`bun`) | `bun`, `bunx` | runtime | winget | `Oven-sh.Bun` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Caddy (`caddy`) | `caddy` | api | winget | `CaddyServer.Caddy` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Chocolatey (`choco`) | `choco` | package-manager | winget | `Chocolatey.Chocolatey` | x86 | AllUsers | *discovered* |
| Claude Code (`claude-code`) | `claude` | ai | winget | `Anthropic.ClaudeCode` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| cloudflared (`cloudflared`) | `cloudflared` | network | winget | `Cloudflare.cloudflared` | x64, x86 | AllUsers | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| CMake (`cmake`) | `cmake`, `ctest`, `cpack` | build | winget | `Kitware.CMake` | x64, arm64, x86 | AllUsers | `%ProgramFiles%\CMake\bin` |
| OpenAI Codex CLI (`codex`) | `codex` | ai | winget | `OpenAI.Codex` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| GitHub Copilot CLI (`copilot-cli`) | `copilot` | ai | winget | `GitHub.Copilot` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| CrystalDiskInfo (`crystaldiskinfo`) | `DiskInfo64` | sysadmin | winget | `CrystalDewWorld.CrystalDiskInfo` | x64, arm64, x86 | AllUsers | *discovered* |
| NVIDIA CUDA Toolkit (`cuda`) | `nvcc` | ai | winget | `Nvidia.CUDA` | x64 | AllUsers | *discovered* |
| curl (`curl`) | `curl` | cli | winget | `cURL.cURL` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Cursor (`cursor`) | `cursor` | editor | winget | `Anysphere.Cursor` | x64, arm64 | CurrentUser, AllUsers | *discovered* |
| delta (`delta`) | `delta` | vcs | winget | `dandavison.delta` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Deno (`deno`) | `deno` | runtime | winget | `DenoLand.Deno` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| difftastic (`difftastic`) | `difft` | vcs | winget | `Wilfred.difftastic` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| dive (`dive`) | `dive` | containers | winget | `wagoodman.dive` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Docker CLI (`docker-cli`) | `docker` | containers | winget | `Docker.DockerCLI` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Docker Desktop (`docker-desktop`) | `docker`, `docker-compose` | containers | winget | `Docker.DockerDesktop` | x64, arm64 | AllUsers | *discovered* |
| .NET SDK 10 (`dotnet`) | `dotnet` | runtime | winget | `Microsoft.DotNet.SDK.10` | x64, arm64, x86 | AllUsers | `%ProgramFiles%\dotnet` |
| Microsoft DSC v3 (`dsc`) | `dsc` | sysadmin | winget | `Microsoft.DSC` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| DuckDB CLI (`duckdb`) | `duckdb` | data | winget | `DuckDB.cli` | x64, arm64 | CurrentUser | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| DVC (`dvc`) | `dvc` | ai | winget | `Iterative.DVC` | x86 | *installer decides* | *discovered* |
| Microsoft Edit (`edit`) | `edit` | editor | winget | `Microsoft.Edit` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| ESLint (`eslint`) | `eslint` | node | npm | `eslint` | any | CurrentUser | `%APPDATA%\npm` |
| Everything CLI (`everything-cli`) | `es` | sysadmin | winget | `voidtools.Everything.Cli` | x64, arm64, x86, arm | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| eza (`eza`) | `eza` | cli | winget | `eza-community.eza` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Fastfetch (`fastfetch`) | `fastfetch` | cli | winget | `Fastfetch-cli.Fastfetch` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| fd (`fd`) | `fd` | cli | winget | `sharkdp.fd` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| FFmpeg (`ffmpeg`) | `ffmpeg`, `ffprobe`, `ffplay` | media | winget | `Gyan.FFmpeg` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Flux CLI (`flux`) | `flux` | kubernetes | winget | `FluxCD.Flux` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Fast Node Manager (`fnm`) | `fnm` | runtime | winget | `Schniz.fnm` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Foundry Local (`foundry-local`) | `foundry` | ai | winget | `Microsoft.FoundryLocal` | x64, arm64 | CurrentUser | *discovered* |
| fzf (`fzf`) | `fzf` | cli | winget | `junegunn.fzf` | x64, arm64 | AllUsers | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Google Cloud SDK (`gcloud`) | `gcloud`, `gsutil`, `bq` | cloud | winget | `Google.CloudSDK` | x86 | AllUsers | *discovered* |
| Gemini CLI (`gemini-cli`) | `gemini` | ai | npm | `@google/gemini-cli` | any | CurrentUser | `%APPDATA%\npm` |
| GitHub CLI (`gh`) | `gh` | vcs | winget | `GitHub.cli` | x64, arm64, x86 | AllUsers | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Git (`git`) | `git` | vcs | winget | `Git.Git` | x64, arm64 | CurrentUser, AllUsers | `%ProgramFiles%\Git\cmd`<br>`%LOCALAPPDATA%\Programs\Git\cmd` |
| Git LFS (`git-lfs`) | `git-lfs` | vcs | winget | `GitHub.GitLFS` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Gitleaks (`gitleaks`) | `gitleaks` | security | winget | `Gitleaks.Gitleaks` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| GitLab CLI (`glab`) | `glab` | vcs | winget | `GLab.GLab` | x64 | CurrentUser, AllUsers | *discovered* |
| Go (`go`) | `go`, `gofmt` | runtime | winget | `GoLang.Go` | x64, arm64, x86 | AllUsers | `%ProgramFiles%\Go\bin` |
| golangci-lint (`golangci-lint`) | `golangci-lint` | build | winget | `GolangCI.golangci-lint` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Goose (`goose`) | `goose` | ai | winget | `AgenticAIFoundation.gooseCLI` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| GnuPG (`gpg`) | `gpg` | security | winget | `GnuPG.GnuPG` | x64 | *installer decides* | *discovered* |
| Graphviz (`graphviz`) | `dot` | docs | winget | `Graphviz.Graphviz` | x64, x86 | AllUsers | `%ProgramFiles%\Graphviz\bin` |
| gsudo (`gsudo`) | `gsudo` | shell | winget | `gerardog.gsudo` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Helix (`helix`) | `hx` | editor | winget | `Helix.Helix` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Helm (`helm`) | `helm` | kubernetes | winget | `Helm.Helm` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| HTTPie (`httpie`) | `http`, `https` | api | uv | `httpie` | any | CurrentUser | `%USERPROFILE%\.local\bin` |
| Hugging Face Hub CLI (`huggingface-cli`) | `hf`, `huggingface-cli` | ai | uv | `huggingface_hub` | any | CurrentUser | `%USERPROFILE%\.local\bin` |
| Hugo (extended) (`hugo`) | `hugo` | docs | winget | `Hugo.Hugo.Extended` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| hyperfine (`hyperfine`) | `hyperfine` | cli | winget | `sharkdp.hyperfine` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| ImageMagick (`imagemagick`) | `magick` | media | winget | `ImageMagick.ImageMagick` | x64, arm64, x86 | AllUsers | *discovered* |
| Microsoft Win32 Content Prep Tool (`intunewinapputil`) | `IntuneWinAppUtil` | sysadmin | winget | `Microsoft.Win32ContentPrepTool` | x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| iPerf3 (`iperf3`) | `iperf3` | network | winget | `ar51an.iPerf3` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| IPython (`ipython`) | `ipython` | python | uv | `ipython` | any | CurrentUser | `%USERPROFILE%\.local\bin` |
| Jujutsu (`jj`) | `jj` | vcs | winget | `jj-vcs.jj` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| jq (`jq`) | `jq` | cli | winget | `jqlang.jq` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Julia (juliaup) (`julia`) | `julia`, `juliaup` | runtime | winget | `Julialang.Juliaup` | x64, x86 | *installer decides* | *discovered* |
| JupyterLab (`jupyterlab`) | `jupyter-lab` | ai | uv | `jupyterlab` | any | CurrentUser | `%USERPROFILE%\.local\bin` |
| just (`just`) | `just` | build | winget | `Casey.Just` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| k6 (`k6`) | `k6` | api | winget | `GrafanaLabs.k6` | x64 | AllUsers | *discovered* |
| k9s (`k9s`) | `k9s` | kubernetes | winget | `Derailed.k9s` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| KeePassXC (`keepassxc`) | `keepassxc-cli` | security | winget | `KeePassXCTeam.KeePassXC` | x64, arm64 | AllUsers | `%ProgramFiles%\KeePassXC` |
| kind (`kind`) | `kind` | kubernetes | winget | `Kubernetes.kind` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| kubectl (`kubectl`) | `kubectl` | kubernetes | winget | `Kubernetes.kubectl` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| kubectx (`kubectx`) | `kubectx` | kubernetes | winget | `ahmetb.kubectx` | x64, arm64, arm | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| kubens (`kubens`) | `kubens` | kubernetes | winget | `ahmetb.kubens` | x64, arm64, arm | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Kustomize (`kustomize`) | `kustomize` | kubernetes | winget | `Kubernetes.kustomize` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| lazydocker (`lazydocker`) | `lazydocker` | containers | winget | `JesseDuffield.Lazydocker` | x64, arm64, x86, arm | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| lazygit (`lazygit`) | `lazygit` | vcs | winget | `JesseDuffield.lazygit` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| less (`less`) | `less` | cli | winget | `jftuga.less` | x64, arm64, x86, arm | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| llama.cpp (`llama-cpp`) | `llama-server`, `llama-cli` | ai | winget | `ggml.llamacpp` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| LLM (`llm`) | `llm` | ai | uv | `llm` | any | CurrentUser | `%USERPROFILE%\.local\bin` |
| LLVM (`llvm`) | `clang`, `clang++`, `lld`, `clang-format`, `clang-tidy`, `clangd`, `lldb` | build | winget | `LLVM.LLVM` | x64, arm64 | *installer decides* | `%ProgramFiles%\LLVM\bin` |
| LM Studio (`lmstudio`) | `lms` | ai | winget | `ElementLabs.LMStudio` | x64, arm64 | CurrentUser, AllUsers | `%USERPROFILE%\.lmstudio\bin` |
| CLI for Microsoft 365 (`m365`) | `m365` | sysadmin | npm | `@pnp/cli-microsoft365` | any | CurrentUser | `%APPDATA%\npm` |
| GNU Make (`make`) | `make` | build | winget | `ezwinports.make` | x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Miniconda3 (`miniconda`) | `conda` | python | winget | `Anaconda.Miniconda3` | x64 | CurrentUser, AllUsers | *discovered* |
| minikube (`minikube`) | `minikube` | kubernetes | winget | `Kubernetes.minikube` | x64 | AllUsers | *discovered* |
| mise (`mise`) | `mise` | runtime | winget | `jdx.mise` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| mitmproxy (`mitmproxy`) | `mitmproxy`, `mitmdump`, `mitmweb` | api | winget | `mitmproxy.mitmproxy` | x64 | *installer decides* | *discovered* |
| mkcert (`mkcert`) | `mkcert` | security | winget | `FiloSottile.mkcert` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| MLflow (`mlflow`) | `mlflow` | ai | uv | `mlflow` | any | CurrentUser | `%USERPROFILE%\.local\bin` |
| MongoDB Shell (`mongosh`) | `mongosh` | data | winget | `MongoDB.Shell` | x64 | AllUsers | *discovered* |
| MSYS2 (`msys2`) | `msys2` | build | winget | `MSYS2.MSYS2` | x64, arm64 | CurrentUser, AllUsers | *discovered* |
| mypy (`mypy`) | `mypy` | python | uv | `mypy` | any | CurrentUser | `%USERPROFILE%\.local\bin` |
| MySQL (`mysql`) | `mysql`, `mysqldump` | data | winget | `Oracle.MySQL` | x64 | AllUsers | *discovered* |
| Neovim (`neovim`) | `nvim` | editor | winget | `Neovim.Neovim` | x64, arm64 | AllUsers | *discovered* |
| ngrok (`ngrok`) | `ngrok` | network | winget | `Ngrok.Ngrok` | arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Ninja (`ninja`) | `ninja` | build | winget | `Ninja-build.Ninja` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Nmap (`nmap`) | `nmap`, `ncat`, `nping` | network | winget | `Insecure.Nmap` | x86 | CurrentUser | `%ProgramFiles(x86)%\Nmap` |
| Node.js LTS (`node`) | `node`, `npm`, `npx`, `corepack` | runtime | winget | `OpenJS.NodeJS.LTS` | x64, arm64 | AllUsers | `%ProgramFiles%\nodejs` |
| Notepad++ (`notepadplusplus`) | `notepad++` | editor | winget | `Notepad++.Notepad++` | x64, arm64, x86 | AllUsers | `%ProgramFiles%\Notepad++` |
| NSSM (`nssm`) | `nssm` | sysadmin | winget | `NSSM.NSSM` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| NVM for Windows (`nvm`) | `nvm` | runtime | winget | `CoreyButler.NVMforWindows` | x86 | CurrentUser | *discovered* |
| Oh My Posh (`oh-my-posh`) | `oh-my-posh` | shell | winget | `JanDeDobbeleer.OhMyPosh` | x64, arm64 | *installer decides* | *discovered* |
| Ollama (`ollama`) | `ollama` | ai | winget | `Ollama.Ollama` | x64, arm64 | CurrentUser | *discovered* |
| opencode (`opencode`) | `opencode` | ai | winget | `Anomaly.OpenCode` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Microsoft Build of OpenJDK 25 (`openjdk`) | `java`, `javac`, `jar` | runtime | winget | `Microsoft.OpenJDK.25` | x64, arm64 | AllUsers | *discovered* |
| OpenSSH (latest) (`openssh-preview`) | `ssh`, `scp`, `sftp`, `ssh-keygen` | network | winget | `Microsoft.OpenSSH.Preview` | x64, arm64, x86 | AllUsers | *discovered* |
| OpenSSL (`openssl`) | `openssl` | security | winget | `ShiningLight.OpenSSL.Light` | x64, arm64, x86 | AllUsers | `%ProgramFiles%\OpenSSL-Win64\bin` |
| OpenTofu (`opentofu`) | `tofu` | iac | winget | `OpenTofu.Tofu` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| osquery (`osquery`) | `osqueryi` | sysadmin | winget | `osquery.osquery` | x64 | AllUsers | `%ProgramFiles%\osquery` |
| Power Platform CLI (`pac`) | `pac` | sysadmin | winget | `Microsoft.PowerAppsCLI` | neutral | *installer decides* | *discovered* |
| Packer (`packer`) | `packer` | iac | winget | `Hashicorp.Packer` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Pandoc (`pandoc`) | `pandoc` | docs | winget | `JohnMacFarlane.Pandoc` | x64 | CurrentUser, AllUsers | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| PerfView (`perfview`) | `perfview` | sysadmin | winget | `Microsoft.PerfView` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Strawberry Perl (`perl`) | `perl`, `cpan` | runtime | winget | `StrawberryPerl.StrawberryPerl` | x64 | AllUsers | *discovered* |
| PHP 8.4 (`php`) | `php` | runtime | winget | `PHP.PHP.8.4` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| pnpm (`pnpm`) | `pnpm`, `pnpx` | runtime | winget | `pnpm.pnpm` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Podman (`podman`) | `podman` | containers | winget | `RedHat.Podman` | x64, arm64 | AllUsers | *discovered* |
| Poetry (`poetry`) | `poetry` | python | uv | `poetry` | any | CurrentUser | `%USERPROFILE%\.local\bin` |
| Poppler (`poppler`) | `pdftotext`, `pdftoppm`, `pdfinfo` | docs | winget | `oschwartz10612.Poppler` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| PostgreSQL 18 (`postgresql`) | `psql`, `pg_dump`, `pg_restore` | data | winget | `PostgreSQL.PostgreSQL.18` | x64 | AllUsers | `%ProgramFiles%\PostgreSQL\18\bin` |
| PowerShell 7 (`powershell`) | `pwsh` | shell | winget | `Microsoft.PowerShell` | x64, arm64, x86 | *installer decides* | *discovered* |
| pre-commit (`pre-commit`) | `pre-commit` | python | uv | `pre-commit` | any | CurrentUser | `%USERPROFILE%\.local\bin` |
| Prettier (`prettier`) | `prettier` | node | npm | `prettier` | any | CurrentUser | `%APPDATA%\npm` |
| Process Explorer (`procexp`) | `procexp` | sysadmin | winget | `Microsoft.Sysinternals.ProcessExplorer` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Process Monitor (`procmon`) | `procmon` | sysadmin | winget | `Microsoft.Sysinternals.ProcessMonitor` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Protocol Buffers compiler (`protoc`) | `protoc` | build | winget | `Google.Protobuf` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| PsTools (`pstools`) | `psexec`, `pslist`, `pskill`, `psinfo`, `psloggedon`, `psservice` | sysadmin | winget | `Microsoft.Sysinternals.PsTools` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Pulumi (`pulumi`) | `pulumi` | iac | winget | `Pulumi.Pulumi` | x64, arm64 | *installer decides* | *discovered* |
| PuTTY (`putty`) | `putty`, `plink`, `pscp`, `psftp`, `puttygen` | network | winget | `PuTTY.PuTTY` | x64, arm64, x86 | AllUsers | `%ProgramFiles%\PuTTY` |
| Pyright (`pyright`) | `pyright` | python | npm | `pyright` | any | CurrentUser | `%APPDATA%\npm` |
| Python 3.13 (`python`) | `python`, `pip`, `py` | runtime | winget | `Python.Python.3.13` | x64, arm64, x86 | CurrentUser, AllUsers | *discovered* |
| Quarto (`quarto`) | `quarto` | docs | winget | `Posit.Quarto` | x64 | *installer decides* | *discovered* |
| R (`r`) | `R`, `Rscript` | runtime | winget | `RProject.R` | x64 | AllUsers | *discovered* |
| Rclone (`rclone`) | `rclone` | cloud | winget | `Rclone.Rclone` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Remote Desktop Connection Manager (`rdcman`) | `rdcman` | sysadmin | winget | `Microsoft.Sysinternals.RDCMan` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| restic (`restic`) | `restic` | sysadmin | winget | `restic.restic` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| ripgrep (`ripgrep`) | `rg` | cli | winget | `BurntSushi.ripgrep.MSVC` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Ruby 3.4 (RubyInstaller) (`ruby`) | `ruby`, `gem`, `irb`, `bundle` | runtime | winget | `RubyInstallerTeam.Ruby.3.4` | x64, arm64, x86 | CurrentUser, AllUsers | *discovered* |
| Ruff (`ruff`) | `ruff` | python | winget | `astral-sh.ruff` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Rufus (`rufus`) | `rufus` | sysadmin | winget | `Rufus.Rufus` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Rustup (`rustup`) | `rustup`, `cargo`, `rustc`, `rustfmt`, `rust-analyzer` | runtime | winget | `Rustlang.Rustup` | x64, arm64, x86 | *installer decides* | `%USERPROFILE%\.cargo\bin` |
| AWS Session Manager Plugin (`session-manager-plugin`) | `session-manager-plugin` | cloud | winget | `Amazon.SessionManagerPlugin` | x64, x86 | AllUsers | *discovered* |
| ShellCheck (`shellcheck`) | `shellcheck` | cli | winget | `koalaman.shellcheck` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| smartmontools (`smartmontools`) | `smartctl` | sysadmin | winget | `smartmontools.smartmontools` | x86 | AllUsers | *discovered* |
| SOPS (`sops`) | `sops` | security | winget | `SecretsOPerationS.SOPS` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Speedtest CLI (`speedtest`) | `speedtest` | network | winget | `Ookla.Speedtest.CLI` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| sqlcmd (go-sqlcmd) (`sqlcmd`) | `sqlcmd` | data | winget | `Microsoft.Sqlcmd` | x64, arm64 | AllUsers | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| SQLite tools (`sqlite`) | `sqlite3`, `sqldiff` | data | winget | `SQLite.SQLite` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Starship (`starship`) | `starship` | shell | winget | `Starship.Starship` | x64, arm64, x86 | AllUsers | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| stern (`stern`) | `stern` | kubernetes | winget | `stern.stern` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Sysinternals Suite (`sysinternals-suite`) | `procexp`, `procmon`, `autoruns`, `psexec`, `pslist`, `pskill`, `tcpview`, `sigcheck`, `handle`, `strings`, `procdump` | sysadmin | winget | `Microsoft.Sysinternals.Suite` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Sysmon (`sysmon`) | `sysmon` | sysadmin | winget | `Microsoft.Sysinternals.Sysmon` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Tailscale (`tailscale`) | `tailscale` | network | winget | `Tailscale.Tailscale` | x64, arm64, x86 | AllUsers | *discovered* |
| Task (`task`) | `task` | build | winget | `Task.Task` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| TCPView (`tcpview`) | `tcpview` | network | winget | `Microsoft.Sysinternals.TCPView` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| tealdeer (`tealdeer`) | `tldr` | cli | winget | `dbrgn.tealdeer` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Eclipse Temurin JDK 25 (`temurin`) | `java`, `javac`, `jar` | runtime | winget | `EclipseAdoptium.Temurin.25.JDK` | x64 | AllUsers | *discovered* |
| Terraform (`terraform`) | `terraform` | iac | winget | `Hashicorp.Terraform` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Tesseract OCR (`tesseract`) | `tesseract` | media | winget | `UB-Mannheim.TesseractOCR` | x64, x86 | *installer decides* | `%ProgramFiles%\Tesseract-OCR` |
| Trivy (`trivy`) | `trivy` | security | winget | `AquaSecurity.Trivy` | x64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| TypeScript (`typescript`) | `tsc` | node | npm | `typescript` | any | CurrentUser | `%APPDATA%\npm` |
| Typst (`typst`) | `typst` | docs | winget | `Typst.Typst` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| uv (`uv`) | `uv`, `uvx` | python | winget | `astral-sh.uv` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Vault (`vault`) | `vault` | iac | winget | `Hashicorp.Vault` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Vim (`vim`) | `vim`, `gvim` | editor | winget | `vim.vim` | x64, arm64, x86 | CurrentUser, AllUsers | *discovered* |
| VirtualBox (`virtualbox`) | `VBoxManage` | virtualization | winget | `Oracle.VirtualBox` | x64 | AllUsers | `%ProgramFiles%\Oracle\VirtualBox` |
| Visual Studio Build Tools 2022 (`vs-buildtools`) | `msbuild`, `cl` | build | winget | `Microsoft.VisualStudio.2022.BuildTools` | x64 | AllUsers | *discovered* |
| Visual Studio Code (`vscode`) | `code` | editor | winget | `Microsoft.VisualStudioCode` | x64, arm64 | CurrentUser, AllUsers | *discovered* |
| Wget (`wget`) | `wget` | cli | winget | `JernejSimoncic.Wget` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| WinDbg (`windbg`) | `windbg` | sysadmin | winget | `Microsoft.WinDbg` | x64, arm64, x86 | *installer decides* | *discovered* |
| Windows Terminal (`windows-terminal`) | `wt` | shell | winget | `Microsoft.WindowsTerminal` | x64, arm64, x86 | CurrentUser | *discovered* |
| Windows Package Manager (`winget`) | `winget` | package-manager | preinstalled | `Microsoft.DesktopAppInstaller` | x64, arm64 | AllUsers | *discovered* |
| WinGet Create (`wingetcreate`) | `wingetcreate` | package-manager | winget | `Microsoft.WingetCreate` | x64, x86 | CurrentUser | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| WinLibs GCC (UCRT) (`winlibs-gcc`) | `gcc`, `g++`, `gdb` | build | winget | `BrechtSanders.WinLibs.POSIX.UCRT` | x64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| WinMerge (`winmerge`) | `WinMergeU` | sysadmin | winget | `WinMerge.WinMerge` | x64, arm64, x86 | CurrentUser, AllUsers | `%ProgramFiles%\WinMerge` |
| WinSCP (`winscp`) | `winscp` | network | winget | `WinSCP.WinSCP` | x86 | CurrentUser, AllUsers | *discovered* |
| WireGuard (`wireguard`) | `wireguard`, `wg` | network | winget | `WireGuard.WireGuard` | x64, arm64, x86 | AllUsers | *discovered* |
| Wireshark (`wireshark`) | `wireshark`, `tshark`, `dumpcap` | network | winget | `WiresharkFoundation.Wireshark` | x64 | AllUsers | `%ProgramFiles%\Wireshark` |
| Windows Subsystem for Linux (`wsl`) | `wsl` | virtualization | winget | `Microsoft.WSL` | x64, arm64 | *installer decides* | *discovered* |
| Yarn (`yarn`) | `yarn` | runtime | winget | `Yarn.Yarn` | x86 | AllUsers | *discovered* |
| yq (`yq`) | `yq` | cli | winget | `MikeFarah.yq` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| yt-dlp (`yt-dlp`) | `yt-dlp` | media | winget | `yt-dlp.yt-dlp` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| Zed (`zed`) | `zed` | editor | winget | `ZedIndustries.Zed` | x64, arm64 | CurrentUser | *discovered* |
| Zig (`zig`) | `zig` | runtime | winget | `zig.zig` | x64, arm64, x86 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |
| zoxide (`zoxide`) | `zoxide` | cli | winget | `ajeetdsouza.zoxide` | x64, arm64 | *installer decides* | `%LOCALAPPDATA%\Microsoft\WinGet\Links`<br>`%ProgramFiles%\WinGet\Links` |

## Post-install setup

Steps ToolFault runs after install when their check says they are needed. `install` steps join the consent prompt; `beforeResume` steps run before the first resume; `onFailure` steps run when the tool fails with a matching error.

| Tool | Step | Kind | When | Does |
| --- | --- | --- | --- | --- |
| 1Password CLI | `op.auth` | auth | onFailure | sign in to 1Password |
| AWS CLI | `aws.sso` | auth | onFailure | renew your AWS SSO session |
| AWS CLI | `aws.auth` | auth | onFailure | set up AWS credentials |
| Azure Developer CLI | `azd.auth` | auth | onFailure | sign in to the Azure Developer CLI |
| Azure CLI | `az.auth` | auth | onFailure | sign in to Azure |
| Bitwarden CLI | `bw.auth` | auth | onFailure | log in to Bitwarden |
| Claude Code | `claude.auth` | auth | onFailure | sign in to Claude Code |
| cloudflared | `cloudflared.auth` | auth | onFailure | log in to Cloudflare for tunnels |
| OpenAI Codex CLI | `codex.auth` | auth | onFailure | sign in to Codex |
| GitHub Copilot CLI | `copilot.auth` | auth | onFailure | sign in to GitHub Copilot |
| Docker CLI | `docker.engine` | service | onFailure | start the Docker engine |
| Docker Desktop | `docker.engine` | service | onFailure | start the Docker engine |
| Fast Node Manager | `fnm.shellInit` | shellInit | beforeResume | load fnm in every new shell |
| Google Cloud SDK | `gcloud.auth` | auth | onFailure | sign in to Google Cloud |
| GitHub CLI | `gh.auth` | auth | onFailure | sign in to GitHub |
| Git | `git.identity` | identity | install | set your commit identity |
| GitLab CLI | `glab.auth` | auth | onFailure | sign in to GitLab |
| Hugging Face Hub CLI | `hf.auth` | auth | onFailure | log in to Hugging Face |
| Jujutsu | `jj.identity` | identity | install | set your commit identity |
| mise | `mise.shellInit` | shellInit | beforeResume | load mise in every new shell |
| Oh My Posh | `oh-my-posh.shellInit` | shellInit | beforeResume | use the Oh My Posh prompt in every new shell |
| Ollama | `ollama.server` | service | onFailure | start the Ollama server |
| Pulumi | `pulumi.auth` | auth | onFailure | log in to Pulumi |
| Starship | `starship.shellInit` | shellInit | beforeResume | use the Starship prompt in every new shell |
| Tailscale | `tailscale.auth` | auth | onFailure | log in to Tailscale |
| Terraform | `terraform.auth` | auth | onFailure | log in to HCP Terraform |
| Vault | `vault.auth` | auth | onFailure | log in to Vault |
| zoxide | `zoxide.shellInit` | shellInit | beforeResume | load zoxide in every new shell |

