# legacy/

End-of-life installers kept for existing clusters only. Nothing here is maintained,
tested, or supported. Use `scripts/install-rhoai-36.sh` (recommended) or
`scripts/install-rhoai-35.sh` (EUS) for new installs.

| Version | End of life | Status in this toolkit |
|---|---|---|
| RHOAI 3.4 | 2026-11-16 | `legacy/scripts/install-rhoai-34.sh` (unsupported) |
| RHOAI 3.3 | 2026-10-05 | Removed. `install rhoai-33` prints an EOL message and exits 1 |

## RHOAI 3.4 installer

```bash
# Shows an EOL banner; requires --i-know-eol (or an interactive y/N confirmation)
./legacy/scripts/install-rhoai-34.sh --i-know-eol [OPTIONS]
./rhoai-toolkit.sh install rhoai-34 --i-know-eol [OPTIONS]
```

The script resolves `lib/` and `lib/manifests/` from the repository root (two levels up),
so run it from a full checkout. It still uses these shared files:

- `lib/manifests/rhoai/datasciencecluster-v3-34.yaml`
- `lib/manifests/rhcl/rhcl-operator-34.yaml`
- `scripts/setup-maas.sh --rhoai-version 3.4`

There is no `make setup-rhoai-34` target.
