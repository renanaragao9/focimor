#!/usr/bin/env bash
set -Eeuo pipefail

APP_DIR=/var/www/focimor
BRANCH=main
APP_USER=ubuntu
NGINX_SITE=/etc/nginx/sites-available/focimor-api
SUPERVISOR_DIR=/etc/supervisor/conf.d
BACKUP_DIR=/var/backups/server-config/$(date +%F)
BUILD_PREFIX=/var/www/.focimor-build
BUILD_DIR=
RELEASE=
PREVIOUS_RELEASE=
SWITCHING=

exec 9>/run/lock/focimor-deploy.lock
flock -n 9 || { echo '[deploy] já existe um deploy deste projeto em andamento' >&2; exit 1; }

as_app() {
    if [ "$(id -un)" = "$APP_USER" ]; then
        "$@"
    else
        sudo -u "$APP_USER" -H "$@"
    fi
}

restore_previous_release() {
    echo '[deploy] a troca falhou, voltando o código e os pacotes anteriores' >&2
    as_app git -C "$APP_DIR" reset --hard "$PREVIOUS_RELEASE"

    if [ -d "$BUILD_DIR/previous-vendor" ]; then
        as_app rm -rf "$APP_DIR/backend/vendor"
        as_app mv "$BUILD_DIR/previous-vendor" "$APP_DIR/backend/vendor"
    fi

    sudo systemctl reload php8.4-fpm
}

cleanup() {
    if [ -n "$SWITCHING" ]; then
        restore_previous_release
    fi

    if [ -n "$BUILD_DIR" ]; then
        as_app rm -rf "$BUILD_DIR"
    fi
}

copy_packages() {
    local source=backend/vendor target="$BUILD_DIR/backend/vendor" item

    as_app cp -al "$source" "$target"

    for item in autoload.php bin composer; do
        if [ -e "$source/$item" ]; then
            as_app rm -rf "$target/$item"
            as_app cp -a "$source/$item" "$target/$item"
        fi
    done
}

build_packages() {
    as_app find "$(dirname "$BUILD_PREFIX")" -maxdepth 1 -name "$(basename "$BUILD_PREFIX").*" -exec rm -rf {} +
    BUILD_DIR=$(as_app mktemp -d "$BUILD_PREFIX.XXXXXX")
    as_app git archive "$RELEASE" backend | as_app tar -x -C "$BUILD_DIR"

    if [ -d backend/vendor ]; then
        copy_packages
    fi

    as_app composer install --working-dir="$BUILD_DIR/backend" --no-dev --no-interaction --prefer-dist --optimize-autoloader --no-scripts
}

activate_release() {
    PREVIOUS_RELEASE=$(as_app git rev-parse HEAD)
    SWITCHING=1
    as_app env BUILD_DIR="$BUILD_DIR" RELEASE="$RELEASE" bash -Eeuo pipefail -c '
        git reset --hard "$RELEASE"

        if [ -d backend/vendor ]; then
            mv backend/vendor "$BUILD_DIR/previous-vendor"
        fi

        mv "$BUILD_DIR/backend/vendor" backend/vendor
        rm -f backend/bootstrap/cache/*.php
    '
    SWITCHING=
    sudo systemctl reload php8.4-fpm
    as_app git clean -fd -e backend/.env -e 'backend/.env.*'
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
        echo '[deploy] configuração do nginx inválida, versão anterior restaurada' >&2
        return 1
    fi

    sudo rm -f "$previous"
    sudo systemctl reload nginx
}

update_supervisor() {
    if ! command -v supervisorctl >/dev/null; then
        sudo apt-get update -qq || echo '[deploy] a lista de pacotes do apt não atualizou, usando a que já existe' >&2
        sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq supervisor
    fi

    sudo systemctl enable --now supervisor
    sudo install -m 644 "$APP_DIR/deploy/supervisor/focimor-queue.conf" "$SUPERVISOR_DIR/"
    sudo supervisorctl reread
    sudo supervisorctl update focimor-queue
    sudo supervisorctl restart focimor-queue
    sudo supervisorctl status focimor-queue
}

trap cleanup EXIT

cd "$APP_DIR"

echo '[deploy] baixando o código do GitHub'
as_app git fetch --prune origin "$BRANCH"
RELEASE=$(as_app git rev-parse "origin/$BRANCH")

echo '[deploy] montando os pacotes PHP em uma pasta à parte'
build_packages

echo '[deploy] trocando o código e os pacotes'
activate_release

cd backend

echo '[deploy] rodando os scripts dos pacotes'
as_app composer run-script --no-dev post-autoload-dump

echo '[deploy] atualizando o banco de dados'
as_app php artisan migrate --force
as_app php artisan db:seed --force

echo '[deploy] limpando o cache do Laravel'
as_app php artisan optimize:clear

echo '[deploy] gerando o cache de configuração, rotas, eventos e views'
as_app php artisan optimize

echo '[deploy] ajustando as permissões das pastas do Laravel'
sudo chown -R "$APP_USER":www-data storage bootstrap/cache
sudo find storage bootstrap/cache -type d -exec chmod 2775 {} +
sudo find storage bootstrap/cache -type f -exec chmod 664 {} +
sudo chgrp www-data .env
sudo chmod 640 .env

echo '[deploy] recarregando o PHP-FPM'
sudo systemctl reload php8.4-fpm
sudo systemctl is-active --quiet php8.4-fpm

echo '[deploy] atualizando o nginx'
update_nginx

echo '[deploy] atualizando o Supervisor e reiniciando a fila'
update_supervisor

echo '[deploy] concluído'
