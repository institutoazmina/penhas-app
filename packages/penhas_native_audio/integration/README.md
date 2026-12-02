# Native audio integration stack

From the repository root, set a local database password before any Compose
command. Both the backend and database consume the same required variable;
there is no checked-in password or fallback.

```sh
export PENHAS_POC_POSTGRES_PASSWORD="$(openssl rand -hex 24)"
export PENHAS_BACKEND_DIR="/absolute/path/to/penhas-backend-py"
docker compose -f packages/penhas_native_audio/integration/compose.yml up -d
```

Keep the exported password for subsequent commands in this shell. If reusing
an already initialized database, provide its existing password: changing the
variable does not rotate the database's stored password. Do not commit passwords.

The stack binds its published ports to loopback and uses local object-storage
and application-secret fixtures; it is not a production deployment.

The Swift integration tests require a provisioned backend token file and endpoint:

```sh
export PENHAS_POC_TOKEN_FILE="/absolute/path/to/local-token-file"
export PENHAS_POC_ENDPOINT="http://127.0.0.1:18000/me/audios"
swift test --package-path packages/penhas_native_audio
```

Without these two test variables, backend integration tests skip; native unit
tests still run. See [security review](SECURITY_REVIEW.md) for the intentional
background Keychain access policy.
