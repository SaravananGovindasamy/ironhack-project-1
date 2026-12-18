#!/usr/bin/env bash
# deploy.sh: deploys the voting app on the three servers. Run it from the root of the repository after terraform apply.
#
# What a good deploy script does:
#   - strict mode (set -euo pipefail)
#   - the addresses come from `terraform output`, never typed by hand
#   - the order is: the data machine first, then the worker, then the web machine
#   - a health check after each tier, and a non-zero exit if anything fails
#   - idempotent: running it twice breaks nothing
#
# The application's code is in this repository (vote/, worker/, result/), and every server must run the same code.
set -Eeuo pipefail

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Infrastructure and SSH paths
TERRAFORM_DIR="$PROJECT_ROOT/terraform"
SSH_KEY="$PROJECT_ROOT/votingapp.pem"
KNOWN_HOSTS="$PROJECT_ROOT/.known_hosts"

# Validate required local files
if [[ ! -f "$SSH_KEY" ]]; then
    echo "ERROR: SSH private key not found: $SSH_KEY" >&2
    exit 1
fi

if [[ ! -f "$KNOWN_HOSTS" ]]; then
    echo "ERROR: Known hosts file not found: $KNOWN_HOSTS" >&2
    exit 1
fi

# Load environment variables
set -a
source "$PROJECT_ROOT/.env"
set +a

if [[ -z "${DB_PASSWORD:-}" ]]; then
    echo "ERROR: DB_PASSWORD is missing or empty." >&2
    exit 1
fi

# Retrieve infrastructure details
DATA_IP="$(terraform -chdir="$TERRAFORM_DIR" output -raw data_server_private_ip)"
WORKER_IP="$(terraform -chdir="$TERRAFORM_DIR" output -raw worker_server_private_ip)"
WEB_IP="$(terraform -chdir="$TERRAFORM_DIR" output -raw web_server_public_ip)"

# Create temporary files
SSH_CONFIG="$(mktemp)"
DB_SQL_FILE="$(mktemp)"
WORKER_ENV_FILE="$(mktemp)"
VOTE_ENV_FILE="$(mktemp)"
RESULT_ENV_FILE="$(mktemp)"

# Remove temporary configuration when the script exits.
trap 'rm -f "$SSH_CONFIG" "$DB_SQL_FILE" "$WORKER_ENV_FILE" "$VOTE_ENV_FILE" "$RESULT_ENV_FILE"' EXIT

cat > "$SSH_CONFIG" <<EOF
Host votingapp-*
    User ubuntu
    IdentityFile $SSH_KEY
    IdentitiesOnly yes
    UserKnownHostsFile $KNOWN_HOSTS
    StrictHostKeyChecking accept-new
    ServerAliveInterval 15
    ServerAliveCountMax 3
    ConnectTimeout 10
    BatchMode yes

Host votingapp-web
    HostName $WEB_IP

Host votingapp-worker
    HostName $WORKER_IP
    ProxyJump votingapp-web

Host votingapp-data
    HostName $DATA_IP
    ProxyJump votingapp-web
EOF

chmod 600 "$SSH_CONFIG" "$DB_SQL_FILE" "$WORKER_ENV_FILE" "$VOTE_ENV_FILE" "$RESULT_ENV_FILE"

