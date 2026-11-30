#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('menu', 'save', 'use', 'login', 'status')]
    [string]$Action = 'menu',
    [ValidatePattern('^[1-9]\d*$')]
    [string]$Account,
    [string]$CodexDirectory = $(if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }),
    [string]$VaultDirectory = $(Join-Path $env:LOCALAPPDATA 'CodexAccountSwitcher'),
    [string]$CodexExecutable
)

$ErrorActionPreference = 'Stop'
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-AtomicText([string]$Path, [string]$Value) {
    $parent = Split-Path -Parent $Path
    if ($parent) { $null = New-Item -ItemType Directory -Path $parent -Force }
    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temporary, $Value, $script:Utf8)
        if (Test-Path -LiteralPath $Path) {
            [IO.File]::Replace($temporary, $Path, [System.Management.Automation.Language.NullString]::Value)
        } else {
            [IO.File]::Move($temporary, $Path)
        }
    } finally {
        if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary }
    }
}

function Assert-Slot([string]$Slot) {
    if ($Slot -notmatch '^[1-9]\d*$') { throw 'Account must be a positive number (1, 2, 3, ...).' }
}

function Read-Auth([string]$Path) {
    if (!(Test-Path -LiteralPath $Path)) { throw 'No auth.json found. Sign in to Codex first, or use Login in this menu.' }
    $raw = [IO.File]::ReadAllText($Path)
    Assert-Auth $raw
    return $raw
}

function Assert-Auth([string]$Raw) {
    try { $auth = $Raw | ConvertFrom-Json } catch { throw 'Invalid authentication JSON. Nothing was switched.' }
    if (!$auth.tokens.access_token -and !$auth.OPENAI_API_KEY) {
        throw 'Unsupported authentication cache. Nothing was switched.'
    }
}

function Protect-Auth([string]$Raw, [string]$Name) {
    Assert-Slot $Name
    $null = New-Item -ItemType Directory -Path $VaultDirectory -Force
    $secret = ConvertTo-SecureString -String $Raw -AsPlainText -Force
    $encrypted = ConvertFrom-SecureString -SecureString $secret
    Write-AtomicText (Join-Path $VaultDirectory "$Name.dpapi") $encrypted
}

function Unprotect-Auth([string]$Name) {
    Assert-Slot $Name
    $path = Join-Path $VaultDirectory "$Name.dpapi"
    if (!(Test-Path -LiteralPath $path)) { throw "Account $Name is not saved. Save it or log in first." }
    $secret = ConvertTo-SecureString -String ([IO.File]::ReadAllText($path))
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secret)
    try { $raw = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
    Assert-Auth $raw
    return $raw
}

function ConvertFrom-JwtPayload([string]$Token) {
    try {
        $parts = $Token -split '\.'
        if ($parts.Count -lt 2) { return $null }
        $payload = $parts[1].Replace('-', '+').Replace('_', '/')
        $payload = $payload.PadRight($payload.Length + ((4 - $payload.Length % 4) % 4), '=')
        return ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json)
    } catch { return $null }
}

function Get-AuthIdentity($Auth) {
    if ($Auth.OPENAI_API_KEY) { return 'OpenAI API key' }
    $claims = ConvertFrom-JwtPayload $Auth.tokens.id_token
    if (!$claims) { return 'unknown user' }
    $profileProperty = $claims.PSObject.Properties['https://api.openai.com/profile']
    $profile = if ($profileProperty) { $profileProperty.Value } else { $null }
    $name = @($claims.name, $claims.preferred_username, $(if ($profile) { $profile.name })) |
        Where-Object { $_ } | Select-Object -First 1
    $email = @($claims.email, $(if ($profile) { $profile.email })) |
        Where-Object { $_ } | Select-Object -First 1
    if ($name -and $email -and $name -ne $email) { return "$name <$email>" }
    if ($email) { return [string]$email }
    if ($name) { return [string]$name }
    if ($claims.sub) { return "user $($claims.sub)" }
    return 'unknown user'
}

function Get-IdentityFromRaw([string]$Raw) {
    try { return Get-AuthIdentity ($Raw | ConvertFrom-Json) } catch { return 'unreadable account' }
}

function Get-ChatGptSubject($Auth) {
    $claims = ConvertFrom-JwtPayload $Auth.tokens.id_token
    if ($claims) { return $claims.sub }
    return $null
}

function Get-SavedSlots {
    if (!(Test-Path -LiteralPath $VaultDirectory)) { return @() }
    return @(Get-ChildItem -LiteralPath $VaultDirectory -File -Filter '*.dpapi' -ErrorAction SilentlyContinue |
        Where-Object { $_.BaseName -match '^[1-9]\d*$' } |
        ForEach-Object { [int64]$_.BaseName } |
        Sort-Object -Unique)
}

