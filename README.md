<p align="center">
  <img src="docs/assets/codex-account-switcher-hero.png" alt="Codex Account Switcher — secure switching between multiple accounts on Windows" width="100%">
</p>

# Codex Account Switcher for Windows

A small PowerShell utility for keeping multiple Codex logins and switching between them. Account names and e-mail addresses are read from the local login token and shown in the console.

## Requirements

- Windows PowerShell 5.1 or newer
- Codex CLI, the Codex IDE extension, or an explicit path to `codex.exe`
- Codex configured to keep credentials in a file

The utility adds `cli_auth_credentials_store = "file"` to the root of `~/.codex/config.toml` when that setting is absent. It refuses to replace another explicitly configured credential store.

## Usage

Double-click `codex-accounts.cmd`, or run:

```powershell
.\codex_accounts.ps1
```

In the menu:

- enter a saved account number to switch to it;
- enter `A` to log in and append another account;
- enter `S` to save the currently active Codex login to any numbered slot;
- enter `L` to log in again and replace a particular slot.

There is no fixed account limit. Command-line usage is also supported:

```powershell
.\codex_accounts.ps1 -Action status
.\codex_accounts.ps1 -Action login -Account 3
.\codex_accounts.ps1 -Action use -Account 3
.\codex_accounts.ps1 -Action save -Account 25
```

Close Codex, ChatGPT, VS Code, Cursor, and Windsurf before saving or switching so they cannot overwrite `auth.json` while it is being replaced.

## Privacy and publishing

The repository contains no account data. Credentials are encrypted with Windows DPAPI for the current Windows user and written to:

```text
%LOCALAPPDATA%\CodexAccountSwitcher
```

The account name/e-mail is decoded only at runtime and is not written into this repository. `auth.json` remains in the user's normal Codex directory. The included `.gitignore` is an additional guard against accidentally committing credentials or local account metadata.

To publish this as a separate repository, copy the contents of this directory to a new folder and initialize Git there. Do not copy `%LOCALAPPDATA%\CodexAccountSwitcher` or `~/.codex`.

## Test

The test uses fake tokens and a temporary directory; it never reads real Codex credentials:

```powershell
.\test.ps1
```

Saved logins are machine-local: DPAPI-encrypted files normally cannot be decrypted by another Windows user or on another Windows installation.