# Escape single quotes for SQL string literals.
SQL_PASSWORD=${DB_PASSWORD//\'/\'\'}

cat > "$DB_SQL_FILE" <<SQL
SELECT 'CREATE ROLE voting_app LOGIN NOSUPERUSER'
WHERE NOT EXISTS (
    SELECT 1 FROM pg_roles WHERE rolname = 'voting_app'
) \gexec

ALTER ROLE voting_app
    WITH LOGIN NOSUPERUSER PASSWORD '$SQL_PASSWORD';

SELECT 'CREATE DATABASE voting OWNER voting_app'
WHERE NOT EXISTS (
    SELECT 1 FROM pg_database WHERE datname = 'voting'
) \gexec

ALTER DATABASE voting OWNER TO voting_app;
SQL

# Test SSH connectivity
ssh -F "$SSH_CONFIG" votingapp-data 'true'
ssh -F "$SSH_CONFIG" votingapp-worker 'true'
ssh -F "$SSH_CONFIG" votingapp-web 'true'

# Deploying the voting app in three stages: data server, worker server, and web server.

# Stage 1: Data server
ssh -F "$SSH_CONFIG" votingapp-data 'bash -s' <<'REMOTE'
set -Eeuo pipefail

sudo apt-get update
sudo apt-get install -y redis-server postgresql postgresql-contrib

sudo systemctl enable --now redis-server
sudo systemctl enable --now postgresql

sudo systemctl is-active --quiet redis-server
sudo systemctl is-active --quiet postgresql
REMOTE

ssh -F "$SSH_CONFIG" votingapp-data 'bash -s' <<REMOTE
set -Eeuo pipefail

REDIS_CONF="/etc/redis/redis.conf"
DATA_IP="$DATA_IP"
TMP_CONF="\$(mktemp)"

trap 'rm -f "\$TMP_CONF"' EXIT

sudo cat "\$REDIS_CONF" > "\$TMP_CONF"

# Remove existing active bind and protected-mode directives.
sed -i -E \
    '/^[[:space:]]*bind[[:space:]]/d; /^[[:space:]]*protected-mode[[:space:]]/d' \
    "\$TMP_CONF"

printf 'bind 127.0.0.1 ::1 %s\\nprotected-mode no' "\$DATA_IP" >> "\$TMP_CONF"

if ! sudo cmp -s "\$TMP_CONF" "\$REDIS_CONF"; then
    if ! sudo test -f "\$REDIS_CONF.bak"; then
        sudo cp -a "\$REDIS_CONF" "\$REDIS_CONF.bak"
    fi

    sudo install -o root -g root -m 644 "\$TMP_CONF" "\$REDIS_CONF"

    sudo systemctl restart redis-server
fi

sudo systemctl is-active --quiet redis-server
redis-cli ping | grep -Fxq PONG
REMOTE

ssh -F "$SSH_CONFIG" votingapp-data 'bash -s' <<REMOTE
set -Eeuo pipefail

PG_VERSION="\$(sudo pg_lsclusters --no-header | awk '\$2 == "main" {print \$1; exit}')"

if [[ -z "\$PG_VERSION" ]]; then
    echo "ERROR: PostgreSQL main cluster not found." >&2
    exit 1
fi

PG_CONF="/etc/postgresql/\$PG_VERSION/main/postgresql.conf"
PG_HBA="/etc/postgresql/\$PG_VERSION/main/pg_hba.conf"
DATA_IP="$DATA_IP"

DESIRED_LISTEN="listen_addresses = '127.0.0.1,\$DATA_IP'"

TMP_CONF="\$(mktemp)"
trap 'rm -f "\$TMP_CONF"' EXIT

sudo cat "\$PG_CONF" > "\$TMP_CONF"

sed -i -E \
    "s|^[[:space:]]*#?[[:space:]]*listen_addresses[[:space:]]*=.*|\$DESIRED_LISTEN|" \
    "\$TMP_CONF"

PG_RESTART_REQUIRED=false
PG_RELOAD_REQUIRED=false

if ! sudo cmp -s "\$TMP_CONF" "\$PG_CONF"; then
    if ! sudo test -f "\$PG_CONF.bak"; then
        sudo cp -a "\$PG_CONF" "\$PG_CONF.bak"
    fi

    sudo install -o root -g root -m 644 "\$TMP_CONF" "\$PG_CONF"
    PG_RESTART_REQUIRED=true
fi

PG_HBA_RULE="host all all 10.15.0.0/16 scram-sha-256"

if ! sudo awk '{\$1=\$1} 1' "\$PG_HBA" | grep -Fxq "\$PG_HBA_RULE"; then
    if ! sudo test -f "\$PG_HBA.bak"; then
        sudo cp -a "\$PG_HBA" "\$PG_HBA.bak"
    fi

    echo "\$PG_HBA_RULE" | sudo tee -a "\$PG_HBA" > /dev/null
    PG_RELOAD_REQUIRED=true
fi

if [[ "\$PG_RESTART_REQUIRED" == true ]]; then
    sudo systemctl restart postgresql
elif [[ "\$PG_RELOAD_REQUIRED" == true ]]; then
    sudo systemctl reload postgresql
fi

sudo systemctl is-active --quiet postgresql

if ! sudo pg_lsclusters --no-header | grep -qE "^\$PG_VERSION[[:space:]]+main[[:space:]]+5432[[:space:]]+online"; then
    echo "ERROR: PostgreSQL main cluster is not online." >&2
    exit 1
fi
REMOTE

REMOTE_SQL="/tmp/voting-app-db-setup-$$.sql"

ssh -F "$SSH_CONFIG" votingapp-data \
    "umask 077; cat > '$REMOTE_SQL'" < "$DB_SQL_FILE"

ssh -F "$SSH_CONFIG" votingapp-data \
    "bash -s -- '$REMOTE_SQL'" <<'REMOTE'
set -Eeuo pipefail

REMOTE_SQL="$1"
PG_SQL="/var/lib/postgresql/voting-app-db-setup-$$.sql"

trap 'sudo rm -f "$REMOTE_SQL" "$PG_SQL"' EXIT

sudo install -o postgres -g postgres -m 600 \
    "$REMOTE_SQL" "$PG_SQL"

sudo -u postgres psql \
    -v ON_ERROR_STOP=1 \
    -f "$PG_SQL"

sudo -u postgres psql \
    -v ON_ERROR_STOP=1 \
    -tAc "
        SELECT
            EXISTS (
                SELECT 1 FROM pg_roles
                WHERE rolname = 'voting_app'
            )
            AND
            EXISTS (
                SELECT 1 FROM pg_database d
                JOIN pg_roles r ON r.oid = d.datdba
                WHERE d.datname = 'voting'
                  AND r.rolname = 'voting_app'
            );
    " | grep -Fxq t
REMOTE

# Stage 2: Worker server
ssh -F "$SSH_CONFIG" votingapp-worker 'bash -s' <<'REMOTE'
set -Eeuo pipefail

sudo apt-get update
sudo apt-get install -y dotnet-runtime-10.0

dotnet --list-runtimes | grep -q '^Microsoft.NETCore.App 10\.'
REMOTE

ssh -F "$SSH_CONFIG" votingapp-worker 'bash -s' <<'REMOTE'
set -Eeuo pipefail

if ! id worker >/dev/null 2>&1; then
    sudo useradd \
        --system \
        --no-create-home \
        --shell /usr/sbin/nologin \
        worker
fi

sudo install -d -o worker -g worker -m 755 /opt/voting-app/worker

# Verify directory ownership and permissions.
sudo test "$(stat -c '%U:%G:%a' /opt/voting-app/worker)" = "worker:worker:755"
REMOTE

# Publish the worker application and transfer it to the worker server.
dotnet publish "$PROJECT_ROOT/worker/Worker.csproj" \
    --configuration Release \
    --runtime linux-x64 \
    --self-contained false \
    --output "$PROJECT_ROOT/worker/publish"

if [[ ! -s "$PROJECT_ROOT/worker/publish/Worker.dll" ]]; then
    echo "ERROR: Worker.dll was not generated." >&2
    exit 1
fi

tar -C "$PROJECT_ROOT/worker/publish" -czf - . \
    | ssh -F "$SSH_CONFIG" votingapp-worker \
        'sudo tar -xzf - -C /opt/voting-app/worker'

ssh -F "$SSH_CONFIG" votingapp-worker 'bash -s' <<'REMOTE'
set -Eeuo pipefail

sudo chown -R worker:worker /opt/voting-app/worker

sudo test -s /opt/voting-app/worker/Worker.dll
sudo test -s /opt/voting-app/worker/Worker.runtimeconfig.json
REMOTE

cat > "$WORKER_ENV_FILE" <<EOF
DB_HOST=$DATA_IP
DB_USERNAME=voting_app
DB_PASSWORD="$DB_PASSWORD"
DB_NAME=voting
REDIS_HOST=$DATA_IP
VOTING_MODE=every-click
EOF

ssh -F "$SSH_CONFIG" votingapp-worker \
    'sudo install -d -o root -g worker -m 750 /etc/voting-app'

ssh -F "$SSH_CONFIG" votingapp-worker \
    'umask 077; cat > /tmp/worker.env' < "$WORKER_ENV_FILE"

ssh -F "$SSH_CONFIG" votingapp-worker 'bash -s' <<'REMOTE'
set -Eeuo pipefail

sudo install \
    -o root \
    -g worker \
    -m 640 \
    /tmp/worker.env \
    /etc/voting-app/worker.env

rm -f /tmp/worker.env

sudo test "$(sudo stat -c '%U:%G:%a' /etc/voting-app/worker.env)" = "root:worker:640"
REMOTE

rm -f "$WORKER_ENV_FILE"

ssh -F "$SSH_CONFIG" votingapp-worker \
    'cat > /tmp/worker.service' \
    < "$PROJECT_ROOT/systemd/worker.service"

ssh -F "$SSH_CONFIG" votingapp-worker 'bash -s' <<'REMOTE'
set -Eeuo pipefail

SERVICE_FILE="/etc/systemd/system/worker.service"

if [[ ! -f "$SERVICE_FILE" ]] || ! sudo cmp -s /tmp/worker.service "$SERVICE_FILE"; then
    sudo install -o root -g root -m 644 \
        /tmp/worker.service "$SERVICE_FILE"

    sudo systemctl daemon-reload
fi

rm -f /tmp/worker.service

sudo systemctl enable worker

# Restart so newly deployed application files and environment settings take effect.
sudo systemctl restart worker
REMOTE

ssh -F "$SSH_CONFIG" votingapp-worker \
    "bash -s -- '$DATA_IP'" <<'REMOTE'
set -Eeuo pipefail

DATA_IP="$1"

sudo systemctl is-active --quiet worker

MAIN_PID="$(sudo systemctl show worker --property=MainPID --value)"

if [[ "$MAIN_PID" == "0" ]] || ! sudo kill -0 "$MAIN_PID" 2>/dev/null; then
    echo "ERROR: Worker process is not running." >&2
    exit 1
fi

# Redis connectivity
if ! timeout 5 bash -c "echo > /dev/tcp/$DATA_IP/6379"; then
    echo "ERROR: Cannot connect to Redis." >&2
    exit 1
fi

# PostgreSQL connectivity
if ! timeout 5 bash -c "echo > /dev/tcp/$DATA_IP/5432"; then
    echo "ERROR: Cannot connect to PostgreSQL." >&2
    exit 1
fi
REMOTE

# Stage 3: Web server
ssh -F "$SSH_CONFIG" votingapp-web 'bash -s' <<'REMOTE'
set -Eeuo pipefail

sudo apt-get update

sudo apt-get install -y \
    python3 \
    python3-venv \
    python3-pip \
    python3-dev \
    build-essential \
    curl

python3 --version
python3 -m pip --version
REMOTE

ssh -F "$SSH_CONFIG" votingapp-web 'bash -s' <<'REMOTE'
set -Eeuo pipefail

curl -fsSL https://deb.nodesource.com/setup_26.x | sudo -E bash -

sudo apt-get update
sudo apt-get install -y nodejs

NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]')"

