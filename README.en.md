# local-offload

English | [简体中文](README.md)

A short English overview. The full user documentation is in Chinese, starting with [README.md](README.md); the agent docs ([SKILL.md](SKILL.md), [references/](references/)) are in English.

Lets an agent (Claude Code) on a small Linux server (the **reasoning side**) use the GPU and memory of a Windows workstation (the **working side**). Vite, `tsc` and builds run on the working side; pages and WebGL are checked in a GPU-accelerated Chrome there; the reasoning side only reasons and edits code. The working side supports Windows only.

This repository is both a deployment tool (`working/`: PowerShell 7; `reasoning/`: bash) and a Claude Code skill: the repository root is the skill directory. It uses only existing components: Windows OpenSSH Server, an SSH reverse tunnel, Mutagen, the Chrome DevTools Protocol, a Windows scheduled task and [chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp).

The machines are named by role, never "local" and "remote", because those words mean opposite machines to the user and to the agent. The names table is in [README.md](README.md#术语).

## How it works

<p align="center"><img src="docs/assets/architecture.en.svg" alt="How local-offload works: the working side exposes its OpenSSH server and GPU Chrome to the reasoning side through an SSH reverse tunnel, and Mutagen syncs the project folder both ways" width="100%"></p>

## Quick start

Prerequisites: Git and Claude Code on the working side, and SSH access from the working side to the reasoning side (password or key).

```powershell
git clone git@github.com:EthanYQ/local-offload.git $env:USERPROFILE\.claude\skills\local-offload
pwsh -NoProfile -File $env:USERPROFILE\.claude\skills\local-offload\working\run-task.ps1 -Task self-update   # the newest release
```

In Claude Code on the working side, enter: **"Use the local-offload skill to deploy the bridge."** The agent follows [references/deploy-working.md](references/deploy-working.md). The user confirms one UAC prompt, enters the reasoning side's password once if there is no key, and logs in to Claude Code on the reasoning side the first time. Deployment ends with a handoff message to paste into Claude Code in a project folder on the reasoning side.

To update both sides later, ask the agent on the reasoning side to update local-offload: it runs `reasoning/self-update.sh`, which updates both checkouts, restarts the bridge when its code changed and checks the result.

Manual deployment, daily use, projects, extensions, updating and uninstalling: [README.md](README.md).

## Daily use

- Start the bridge with the desktop shortcut **local-offload bridge** on the working side; stop it with **local-offload bridge (stop)**.
- On the reasoning side, the agent runs working-side tasks through `reasoning/work-task.sh` and looks at pages through the `chrome-devtools` MCP. Tasks and exit codes: [references/quoting-and-tasks.md](references/quoting-and-tasks.md).
- Check either side with its read-only probe: `working/probe.ps1 -Reasoning`, `reasoning/probe.sh`.

## Security

Whoever controls the reasoning side controls the working side. Read the threat model before deploying: [docs/architecture.md](docs/architecture.md#威胁模型) (Chinese). In short: protect the reasoning side as the most valuable machine, run the bridge under a standard Windows account where possible, close the tunnel when it is not in use, and use the bridge only for code that may leave the workstation.
