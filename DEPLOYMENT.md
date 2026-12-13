# Dual-Certificate Windows Signing & Private GHCR Delivery for Breeze RMM

This guide documents how this repository signs Windows Breeze RMM releases with **two separate Azure Key Vault certificates** (one for the MSI installer and one for the agent `.exe` binaries) and delivers them privately via **GitHub Container Registry (`ghcr.io`)** to a **Dockhand-managed Breeze RMM stack**.

---

## 1. End-to-End Architecture

```text
Official LanternOps Release (unsigned inputs + signed official manifest)
  │
  ▼  GitHub Actions: Sign Breeze Release (OIDC → Entra ID → Azure Key Vault)
  ├─ Verifies official Ed25519 manifest & sourceCommit before touching secrets
  ├─ Signs 4 Windows agent EXEs with Agent Key Vault cert (GlobalSign)
  ├─ Builds breeze-agent.msi (SelfHost edition) with WiX 7
  ├─ Signs breeze-agent.msi with MSI Key Vault cert (DigiCert)
  ├─ Verifies Authenticode status, RFC 3161 timestamps, & distinct thumbprints
  ├─ Generates Ed25519 manifest (with edition="self-host") & signs with your key
  ├─ Publishes GitHub Release v<version> on this private repository
  └─ Builds & pushes multi-arch private GHCR drop-in binaries-init image:
       ghcr.io/horizontaxaz/breeze-signing-doodle-binaries:<version>@sha256:...
  │
  ▼  Dockhand Breeze Stack (BINARY_SOURCE=local)
  ├─ breeze-binaries-init pulls private GHCR image → syncs to `binaries` volume
  └─ breeze-api mounts `binaries:/data/binaries:ro`, verifies Ed25519 manifest,
       and serves signed MSI + agent binaries to endpoints
```

---

## 2. Dual-Certificate Windows Signing (`azure-key-vault`)

Implemented in [`.github/workflows/sign-release.yml`](.github/workflows/sign-release.yml) and documented in [`README.md`](README.md).

### Azure Entra ID OIDC Federation
- Authenticates via GitHub OIDC (`azure/login`, no stored client secret).
- App Registration (`AZURE_CLIENT_ID`) has a federated credential scoped to the `signing` environment with GitHub's immutable subject claim:
  ```text
  repo:horizontaxaz@250194979/breeze-signing-doodle@1482902900:environment:signing
  ```
- The App Registration holds **Key Vault Crypto User** and **Key Vault Certificate User** roles on every Key Vault referenced below.

### GitHub Secrets & Variables (`signing` environment)

| Secret / Variable | Type | Purpose |
|---|---|---|
| `AZURE_CLIENT_ID` | Secret | Entra ID App Registration (client) ID |
| `AZURE_TENANT_ID` | Secret | Entra ID Tenant ID |
| `AZURE_KEY_VAULT_URL` | Secret | Key Vault URL for the 4 agent `.exe`s (`https://<vault>.vault.azure.net`) |
| `AZURE_KEY_VAULT_CERTIFICATE` | Secret | Certificate name in `AZURE_KEY_VAULT_URL` for the 4 agent `.exe`s |
| `AZURE_KEY_VAULT_MSI_CERTIFICATE` | Secret | Certificate name for `breeze-agent.msi` |
| `AZURE_KEY_VAULT_MSI_URL` | Secret *(optional)* | Separate Key Vault URL for the MSI cert; omit/delete once both certs live in the same Key Vault |
| `RELEASE_MANIFEST_ED25519_PRIVATE_KEY` | Secret | PEM private key used to sign `release-artifact-manifest.json.ed25519` |
| `KV_TIMESTAMP_URL` | Variable *(optional)* | RFC 3161 TSA URL for agent EXEs (default: `http://timestamp.globalsign.com/tsa/r6advanced1`) |
| `KV_MSI_TIMESTAMP_URL` | Variable *(optional)* | RFC 3161 TSA URL for the MSI (defaults to `KV_TIMESTAMP_URL`) |