if [[ "$NODE_MAJOR" != "26" ]]; then
    echo "ERROR: Node.js 26 installation failed." >&2
    exit 1
fi

npm --version
REMOTE

ssh -F "$SSH_CONFIG" votingapp-web 'bash -s' <<'REMOTE'
set -Eeuo pipefail

# Create service users if they do not already exist.
if ! id vote >/dev/null 2>&1; then
    sudo useradd \
        --system \
        --no-create-home \
        --shell /usr/sbin/nologin \
        vote
fi

if ! id result >/dev/null 2>&1; then
    sudo useradd \
        --system \
        --no-create-home \
        --shell /usr/sbin/nologin \
        result
fi

# Application directories.
sudo install -d -o vote -g vote -m 755 /opt/voting-app/vote
sudo install -d -o result -g result -m 755 /opt/voting-app/result

# Application data directories.
sudo install -d -o vote -g vote -m 750 /var/lib/vote
sudo install -d -o result -g result -m 750 /var/lib/result

# Shared configuration directory.
sudo install -d -o root -g root -m 755 /etc/voting-app

# Verify ownership and permissions.
[[ "$(stat -c '%U:%G:%a' /opt/voting-app/vote)" == "vote:vote:755" ]]
[[ "$(stat -c '%U:%G:%a' /opt/voting-app/result)" == "result:result:755" ]]
[[ "$(stat -c '%U:%G:%a' /var/lib/vote)" == "vote:vote:750" ]]
[[ "$(stat -c '%U:%G:%a' /var/lib/result)" == "result:result:750" ]]
[[ "$(stat -c '%U:%G:%a' /etc/voting-app)" == "root:root:755" ]]

