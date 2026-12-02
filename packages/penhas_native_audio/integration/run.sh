#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
COMPOSE="$ROOT/packages/penhas_native_audio/integration/compose.yml"
TOKEN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/penhas-audio.XXXXXX")"
trap 'rm -rf "$TOKEN_DIR"' EXIT
# Source is bind-mounted; reuse the image unless dependencies need rebuilding.
docker compose -f "$COMPOSE" up -d --wait
docker compose -f "$COMPOSE" exec -T web python manage.py migrate --noinput
docker compose -f "$COMPOSE" exec -T web python manage.py shell -c '
from core.aws import ensure_media_bucket
from core.aws import s3_client
from django.conf import settings
from users.models import Cliente
from users.auth.jwt_session import create_session, encode_session_jwt
from pathlib import Path
import uuid
ensure_media_bucket()
assert "ministack" in settings.AWS_S3_ENDPOINT_URL
s3_client().put_bucket_versioning(Bucket=settings.AWS_STORAGE_BUCKET_NAME, VersioningConfiguration={"Status": "Enabled"})
user = Cliente.objects.create_user(email=f"native-poc-{uuid.uuid4()}@example.test", password="LocalPoC!123", genero="Feminino", status="active")
session = create_session(user)
path = Path("/tmp/penhas-native-token")
path.write_text(encode_session_jwt(session.id))
path.chmod(0o600)
'
docker compose -f "$COMPOSE" cp web:/tmp/penhas-native-token "$TOKEN_DIR/token"
chmod 600 "$TOKEN_DIR/token"
docker compose -f "$COMPOSE" exec -T web rm /tmp/penhas-native-token
export PENHAS_POC_TOKEN_FILE="$TOKEN_DIR/token"
export PENHAS_POC_ENDPOINT=http://127.0.0.1:18000/me/audios
docker compose -f "$COMPOSE" exec -T -e PENHAS_S3_INTEGRATION=1 web python manage.py test audio.tests media.tests.test_upload_service --noinput --keepdb
swift test --package-path "$ROOT/packages/penhas_native_audio"
"$ROOT/android/gradlew" -p "$ROOT/packages/penhas_native_audio/native_tests/kotlin" test --rerun-tasks --console=plain
