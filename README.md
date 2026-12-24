# cp

Competitive Programming setup guides & AI Upsolving tools:

- 🚀 **AI CP Mentor & Upsolving Prompt:** See [prompt.md](prompt.md) for the streamlined master prompt (ready to copy & paste) designed for deep learning, formal proofs, sample verification, and zero-rating intimidation.
- 🎯 **Contest Checklist & Mental Triggers:** See [checklist.md](checklist.md) for raw in-contest WA/TLE/MLE debugging checklists and problem-solving triggers.

---

## ⚡ Workspace Setup (Install All)

### Linux (Ubuntu / Debian):
```bash
curl -fsSL https://raw.githubusercontent.com/ahsanjust/cp/main/workspace-setup/linux/install.sh | bash
```

### Windows (PowerShell):
```powershell
irm https://raw.githubusercontent.com/ahsanjust/cp/main/workspace-setup/windows/install.ps1 | iex
```

---

## 🔧 VS Code C++ Not Running? (One-Command Fix)

Got `launch: program '...' does not exist`, or Run/Debug not working even though `g++` is installed? Open **Windows PowerShell** (not Command Prompt) and run this from any folder:

```powershell
irm https://raw.githubusercontent.com/ahsanjust/cp/main/workspace-setup/windows/fix-vscode.ps1 | iex
```

It checks every possible cause in order - finds or installs `g++` + `gdb` (WinLibs -> MSYS2 -> direct download), fixes `PATH`, finds or installs VS Code, adds the C/C++, Code Runner and CPH extensions, backs up and rewrites `.vscode/` with absolute compiler paths, then compiles and runs a real `hello.cpp` to prove it works. Close VS Code completely and reopen it afterwards.

---

## 🔄 Workspace Reset (Reset All)

Wipes IDE caches/settings to fresh factory defaults and ensures the latest versions:

### Linux (Ubuntu / Debian):
```bash
curl -fsSL https://raw.githubusercontent.com/ahsanjust/cp/main/workspace-setup/linux/reset.sh | bash
```

### Windows (PowerShell):
```powershell
irm https://raw.githubusercontent.com/ahsanjust/cp/main/workspace-setup/windows/reset.ps1 | iex
```

---

## 📦 What it installs

| Tool | Linux Source | Windows Source |
|------|--------------|----------------|
| g++ + gdb | `apt` → `build-essential` | `winget` → WinLibs MinGW-w64 |
| Code::Blocks | `apt` → `codeblocks` | `winget` → `CodeBlocks.CodeBlocks` |
| VS Code | `snap` / Microsoft apt repo | `winget` → `Microsoft.VisualStudioCode` |
| Sublime Text | official Sublime apt repo | `winget` → `SublimeHQ.SublimeText.4` |
