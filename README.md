# NSI AEGIS development package

This snapshot includes the AEGIS identity-registration suite and the original NEXCORE Vision OS v1.0. Treat it as a development build until it passes an end-to-end check on AeroState.

| File | Role |
| --- | --- |
| `aegis_server.lua` | Central registry, credential validation and server administration, v1.7.0 |
| `aegis_admin.lua` | Local credential console, v1.8.0 |
| `aegis_registry.lua` | Registration terminal, v1.7.1 |
| `aegis_citizens.lua` | Application form and credential issuance workflow, v1.7.0 |
| `aegis_crypto.lua` | Encrypted Rednet transport, v1.6.3 |
| `vision` | Original NEXCORE Vision OS v1.0 |
| `ccryptolib/` | Complete CCryptoLib v1.3.1 runtime and MIT license |
| `install.lua` | Downloads and validates the selected profile before staging it |

`originals/` contains byte-for-byte copies of the baseline programs. The AEGIS sources came from the single-player save and Vision OS came from the original chat attachment. For a GitHub development branch, the installer expects the files in this table at the repository root. The separate `originals/` directory is for local comparison.

## HTTP staging

After the files are available on the development branch of `sams930771/NSI-AEGIS`, use its reviewed full commit SHA in both places. Run this on a test computer.

```text
wget run https://raw.githubusercontent.com/sams930771/NSI-AEGIS/<commit>/install.lua <commit> server
```

Use `registry` for the registration terminal, `vision` for the glasses, or `crypto` for the library alone. The installer stages files under `/nsi-aegis-stage/<commit>/<profile>`. The server and registry profiles offer to install at the computer root after staging. Identical files are reused and missing files are copied. If an existing file differs, the package stays staged so you can review the conflict. Startup, databases, PIN files, keys and transport state are preserved.

## Computer IDs

On both test computers, use the same two distinct CraftOS IDs. The defaults are server 4 and registry 5.

```text
set nsi.aegis.server_id 15
set nsi.aegis.registry_id 17
```

The installer detects the local ID, asks for the peer ID and offers to save both. The manual commands above show the current AeroState test pair. Configure the shared test key privately on both test endpoints and retain the existing peripheral assignments from the single-player build. For a separate deployment, use a fresh shared key and keep its transport state separate from the old deployment. The distribution contains source code only.

## Compatibility

The saved baseline had successful encrypted registration and credential checks in the prior chat. Verify registration, NFC issuance, proximity/PIN authentication, heartbeat and credential revocation on the target server using test records. Verify that existing databases remain readable after deployment using copies. Stop the server and run aegis_setup_test.lua to add only missing development records on a disposable test server. The facility record uses the configured registry ID. AEGIS prompts before first-time transport initialization. Use a fresh shared key for that prompt. Existing transport state is checked and preserved. The development configuration and installer still need in-game checks. The original Vision OS has the existing HUD. The registered-civilian green marker was discussed and rendering was proven in the prior chat, but the HUD has no database lookup integration.

CCryptoLib source is pinned to `14489aa1ec408f8a07e1292be5ef91dfe8567c74`. Each bundled file matched its upstream Git blob.