### `msi-signing-policy` Workflow Input
- **`strict`** *(default)*: Requires `AZURE_KEY_VAULT_MSI_CERTIFICATE`, rejects identical vault + cert configuration, and cryptographically verifies after signing (`Get-AuthenticodeSignature`) that `breeze-agent.msi` carries a **different signer certificate thumbprint** than all 4 agent `.exe` files.
- **`fallback`**: Uses `AZURE_KEY_VAULT_MSI_CERTIFICATE` if configured; otherwise falls back to `AZURE_KEY_VAULT_URL` + `AZURE_KEY_VAULT_CERTIFICATE`.
- **`same-as-agent`**: Always signs `breeze-agent.msi` with the agent certificate (useful for single-cert runs without deleting secrets).

---

## 3. Private GHCR `binaries-init` Image Pipeline

In `BINARY_SOURCE=github` mode, Breeze API downloads the release manifest unauthenticated and redirects endpoints via HTTP 302 to GitHub Releases — which returns `404` for a **private** repository. Packaging the signed release as a private GHCR `binaries-init` Docker image lets you keep this repository private while integrating directly with Breeze's existing `binaries-init` container in Dockhand.

### Files in This Repository
- [`scripts/stage-binaries-dir.sh`](scripts/stage-binaries-dir.sh) — Arranges signed release assets into Breeze's `BINARY_SOURCE=local` layout with world-readable permissions (`chmod -R a+rX`) for non-root API containers:
  - `agent/` — `breeze-agent.msi`, 4 Windows `.exe`s, Linux binaries (and macOS binaries/pkgs when enabled)
  - `viewer/` — mirrored `breeze-viewer-*` installers and `latest.json`
  - `helper/` — mirrored `breeze-helper-*` installers
  - Root — `VERSION`, `release-artifact-manifest.json`, and `release-artifact-manifest.json.ed25519`
- [`docker/Dockerfile.binaries`](docker/Dockerfile.binaries) — Minimal `alpine:3.24` multi-arch (`linux/amd64`, `linux/arm64`) image whose entrypoint clears stale files from `/target` and copies `/binaries/*` (including the signed Ed25519 manifest pair) into the `binaries` volume.
- [`.github/workflows/sign-release.yml`](.github/workflows/sign-release.yml) — Stamps `"edition": "self-host"` on every manifest asset entry (required by Breeze v0.105+ when serving privileged installers such as `breeze-agent.msi`), builds/pushes `ghcr.io/<owner>/<repo>-binaries:<version>`, and prints the digest-pinned `BREEZE_BINARIES_IMAGE_REF` in the run summary.
- [`.github/workflows/publish-binaries-image.yml`](.github/workflows/publish-binaries-image.yml) — Standalone workflow to package an **already-signed** release into a GHCR image without re-signing binaries (verifying every file hash, stamping `"edition": "self-host"` if missing, and re-signing only the manifest).
- [`.github/workflows/ci.yml`](.github/workflows/ci.yml) — Validates workflows with `actionlint`, syntax-checks all shell/Node scripts (including `stage-binaries-dir.sh`), and grants `packages: write` on dry-run workflow calls.

---

## 4. Dockhand / Breeze RMM Configuration

### 1. Compose File (`x-api-env`)
Breeze's production `docker-compose.yml` already maps `binaries-init`, the `binaries` volume, `BINARY_SOURCE`, `BINARY_GITHUB_REPOSITORY`, `RELEASE_ARTIFACT_MANIFEST_PUBLIC_KEYS`, and `AGENT_AUTO_PROMOTE`. Ensure `BINARY_VERSION` is also mapped under `x-api-env`:

```yaml
x-api-env: &api-env
  BREEZE_VERSION: ${BREEZE_VERSION:?Set BREEZE_VERSION in .env}
  BINARY_VERSION: ${BINARY_VERSION:-}
  BINARY_SOURCE: ${BINARY_SOURCE:-github}
  RELEASE_ARTIFACT_MANIFEST_PUBLIC_KEYS: ${RELEASE_ARTIFACT_MANIFEST_PUBLIC_KEYS:-}
  BINARY_GITHUB_REPOSITORY: ${BINARY_GITHUB_REPOSITORY:-}
```

### 2. Private GHCR Registry Authentication (One-Time)
GHCR requires a **GitHub Personal Access Token (classic)** with the `read:packages` scope:
- Add `ghcr.io` in **Dockhand → Settings → Registries** (Username: `horizontaxaz`, Password: `<CLASSIC_PAT>`).
- If needed on the Docker host directly:
  ```bash
  echo "<CLASSIC_PAT>" | docker login ghcr.io -u horizontaxaz --password-stdin
  ```

### 3. Dockhand Stack Environment Variables
Copy the exact digest-pinned values printed in the GitHub Actions run **Summary**:

