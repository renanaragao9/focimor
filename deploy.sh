#!/usr/bin/env bash
set -Eeuo pipefail

APP_DIR=/var/www/focimor
BRANCH=main
APP_USER=ubuntu
NGINX_SITE=/etc/nginx/sites-available/focimor-api
SUPERVISOR_DIR=/etc/supervisor/conf.d
BACKUP_DIR=/var/backups/server-config/$(date +%F)

exec 9>/run/lock/focimor-deploy.lock
flock -n 9 || { echo 'Deploy already running.' >&2; exit 1; }

as_app() {
    if [ "$(id -un)" = "$APP_USER" ]; then
        "$@"
    else
        sudo -u "$APP_USER" -H "$@"
    fi
}

update_nginx() {
    local source="$APP_DIR/deploy/nginx/focimor-api.conf" previous

    if sudo cmp -s "$source" "$NGINX_SITE"; then
        return
    fi

    previous=$(mktemp)
    sudo cp "$NGINX_SITE" "$previous"
    sudo install -d -m 700 "$BACKUP_DIR"
    sudo cp -a "$NGINX_SITE" "$BACKUP_DIR/focimor-api.$(date +%H%M%S)"
    sudo install -m 644 "$source" "$NGINX_SITE"

    if ! sudo nginx -t; then
        sudo install -m 644 "$previous" "$NGINX_SITE"
        sudo rm -f "$previous"
        echo '[deploy] invalid nginx config, previous version restored' >&2
        return 1
    fi

    sudo rm -f "$previous"
    sudo systemctl reload nginx
}

update_supervisor() {
    if ! command -v supervisorctl >/dev/null; then
        sudo apt-get update -qq || echo '[deploy] apt update failed, using the current package list' >&2
        sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq supervisor
    fi

    sudo systemctl enable --now supervisor
    sudo install -m 644 "$APP_DIR/deploy/supervisor/focimor-queue.conf" "$SUPERVISOR_DIR/"
    sudo supervisorctl reread
    sudo supervisorctl update focimor-queue
    sudo supervisorctl restart focimor-queue
    sudo supervisorctl status focimor-queue
}

cd "$APP_DIR"

echo '[deploy] syncing code'
as_app git fetch --prune origin "$BRANCH"
as_app git reset --hard "origin/$BRANCH"
as_app git clean -fd -e deploy.sh -e backend/.env -e 'backend/.env.*'
as_app git pull --ff-only origin "$BRANCH"

cd backend

echo '[deploy] installing PHP dependencies'
as_app composer install --no-dev --no-interaction --prefer-dist --optimize-autoloader

echo '[deploy] updating database'
as_app php artisan migrate --force
as_app php artisan db:seed --force

echo '[deploy] clearing Laravel cache'
as_app php artisan optimize:clear

echo '[deploy] caching Laravel config, routes, events and views'
as_app php artisan optimize

echo '[deploy] fixing Laravel writable directories'
sudo chown -R "$APP_USER":www-data storage bootstrap/cache
sudo find storage bootstrap/cache -type d -exec chmod 2775 {} +
sudo find storage bootstrap/cache -type f -exec chmod 664 {} +
sudo chgrp www-data .env
sudo chmod 640 .env

echo '[deploy] reloading PHP-FPM'
sudo systemctl reload php8.4-fpm
sudo systemctl is-active --quiet php8.4-fpm

echo '[deploy] updating nginx'
update_nginx

echo '[deploy] updating Supervisor and restarting the queue'
update_supervisor

echo '[deploy] completed'
