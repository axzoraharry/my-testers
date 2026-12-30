# Windows version of setup.sh (PowerShell 5.1 or 7). Run it from the repo folder:
#   powershell -ExecutionPolicy Bypass -File .\setup.ps1
# 1. creates the key pair that encrypts results (private half stays on this PC)
# 2. sets the ARTIFACT_PASSPHRASE secret
# 3. asks for your Claude token (subscription) or API key and stores it as a secret
# 4. commits and pushes the public key
$ErrorActionPreference = "Continue"
if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { Write-Host "Install the GitHub CLI: winget install --id GitHub.cli"; exit 1 }
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Write-Host "Install Git: winget install --id Git.Git"; exit 1 }
gh auth status *> $null; if ($LASTEXITCODE -ne 0) { Write-Host "Run: gh auth login"; exit 1 }

# openssl ships with Git for Windows
$openssl = (Get-Command openssl -ErrorAction SilentlyContinue).Source
if (-not $openssl) {
  $gitDir = Split-Path (Split-Path (Get-Command git).Source)
  $openssl = @("$gitDir\usr\bin\openssl.exe", "$env:ProgramFiles\Git\usr\bin\openssl.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $openssl) { Write-Host "openssl not found: install Git for Windows (winget install --id Git.Git)"; exit 1 }

$repo = gh repo view --json nameWithOwner -q .nameWithOwner
if ($LASTEXITCODE -ne 0 -or -not $repo) { Write-Host "Could not identify GitHub repository (run inside the cloned repo)"; exit 1 }
Write-Host "Setting up agent testers for $repo"
$visibility = gh repo view --json visibility -q .visibility 2>$null
if ($LASTEXITCODE -eq 0 -and $visibility -eq "PRIVATE") {
  Write-Host "Note: $repo is private. GitHub's runners are only free for public repos: here each macOS minute counts ten times against your Actions minutes."
}
$keyDir = Join-Path $HOME ".mobile-agent-testers"
New-Item -ItemType Directory -Force -Path $keyDir | Out-Null
$priv = Join-Path $keyDir (($repo -replace "/", "_") + ".pem")
if (-not (Test-Path $priv)) {
  & $openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:4096 -out $priv
  if ($LASTEXITCODE -ne 0) { Write-Host "Failed to generate private key"; exit $LASTEXITCODE }
  Write-Host "Private key created: $priv (keep it safe, never commit it)"
}
& $openssl pkey -in $priv -pubout -out results_public.pem
if ($LASTEXITCODE -ne 0) { Write-Host "Failed to derive public key"; exit $LASTEXITCODE }

$secretsRaw = gh secret list --json name -q ".[].name" 2>$null
$secrets = if ($LASTEXITCODE -eq 0 -and $secretsRaw) { $secretsRaw -split "`n" } else { @() }
if ($secrets -notcontains "ARTIFACT_PASSPHRASE") {
  $bytes = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  $passphrase = ($bytes | ForEach-Object { $_.ToString("x2") }) -join ""
  $passphrase | gh secret set ARTIFACT_PASSPHRASE
  $rc = $LASTEXITCODE
  Remove-Variable passphrase
  if ($rc -ne 0) { Write-Host "Failed to set secret ARTIFACT_PASSPHRASE"; exit $rc }
  Write-Host "Secret ARTIFACT_PASSPHRASE set"
}
if (($secrets -notcontains "CLAUDE_CODE_OAUTH_TOKEN") -and ($secrets -notcontains "ANTHROPIC_API_KEY")) {
  Write-Host ""
  Write-Host "Claude access. Either:"
  Write-Host "  1) a Claude Pro/Max subscription: run 'claude setup-token' in another terminal and paste the token"
  Write-Host "  2) an Anthropic API key (pay per token)"
  do { $choice = Read-Host "Choose 1 or 2" } while (($choice -ne "1") -and ($choice -ne "2"))
  $name = if ($choice -eq "2") { "ANTHROPIC_API_KEY" } else { "CLAUDE_CODE_OAUTH_TOKEN" }
  $prefix = if ($choice -eq "2") { "sk-ant-api" } else { "sk-ant-oat" }
  while ($true) {
    $secure = Read-Host "Paste it (hidden)" -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $plain = ([Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)).Trim() }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    if (-not $plain) { Write-Host "Nothing pasted, try again."; continue }
    if (-not $plain.StartsWith($prefix)) { Write-Host "Warning: it does not start with $prefix." }
    if ($choice -eq "2") {
      # free endpoint, no tokens used; headers stay in-process, never on a command line
      $status = 0
      try {
        $resp = Invoke-WebRequest -UseBasicParsing -Method Get -Uri "https://api.anthropic.com/v1/models" -TimeoutSec 15 -Headers @{ "x-api-key" = $plain; "anthropic-version" = "2023-06-01" } -ErrorAction Stop
        $status = [int]$resp.StatusCode
      } catch {
        if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
      }
      if (($status -eq 401) -or ($status -eq 403)) {
        Remove-Variable plain
        Write-Host "Anthropic refused this key ($status): paste another one."
        continue
      }
      if ($status -eq 200) { Write-Host "Key checked with Anthropic." }
    }
    break
  }
  $plain | gh secret set $name
  $rc = $LASTEXITCODE
  Remove-Variable plain
  if ($rc -ne 0) { Write-Host "Failed to set secret $name"; exit $rc }
  Write-Host "Secret $name set"
}

git add results_public.pem
if ($LASTEXITCODE -ne 0) { Write-Host "Failed to stage results_public.pem"; exit $LASTEXITCODE }
git diff --cached --quiet
if ($LASTEXITCODE -eq 1) {
  git commit -qm "Add results public key"
  if ($LASTEXITCODE -ne 0) { Write-Host "Failed to commit results_public.pem"; exit $LASTEXITCODE }
  git push -q
  if ($LASTEXITCODE -ne 0) { Write-Host "Failed to push results_public.pem"; exit $LASTEXITCODE }
  Write-Host "Public key committed and pushed"
} elseif ($LASTEXITCODE -ne 0) {
  Write-Host "Failed to check staged changes for results_public.pem"
  exit $LASTEXITCODE
}
Write-Host ""
Write-Host "Done. Run the demo (2 Android + 2 iOS testers on the demo app, about 20 min):"
Write-Host "  gh workflow run agent-testers.yml"
Write-Host "Follow it:"
Write-Host "  gh run watch"
Write-Host "Then download and decrypt the reports:"
Write-Host "  bash scripts/collect.sh `$(gh run list --workflow agent-testers.yml -L 1 --json databaseId -q '.[0].databaseId')"