function Get-NextSlot {
    $slots = @(Get-SavedSlots)
    if (!$slots.Count) { return '1' }
    return ([string](($slots | Measure-Object -Maximum).Maximum + 1))
}

function Assert-Closed {
    $running = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessName -match '^(codex|codex-app|ChatGPT|Code|Code - Insiders|Cursor|windsurf)$'
    })
    if ($running.Count) {
        throw 'Close Codex, VS Code / Cursor and ChatGPT first. Run this script from a separate PowerShell window or by double-clicking the CMD file.'
    }
}

function Get-FileConfig {
    $path = Join-Path $CodexDirectory 'config.toml'
    $config = if (Test-Path -LiteralPath $path) { [IO.File]::ReadAllText($path) } else { '' }
    $root = ($config -split '(?m)^\s*\[', 2)[0]
    if ($root -match '(?m)^\s*cli_auth_credentials_store\s*=\s*["'']([^"'']+)["'']') {
        if ($Matches[1] -ne 'file') {
            throw 'Set cli_auth_credentials_store = "file" at the top of your Codex config.toml, then sign in again.'
        }
        return $config
    }
    if ($root -match '(?m)^\s*cli_auth_credentials_store\s*=') {
        throw 'Cannot recognize cli_auth_credentials_store in config.toml. Set it to "file" manually.'
    }
    return "cli_auth_credentials_store = `"file`"`r`n$config"
}

function Backup-Current {
    $path = Join-Path $CodexDirectory 'auth.json'
    if (!(Test-Path -LiteralPath $path)) { return }
    $raw = Read-Auth $path
    $current = $raw | ConvertFrom-Json
    $subject = Get-ChatGptSubject $current
    foreach ($slot in @(Get-SavedSlots)) {
        $saved = (Unprotect-Auth ([string]$slot)) | ConvertFrom-Json
        $sameChatGpt = $subject -and $current.tokens.account_id -and
            $saved.tokens.account_id -eq $current.tokens.account_id -and
            (Get-ChatGptSubject $saved) -eq $subject
        $sameApiKey = $current.OPENAI_API_KEY -and $saved.OPENAI_API_KEY -eq $current.OPENAI_API_KEY
        if ($sameChatGpt -or $sameApiKey) { Protect-Auth $raw ([string]$slot) }
    }
}

function Save-Account([string]$Slot) {
    Assert-Slot $Slot
    Assert-Closed
    $null = Get-FileConfig
    $raw = Read-Auth (Join-Path $CodexDirectory 'auth.json')
    Protect-Auth $raw $Slot
    Write-Host "Saved account ${Slot}: $(Get-IdentityFromRaw $raw) (encrypted for this Windows user)."
}

function Use-Account([string]$Slot, [bool]$Backup = $true) {
    Assert-Slot $Slot
    Assert-Closed
    $config = Get-FileConfig
    $null = Unprotect-Auth $Slot
    if ($Backup) { Backup-Current }
    $raw = Unprotect-Auth $Slot
    Write-AtomicText (Join-Path $CodexDirectory 'config.toml') $config
    Write-AtomicText (Join-Path $CodexDirectory 'auth.json') $raw
    Write-AtomicText (Join-Path $VaultDirectory 'selected.txt') $Slot
    Write-Host "Selected account ${Slot}: $(Get-IdentityFromRaw $raw). Open Codex / your IDE again."
}

function Find-ExtensionCodex([string[]]$ExtensionDirectories) {
    $architecture = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    $platform = if ($architecture -eq 'ARM64') { 'windows-aarch64' } else { 'windows-x86_64' }
    $candidates = @(foreach ($directory in $ExtensionDirectories) {
        if (!(Test-Path -LiteralPath $directory)) { continue }
        foreach ($extension in @(Get-ChildItem -LiteralPath $directory -Directory -Filter 'openai.chatgpt-*' -ErrorAction SilentlyContinue)) {
            if ($extension.Name -notmatch '^openai\.chatgpt-(\d+(?:\.\d+){1,3})(?:-|$)') { continue }
            $executable = Join-Path $extension.FullName "bin\$platform\codex.exe"
            if (Test-Path -LiteralPath $executable -PathType Leaf) {
                [pscustomobject]@{ Path = $executable; Version = [version]$Matches[1] }
            }
        }
    })
    $latest = $candidates | Sort-Object Version -Descending | Select-Object -First 1
    if ($latest) { return $latest.Path }
}

function Resolve-CodexExecutable {
    if ($CodexExecutable) {
        if (!(Test-Path -LiteralPath $CodexExecutable -PathType Leaf)) { throw 'The specified Codex executable does not exist.' }
        return (Resolve-Path -LiteralPath $CodexExecutable).Path
    }
    $command = Get-Command codex -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }
    $directories = @('.vscode', '.vscode-insiders', '.cursor', '.windsurf') | ForEach-Object {
        Join-Path $env:USERPROFILE "$_\extensions"
    }
    $executable = Find-ExtensionCodex $directories
    if ($executable) { return $executable }
    throw 'Codex was not found in PATH or installed IDE extensions. Use -CodexExecutable or install Codex CLI.'
}

function Login-Account([string]$Slot) {
    Assert-Slot $Slot
    Assert-Closed
    $null = Get-FileConfig
    $executable = Resolve-CodexExecutable
    $null = New-Item -ItemType Directory -Path $VaultDirectory -Force
    $staging = Join-Path $VaultDirectory "login-$([guid]::NewGuid().ToString('N'))"
    $null = New-Item -ItemType Directory -Path $staging
    $oldCodexHome = $env:CODEX_HOME
    try {
        Write-AtomicText (Join-Path $staging 'config.toml') 'cli_auth_credentials_store = "file"'
        $env:CODEX_HOME = $staging
        Write-Host "Sign in for account slot $Slot in your browser."
        & $executable login
        if ($LASTEXITCODE -ne 0) { throw 'Login did not complete. The current login was preserved.' }
        $raw = Read-Auth (Join-Path $staging 'auth.json')
        Backup-Current
        Protect-Auth $raw $Slot
        Write-Host "Detected user: $(Get-IdentityFromRaw $raw)"
    } finally {
        $env:CODEX_HOME = $oldCodexHome
        $parent = [IO.Path]::GetFullPath($VaultDirectory).TrimEnd('\') + '\'
        $target = [IO.Path]::GetFullPath($staging)
        if (!$target.StartsWith($parent, [StringComparison]::OrdinalIgnoreCase)) { throw 'Invalid staging directory.' }
        Remove-Item -LiteralPath $target -Recurse -Force
    }
    Use-Account $Slot $false
}

function Show-Status {
    Write-Host "Codex directory: $CodexDirectory"
    $selectedPath = Join-Path $VaultDirectory 'selected.txt'
    $selected = if (Test-Path -LiteralPath $selectedPath) { [IO.File]::ReadAllText($selectedPath).Trim() } else { '' }
    $slots = @(Get-SavedSlots)
    if (!$slots.Count) { Write-Host 'No saved accounts.'; return }
    foreach ($slotNumber in $slots) {
        $slot = [string]$slotNumber
        try { $identity = Get-IdentityFromRaw (Unprotect-Auth $slot) }
        catch { $identity = "unreadable: $($_.Exception.Message)" }
        $marker = if ($slot -eq $selected) { ' [selected]' } else { '' }
        Write-Host "${slot}: ${identity}${marker}"
    }
}

function Read-Slot([string]$Prompt) {
    $slot = (Read-Host $Prompt).Trim()
    Assert-Slot $slot
    return $slot
}

function Invoke-AccountSwitcher {
    if ($Action -ne 'menu') {
        if ($Action -ne 'status' -and !$Account) { throw 'Specify -Account with a positive number.' }
        switch ($Action) {
            'save' { Save-Account $Account }
            'use' { Use-Account $Account }
            'login' { Login-Account $Account }
            'status' { Show-Status }
        }
        return
    }
    while ($true) {
        Write-Host "`nCodex accounts"
        Show-Status
        Write-Host "`nEnter an account number to switch"
        Write-Host 'A - Add another account in the browser'
        Write-Host 'S - Save the current login to a numbered slot'
        Write-Host 'L - Log in again to a specific slot'
        Write-Host '0 - Exit'
        try {
            $choice = (Read-Host 'Select').Trim()
            switch -Regex ($choice) {
                '^0$' { return }
                '^[Aa]$' { Login-Account (Get-NextSlot); break }
                '^[Ss]$' { Save-Account (Read-Slot 'Account number'); break }
                '^[Ll]$' { Login-Account (Read-Slot 'Account number'); break }
                '^[1-9]\d*$' { Use-Account $choice; break }
                default { Write-Host 'Enter an account number, A, S, L, or 0.' }
            }
        } catch { Write-Host $_.Exception.Message -ForegroundColor Red }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    try { Invoke-AccountSwitcher }
    catch { Write-Host $_.Exception.Message -ForegroundColor Red; exit 1 }
}