```bash
BINARY_SOURCE=local
BINARY_GITHUB_REPOSITORY=horizontaxaz/breeze-signing-doodle
BINARY_VERSION=0.132.0
BREEZE_BINARIES_IMAGE_REF=ghcr.io/horizontaxaz/breeze-signing-doodle-binaries:0.132.0@sha256:<digest-from-run-summary>
RELEASE_ARTIFACT_MANIFEST_PUBLIC_KEYS=<your-44-char-ed25519-public-key>
AGENT_AUTO_PROMOTE=false
```

Redeploy the stack in Dockhand. `breeze-binaries-init` pulls the private GHCR image, writes the signed binaries and manifest pair into the `binaries` volume, and exits `0` before `breeze-api` starts.

---

## 5. Verifying Signatures on Windows

### Inspect an MSI and its embedded `.exe`s without installing
```powershell
$msi = (Resolve-Path .\breeze-*.msi).Path
$out = Join-Path $env:TEMP "breeze-msi-check"
Remove-Item $out -Recurse -Force -ErrorAction SilentlyContinue
Start-Process msiexec.exe -Wait -ArgumentList "/a `"$msi`" /qn TARGETDIR=`"$out`""

@($msi) + (Get-ChildItem $out -Recurse -Filter *.exe | Select-Object -ExpandProperty FullName) | ForEach-Object {
  $sig = Get-AuthenticodeSignature $_
  [PSCustomObject]@{
    File       = Split-Path $_ -Leaf
    Status     = $sig.Status
    Issuer     = $sig.SignerCertificate.Issuer
    Thumbprint = $sig.SignerCertificate.Thumbprint
    Timestamp  = if ($sig.TimeStamperCertificate) { $sig.TimeStamperCertificate.Issuer } else { "NONE" }
  }
} | Format-Table -AutoSize -Wrap
```

### Inspect installed binaries on an endpoint
```powershell
Get-ChildItem "C:\Program Files\Breeze\*.exe" | ForEach-Object {
  $sig = Get-AuthenticodeSignature $_.FullName
  [PSCustomObject]@{
    File       = $_.Name
    Status     = $sig.Status
    Issuer     = $sig.SignerCertificate.Issuer
    Thumbprint = $sig.SignerCertificate.Thumbprint
    Timestamp  = if ($sig.TimeStamperCertificate) { $sig.TimeStamperCertificate.Issuer } else { "NONE" }
  }
} | Format-Table -AutoSize -Wrap
```

Confirm:
- `Status` is `Valid` on all 5 files (`*.msi`, `breeze-agent.exe`, `breeze-backup.exe`, `breeze-user-helper.exe`, `breeze-watchdog.exe`).
- `Issuer` and `Thumbprint` show your MSI certificate (DigiCert) on the `.msi` and your agent certificate (GlobalSign) on all 4 `.exe`s.
- `Timestamp` is populated on all 5 files.

---

## 6. Day-2 Operations

### Signing & Deploying a New Breeze Release
1. Run **Actions → Sign Breeze Release** with:
   - `version`: e.g. `0.133.0` (no leading `v`)
   - `signing-mode`: `azure-key-vault`
   - `msi-signing-policy`: `strict`
   - `platforms`: `windows` (or `all` once macOS signing is configured)
2. Copy the new digest-pinned `BREEZE_BINARIES_IMAGE_REF` and `BINARY_VERSION` from the run **Summary** into your Dockhand stack env vars and redeploy.
3. Test on a single endpoint (either run the downloaded MSI directly with `msiexec /i <file>.msi /qn` or pin a test org via **Settings → Organization → Defaults → Update version targets**).
4. Promote to the fleet once verified (platform admin with MFA):
   ```bash
   curl -X POST "https://<your-breeze-domain>/api/v1/agent-versions/promote" \
     -H "Authorization: Bearer $TOKEN" \
     -H "Content-Type: application/json" \
     -d '{"version": "0.133.0"}'
   ```

### Consolidating Both Certs into One Key Vault
Once the MSI certificate is moved into the same Key Vault as the agent certificate, delete the `AZURE_KEY_VAULT_MSI_URL` GitHub secret. No workflow edits are required — the workflow automatically falls back to `AZURE_KEY_VAULT_URL` while keeping `AZURE_KEY_VAULT_MSI_CERTIFICATE` separate.
