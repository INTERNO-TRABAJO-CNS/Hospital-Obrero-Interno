#!/usr/bin/env bash
set -euo pipefail
umask 027
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin AWS_DEFAULT_REGION=us-east-2 AWS_PAGER=''
kind=${1:?} uri=${2:?} digest=${3:?}
[[ "$kind" == backend || "$kind" == frontend ]]
[[ "$digest" =~ ^[a-f0-9]{64}$ ]]
exec 9>/run/lock/cns-deploy.lock
flock -n 9
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
aws s3 cp "$uri" "$work/release" --only-show-errors
printf '%s  %s\n' "$digest" "$work/release" | sha256sum -c -

health() {
  local i
  for i in {1..30}; do
    if curl -fsS --max-time 3 http://127.0.0.1:8080/actuator/health | grep -Eq '"status"[[:space:]]*:[[:space:]]*"UP"'; then
      return 0
    fi
    sleep 3
  done
  return 1
}
if [[ "$kind" == backend ]]; then
  app=/opt/cns/backend/cns-backend.jar
  # Flyway runs separately with administrative credentials. Fail closed if migrations change.
  python3 - "$app" "$work/release" <<'PY'
import sys, zipfile

def migrations(path):
    with zipfile.ZipFile(path) as z:
        result = {n: z.read(n) for n in z.namelist() if n.startswith('BOOT-INF/classes/db/migration/') and n.endswith('.sql')}
        if not result or 'Start-Class:' not in z.read('META-INF/MANIFEST.MF').decode():
            raise SystemExit('JAR no valido o sin migraciones')
        return result
if migrations(sys.argv[1]) != migrations(sys.argv[2]):
    raise SystemExit('Migraciones Flyway cambiaron: aplicar y verificar manualmente antes de desplegar.')
PY
  install -o root -g cnsapp -m 640 "$app" "$app.previous"
  install -o root -g cnsapp -m 640 "$work/release" "$app.new"
  mv -f "$app.new" "$app"
  if systemctl restart cns-backend && health; then
    echo 'BACKEND OK'
  else
    echo 'Arranque fallido: restaurando JAR anterior' >&2
    install -o root -g cnsapp -m 640 "$app.previous" "$app.new"
    mv -f "$app.new" "$app"
    systemctl restart cns-backend
    health || echo 'Revisar servicio manualmente' >&2
    exit 1
  fi
else
  root=/var/www/cns-public
  stage=$(mktemp -d /var/www/.cns-stage.XXXXXX)
  trap 'rm -rf "$work" "$stage"' EXIT
  tar -xzf "$work/release" -C "$stage" --no-same-owner --no-same-permissions
  test -s "$stage/index.html"
  test -s "$stage/main.dart.js"
  test -d "$stage/assets"
  chown -R root:www-data "$stage"
  find "$stage" -type d -exec chmod 755 {} +
  find "$stage" -type f -exec chmod 644 {} +
  nginx -t
  backup=$(mktemp -d /var/www/.cns-previous.XXXXXX)
  rmdir "$backup"
  mv "$root" "$backup"
  if mv "$stage" "$root" && curl -fsS --max-time 10 --resolve cns-hospital-obrero.duckdns.org:443:127.0.0.1 https://cns-hospital-obrero.duckdns.org/ -o "$work/index" && cmp -s "$root/index.html" "$work/index"; then
    rm -rf "$backup"
    echo 'FRONTEND OK'
  else
    echo 'Publicacion fallida: restaurando frontend anterior' >&2
    if [[ -e "$root" ]]; then mv "$root" "$work/failed"; fi
    mv "$backup" "$root"
    exit 1
  fi
fi