id vote >/dev/null
id result >/dev/null
REMOTE

# Start both transfers in parallel.
tar -C "$PROJECT_ROOT/vote" -czf - . \
    | ssh -F "$SSH_CONFIG" votingapp-web \
        'sudo tar -xzf - -C /opt/voting-app/vote' &

VOTE_TRANSFER_PID=$!

tar -C "$PROJECT_ROOT/result" \
    --exclude=node_modules \
    -czf - . \
    | ssh -F "$SSH_CONFIG" votingapp-web \
        'sudo tar -xzf - -C /opt/voting-app/result' &

RESULT_TRANSFER_PID=$!

# Wait for both transfers and fail if either fails.
wait "$VOTE_TRANSFER_PID"
wait "$RESULT_TRANSFER_PID"

# Correct ownership and verify transferred files.
ssh -F "$SSH_CONFIG" votingapp-web 'bash -s' <<'REMOTE'
set -Eeuo pipefail

sudo chown -R vote:vote /opt/voting-app/vote
sudo chown -R result:result /opt/voting-app/result

sudo test -s /opt/voting-app/vote/requirements.txt
sudo test -s /opt/voting-app/result/package.json
REMOTE

ssh -F "$SSH_CONFIG" votingapp-web 'bash -s' <<'REMOTE'
set -Eeuo pipefail

