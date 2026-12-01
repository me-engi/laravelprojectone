#!/usr/bin/env bash
set -euo pipefail


SERVER_USER="${SERVER_USER:-ubuntu}"
SERVER_IP="${SERVER_IP:-202.51.83.191}"
REMOTE_DIR="${REMOTE_DIR:-/home/${SERVER_USER}/laravelprojectone}"
APP_PORT="${APP_PORT:-8000}"
PMA_PORT="${PMA_PORT:-8082}"

if [[ -z "${DEPLOY_PASSWORD:-}" ]]; then
    read -r -s -p "Enter SSH password for ${SERVER_USER}@${SERVER_IP}: " DEPLOY_PASSWORD
    echo
fi

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCHIVE_PATH="/tmp/laravelprojectone_deploy.tar.gz"

echo "==> Packaging project from ${PROJECT_DIR}..."
tar -czf "${ARCHIVE_PATH}" \
    --exclude='.git' \
    --exclude='vendor' \
    --exclude='node_modules' \
    --exclude='.env' \
    --exclude='.phpunit.result.cache' \
    --exclude='storage/logs/*' \
    --exclude='storage/framework/cache/data/*' \
    --exclude='storage/framework/sessions/*' \
    --exclude='storage/framework/views/*' \
    -C "${PROJECT_DIR}" .

echo "==> Uploading and deploying to ${SERVER_USER}@${SERVER_IP}:${REMOTE_DIR}..."
export SERVER_USER SERVER_IP REMOTE_DIR APP_PORT PMA_PORT DEPLOY_PASSWORD ARCHIVE_PATH

python3 - <<'PYEOF'
import os
import shlex
import sys
import paramiko

host = os.environ["SERVER_IP"]
user = os.environ["SERVER_USER"]
password = os.environ["DEPLOY_PASSWORD"]
remote_dir = os.environ["REMOTE_DIR"]
app_port = os.environ["APP_PORT"]
pma_port = os.environ["PMA_PORT"]
archive_path = os.environ["ARCHIVE_PATH"]
remote_archive = "/tmp/laravelprojectone_deploy.tar.gz"

def run_remote(client, cmd, check=True, quiet_log=False):
    if not quiet_log:
        print(f"[remote] $ {cmd}")
    stdin, stdout, stderr = client.exec_command(cmd, get_pty=True)
    out = stdout.read().decode("utf-8", errors="replace")
    err = stderr.read().decode("utf-8", errors="replace")
    code = stdout.channel.recv_exit_status()
    if out.strip():
        print(out.strip())
    if err.strip():
        print(err.strip(), file=sys.stderr)
    if check and code != 0:
        raise RuntimeError(f"Command failed with exit code {code}: {cmd}")
    return code, out

client = paramiko.SSHClient()
client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
client.connect(host, username=user, password=password, timeout=20)

try:
    sftp = client.open_sftp()
    print(f"Uploading {archive_path} -> {remote_archive}...")
    sftp.put(archive_path, remote_archive)
    sftp.close()

    setup_cmds = f"""
set -e
mkdir -p {remote_dir}
tar -xzf {remote_archive} -C {remote_dir}
rm -f {remote_archive}
cd {remote_dir}

# Configure .env if missing, and set APP_URL to the server IP
if [ ! -f .env ]; then
    cp .env.example .env
fi
sed -i "s|^APP_URL=.*|APP_URL=http://{host}:{app_port}|" .env
sed -i "s|^APP_ENV=.*|APP_ENV=production|" .env
sed -i "s|^APP_DEBUG=.*|APP_DEBUG=false|" .env

# Ensure storage & bootstrap/cache permissions
mkdir -p storage/logs storage/framework/cache/data storage/framework/sessions storage/framework/views bootstrap/cache
chmod -R 777 storage bootstrap/cache

# Open firewall ports if UFW is active
if command -v ufw >/dev/null 2>&1; then
    echo '{password}' | sudo -S ufw allow {app_port}/tcp || true
    echo '{password}' | sudo -S ufw allow {pma_port}/tcp || true
fi

# Build and start Docker containers
docker compose up -d --build

# Install Composer dependencies inside container
docker compose exec -T app composer install --no-dev --optimize-autoloader --no-interaction

# Generate APP_KEY if empty
if grep -q "^APP_KEY=$" .env; then
    docker compose exec -T app php artisan key:generate --force
fi

# Wait briefly and run migrations + seeders
docker compose exec -T app php artisan migrate --seed --force
docker compose exec -T app php artisan optimize:clear
docker compose ps
"""
    print("Running remote setup & Docker deployment...")
    run_remote(client, f"bash -lc {shlex.quote(setup_cmds)}", quiet_log=True)
finally:
    client.close()
PYEOF

rm -f "${ARCHIVE_PATH}"

echo "==> Deployment complete!"
echo "    Application: http://${SERVER_IP}:${APP_PORT}"
echo "    phpMyAdmin : http://${SERVER_IP}:${PMA_PORT}"
