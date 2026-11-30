#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$testRoot = Join-Path ([IO.Path]::GetTempPath()) "codex-switch-test-$([guid]::NewGuid().ToString('N'))"
$testHome = Join-Path $testRoot 'codex'
$testVault = Join-Path $testRoot 'vault'
$null = New-Item -ItemType Directory -Path $testHome -Force

function Assert-Equal($Actual, $Expected, [string]$Label) {
    if ($Actual -cne $Expected) { throw "Failed: $Label (expected '$Expected', got '$Actual')" }
}

function New-TestJwt([string]$Subject, [string]$Name, [string]$Email) {
    $json = @{ sub = $Subject; name = $Name; email = $Email } | ConvertTo-Json -Compress
    $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    return "e30.$payload.fake"
}

try {
    . (Join-Path $PSScriptRoot 'codex_accounts.ps1') -CodexDirectory $testHome -VaultDirectory $testVault
    function Assert-Closed {}

    $firstToken = New-TestJwt 'user-one' 'Alice Example' 'alice@example.test'
    $secondToken = New-TestJwt 'user-two' '' 'bob@example.test'
    $first = @{ tokens = @{ account_id = 'workspace-one'; id_token = $firstToken; access_token = 'fake-access-one' } } | ConvertTo-Json -Compress
    $fresh = @{ tokens = @{ account_id = 'workspace-one'; id_token = $firstToken; access_token = 'fake-access-fresh' } } | ConvertTo-Json -Compress
    $second = @{ tokens = @{ account_id = 'workspace-two'; id_token = $secondToken; access_token = 'fake-access-two' } } | ConvertTo-Json -Compress
    $authPath = Join-Path $testHome 'auth.json'
    $configPath = Join-Path $testHome 'config.toml'

    Write-AtomicText $configPath "model = 'example'`r`n[projects.example]`r`ntrust_level = 'trusted'`r`n"
    Write-AtomicText $authPath $first
    Save-Account '1'
    Assert-Equal (Unprotect-Auth '1') $first 'DPAPI roundtrip'
    Assert-Equal (Get-IdentityFromRaw $first) 'Alice Example <alice@example.test>' 'name and email shown'
    if ([IO.File]::ReadAllText((Join-Path $testVault '1.dpapi')).Contains('fake-access')) {
        throw 'Saved credentials were not encrypted.'
    }

    Protect-Auth $second '12'
    Assert-Equal (Get-NextSlot) '13' 'unlimited numbered slots'
    Write-AtomicText $authPath $fresh
    Use-Account '12'
    Assert-Equal (Read-Auth $authPath) $second 'switch to account 12'
    Assert-Equal (Unprotect-Auth '1') $fresh 'refresh matching saved account'
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $testVault 'selected.txt'))) '12' 'selected slot recorded'

    Use-Account '1'
    Assert-Equal (Read-Auth $authPath) $fresh 'switch back'
    if (![IO.File]::ReadAllText($configPath).Contains('[projects.example]')) { throw 'Config table lost.' }

    $rejected = $false
    try { Protect-Auth $first '../unsafe' } catch { $rejected = $true }
    Assert-Equal $rejected $true 'unsafe slot rejected'

    Write-AtomicText $configPath 'cli_auth_credentials_store = "keyring"'
    $rejected = $false
    try { Use-Account '12' } catch { $rejected = $true }
    Assert-Equal $rejected $true 'keyring rejected'
    Assert-Equal (Read-Auth $authPath) $fresh 'rejected switch leaves auth intact'

    Write-Host 'PASS: identities, arbitrary account count, encryption, switching, refresh, path safety and rejection paths.'
} finally {
    $resolvedRoot = [IO.Path]::GetFullPath($testRoot)
    $tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if (!$resolvedRoot.StartsWith($tempParent, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetFileName($resolvedRoot) -notlike 'codex-switch-test-*') {
        throw 'Invalid test cleanup path.'
    }
    Remove-Item -LiteralPath $resolvedRoot -Recurse -Force
}