VENV_DIR="/opt/voting-app/venv"

# Create the virtual environment only if missing.
if [[ ! -x "$VENV_DIR/bin/python" ]]; then
    sudo python3 -m venv "$VENV_DIR"
fi

sudo "$VENV_DIR/bin/pip" install \
    -r /opt/voting-app/vote/requirements.txt

sudo "$VENV_DIR/bin/pip" check
REMOTE

ssh -F "$SSH_CONFIG" votingapp-web 'bash -s' <<'REMOTE'
set -Eeuo pipefail

sudo -u result env HOME=/var/lib/result bash -s <<'APP'
set -Eeuo pipefail

cd /opt/voting-app/result

# Calculate a fingerprint of the dependency definitions.
DEPENDENCY_HASH="$(
    sha256sum package.json package-lock.json |
    sha256sum |
    awk '{print $1}'
)"

INSTALLED_HASH=""

if [[ -f .npm-dependencies.sha256 ]]; then
    INSTALLED_HASH="$(cat .npm-dependencies.sha256)"
fi

# Install dependencies only when required.
if [[ ! -d node_modules ]] ||
   [[ "$DEPENDENCY_HASH" != "$INSTALLED_HASH" ]]; then

    npm ci --omit=dev

    # Record the successful installation.
    printf '%s\n' "$DEPENDENCY_HASH" > .npm-dependencies.sha256
fi

# Verify installed dependencies.
npm list --omit=dev --depth=0

APP
REMOTE

cat > "$VOTE_ENV_FILE" <<EOF
REDIS_HOST=$DATA_IP
REDIS_PORT=6379
EOF

cat > "$RESULT_ENV_FILE" <<EOF
PORT=8080
PG_HOST=$DATA_IP
PG_PORT=5432
PG_USER=voting_app
PG_PASSWORD="$DB_PASSWORD"
PG_DATABASE=voting
EOF

# Transfer both files.
ssh -F "$SSH_CONFIG" votingapp-web \
    'umask 077; cat > /tmp/vote.env' < "$VOTE_ENV_FILE"

ssh -F "$SSH_CONFIG" votingapp-web \
    'umask 077; cat > /tmp/result.env' < "$RESULT_ENV_FILE"

# Transfer both service definitions.
ssh -F "$SSH_CONFIG" votingapp-web \
    'cat > /tmp/vote.service' < "$PROJECT_ROOT/systemd/vote.service"

ssh -F "$SSH_CONFIG" votingapp-web \
    'cat > /tmp/result.service' < "$PROJECT_ROOT/systemd/result.service"

ssh -F "$SSH_CONFIG" votingapp-web 'bash -s' <<'REMOTE'
set -Eeuo pipefail

VOTE_CHANGED=false
RESULT_CHANGED=false
UNIT_CHANGED=false

# Compare and install Vote environment file.
if [[ ! -f /etc/voting-app/vote.env ]] ||
   ! sudo cmp -s /tmp/vote.env /etc/voting-app/vote.env; then

    sudo install -o root -g vote -m 640 \
        /tmp/vote.env /etc/voting-app/vote.env

    VOTE_CHANGED=true
fi

# Compare and install Result environment file.
if [[ ! -f /etc/voting-app/result.env ]] ||
   ! sudo cmp -s /tmp/result.env /etc/voting-app/result.env; then

    sudo install -o root -g result -m 640 \
        /tmp/result.env /etc/voting-app/result.env

    RESULT_CHANGED=true
fi

# Compare and install systemd unit files.
for SERVICE in vote result; do
    SOURCE="/tmp/${SERVICE}.service"
    DESTINATION="/etc/systemd/system/${SERVICE}.service"

    if [[ ! -f "$DESTINATION" ]] ||
       ! sudo cmp -s "$SOURCE" "$DESTINATION"; then

        sudo install -o root -g root -m 644 \
            "$SOURCE" "$DESTINATION"

        UNIT_CHANGED=true

        if [[ "$SERVICE" == "vote" ]]; then
            VOTE_CHANGED=true
        else
            RESULT_CHANGED=true
        fi
    fi
done

# Remove temporary files.
rm -f \
    /tmp/vote.env \
    /tmp/result.env \
    /tmp/vote.service \
    /tmp/result.service

# Reload systemd only when a unit file has changed.
if [[ "$UNIT_CHANGED" == true ]]; then
    sudo systemctl daemon-reload
fi

# Enable services.
sudo systemctl enable vote result

# Start or restart only when necessary.
if [[ "$VOTE_CHANGED" == true ]]; then
    sudo systemctl restart vote
else
    sudo systemctl start vote
fi

if [[ "$RESULT_CHANGED" == true ]]; then
    sudo systemctl restart result
else
    sudo systemctl start result
fi

# Verify both services.
sudo systemctl is-active --quiet vote
sudo systemctl is-active --quiet result

# Verify environment file permissions.
[[ "$(sudo stat -c '%U:%G:%a' /etc/voting-app/vote.env)" == "root:vote:640" ]]
[[ "$(sudo stat -c '%U:%G:%a' /etc/voting-app/result.env)" == "root:result:640" ]]

REMOTE

# Remove local temporary environment files.
rm -f "$VOTE_ENV_FILE" "$RESULT_ENV_FILE"

ssh -F "$SSH_CONFIG" votingapp-web 'bash -s' <<'REMOTE'
set -Eeuo pipefail

# Vote application
curl -fsS -o /dev/null http://127.0.0.1/

# Result application
curl -fsS -o /dev/null http://127.0.0.1:8080/

# Systemd services
sudo systemctl is-active --quiet vote
sudo systemctl is-active --quiet result
REMOTE
