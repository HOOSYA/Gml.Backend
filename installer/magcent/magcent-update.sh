#!/bin/sh
# Обновление панели MAGCENT из своих образов ghcr.io/hoosya/*.
#
#   magcent-update.sh check <тег>        скачать образы и проверить compose, ничего не меняя
#   magcent-update.sh update <тег>       бэкап баз -> переключение -> проверка -> откат при неудаче
#   magcent-update.sh backup             только бэкап баз и настроек
#   magcent-update.sh rollback <папка>   вернуть образы, compose и базы из бэкапа
#
# Не выполняет "docker compose down", не удаляет образы и тома, не трогает сборки клиентов.
set -eu

BASE_DIR="${BASE_DIR:-/srv/gml}"
BACKUP_ROOT="${BACKUP_ROOT:-/root/magcent-backups}"
VOLUME="${VOLUME:-gml-core_gml-system-data}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-180}"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TEMPLATE="${TEMPLATE:-$SCRIPT_DIR/magcent-compose.yml}"
CONTAINERS="gml-web-api gml-web-proxy gml-web-frontend gml-web-skins"

log() { echo "[magcent] $*"; }
die() { echo "[magcent] ОШИБКА: $*" >&2; exit 1; }

compose() { docker compose --project-directory "$BASE_DIR" "$@"; }

preconditions() {
    [ -f "$BASE_DIR/docker-compose.yml" ] || die "нет $BASE_DIR/docker-compose.yml"
    [ -f "$BASE_DIR/.env" ] || die "нет $BASE_DIR/.env"
    [ -f "$BASE_DIR/data/GmlBackend/data.db" ] || die "нет базы data/GmlBackend/data.db"
    docker compose version >/dev/null 2>&1 || die "не работает docker compose"
}

# Свободного места должно хватить на копию базы ядра и запас под новые образы.
check_disk() {
    need=$(( $(du -k "$BASE_DIR/data/GmlBackend/data.db" | cut -f1) * 2 + 3145728 ))
    free=$(df -Pk "$BASE_DIR" | awk 'NR==2 {print $4}')
    [ "$free" -gt "$need" ] || die "мало места: свободно ${free} КБ, нужно ${need} КБ"
}

env_value() { sed -n "s/^$1=//p" "$BASE_DIR/.env" | tr -d '\r' | head -n 1; }

render() {
    case "$1" in
        ''|*[!A-Za-z0-9._-]*) die "некорректный тег: '$1'" ;;
    esac
    [ -f "$TEMPLATE" ] || die "нет шаблона $TEMPLATE"
    sed "s/__TAG__/$1/g" "$TEMPLATE" > "$BASE_DIR/docker-compose.new.yml"
}

fetch_images() {
    render "$1"
    compose -f "$BASE_DIR/docker-compose.new.yml" config -q || die "новый compose не прошёл проверку"
    log "Скачиваю образы с тегом $1 (сервисы продолжают работать)"
    compose -f "$BASE_DIR/docker-compose.new.yml" pull || die "образы не скачались, боевой не изменён"
}

volume_path() {
    path=$(docker volume inspect -f '{{.Mountpoint}}' "$VOLUME") || return 1
    [ -n "$path" ] && [ -d "$path" ] || return 1
    echo "$path"
}

copy_databases() {
    dest=$1
    vol=$2
    mkdir -p "$dest/api-database" "$dest/core" &&
    cp -a "$vol/." "$dest/api-database/" &&
    for f in "$BASE_DIR"/data/GmlBackend/data.db "$BASE_DIR"/data/GmlBackend/data.db-*; do
        [ ! -f "$f" ] || cp -a "$f" "$dest/core/" || return 1
    done &&
    tar -C "$BASE_DIR/data" -cf "$dest/texture-service.tar" TextureService
}

# Создаёт бэкап и записывает его путь в BACKUP_DIR.
backup() {
    BACKUP_DIR="$BACKUP_ROOT/update-$(date +%Y%m%d-%H%M%S)"
    [ ! -e "$BACKUP_DIR" ] || die "папка $BACKUP_DIR уже есть"
    vol=$(volume_path) || die "не найден том $VOLUME"
    umask 077
    mkdir -p "$BACKUP_DIR"
    stamp=${BACKUP_DIR##*/update-}

    cp -a "$BASE_DIR/.env" "$BACKUP_DIR/env"
    cp -a "$BASE_DIR/docker-compose.yml" "$BACKUP_DIR/docker-compose.yml"
    cp -a "$BASE_DIR/docker-compose.yml" "$BACKUP_DIR/docker-compose.rollback.yml"

    # Закрепляем работающие образы отдельными тегами, чтобы их не потерять и не перезаписать.
    for name in $CONTAINERS; do
        ref=$(docker inspect -f '{{.Config.Image}}' "$name") || die "нет контейнера $name"
        id=$(docker inspect -f '{{.Image}}' "$name")
        saved="magcent-rollback/$name:$stamp"
        docker tag "$id" "$saved" || die "не удалось сохранить образ $name"
        sed -i "s#image: *$ref\([[:space:]]*\)\$#image: $saved\1#" "$BACKUP_DIR/docker-compose.rollback.yml"
        grep -q "image: $saved" "$BACKUP_DIR/docker-compose.rollback.yml" || die "не удалось записать образ $name в compose отката"
        echo "$name $ref $id $saved" >> "$BACKUP_DIR/images.txt"
    done

    # Ключ подписи API лежит внутри контейнера и пропал бы вместе с ним.
    mkdir -p "$BACKUP_DIR/keys"
    for key in private.key public.key; do
        docker cp "gml-web-api:/app/$key" "$BACKUP_DIR/keys/$key" || die "не удалось сохранить $key"
        [ -s "$BACKUP_DIR/keys/$key" ] || die "пустой $key"
    done

    log "Останавливаю API и скины на время копирования баз"
    compose stop gml-web-api gml-web-skins
    if copy_databases "$BACKUP_DIR" "$vol"; then ok=1; else ok=0; fi
    compose start gml-web-api gml-web-skins
    [ "$ok" = 1 ] || die "бэкап баз не удался, боевой не изменён"
    touch "$BACKUP_DIR/COMPLETE"
    log "Бэкап: $BACKUP_DIR"
}

http_code() { curl -s -o /dev/null --max-time 5 -w '%{http_code}' "$1" 2>/dev/null || true; }

healthy() {
    port=$(env_value PORT_GML_FRONTEND)
    [ "$(http_code http://127.0.0.1:8082/health)" = 200 ] || return 1
    [ "$(http_code "http://127.0.0.1:$port/health")" = 200 ] || return 1
    case "$(http_code http://127.0.0.1:8081/)" in 2??|3??) ;; *) return 1 ;; esac
    # у сервиса скинов нет корневой страницы: достаточно любого HTTP-ответа
    case "$(http_code http://127.0.0.1:8085/)" in 000|5??|'') return 1 ;; esac
}

wait_healthy() {
    waited=0
    until healthy; do
        [ "$waited" -lt "$HEALTH_TIMEOUT" ] || return 1
        sleep 5
        waited=$((waited + 5))
    done
}

restore() {
    src=$1
    [ -f "$src/COMPLETE" ] || die "$src: бэкап отсутствует или не завершён"
    vol=$(volume_path) || die "не найден том $VOLUME"
    log "Останавливаю сервисы"
    compose stop $CONTAINERS || die "не удалось остановить сервисы"

    # Базы после обновления не выбрасываем: в них могли появиться новые данные.
    kept="$src/replaced-$(date +%Y%m%d-%H%M%S)"
    copy_databases "$kept" "$vol" || die "не удалось сохранить текущие базы, откат прерван"

    rm -f "$BASE_DIR"/data/GmlBackend/data.db-*
    cp -a "$src/core/." "$BASE_DIR/data/GmlBackend/"
    rm -f "$vol"/data.db-*
    cp -a "$src/api-database/." "$vol/"
    tar -C "$BASE_DIR/data" -xf "$src/texture-service.tar"
    cp -a "$src/env" "$BASE_DIR/.env"
    cp -a "$src/docker-compose.rollback.yml" "$BASE_DIR/docker-compose.yml"

    compose up -d || die "не удалось запустить прежнюю версию"
    # Прежний compose ключи не подключает: кладём их обратно в пересозданный контейнер.
    if ! grep -q '/app/private.key' "$BASE_DIR/docker-compose.yml"; then
        for key in private.key public.key; do
            docker cp "$src/keys/$key" "gml-web-api:/app/$key" || log "ключ $key не восстановлен, он в $src/keys"
        done
    fi
    log "Прежняя версия восстановлена. Базы, что были до отката: $kept"
}

update() {
    tag=$1
    preconditions
    check_disk
    fetch_images "$tag"
    backup
    mkdir -p "$BASE_DIR/data/backups" "$BASE_DIR/data/keys" "$BASE_DIR/data/plugins"
    # API работает не от root: папку модулей, созданную сейчас, отдаём ему
    uid=$(env_value UID)
    gid=$(env_value GID)
    if [ -n "$uid" ]; then
        chown "$uid:${gid:-$uid}" "$BASE_DIR/data/plugins" || die "не удалось сменить владельца data/plugins"
    fi
    for key in private.key public.key; do
        [ -s "$BASE_DIR/data/keys/$key" ] || cp -a "$BACKUP_DIR/keys/$key" "$BASE_DIR/data/keys/$key" || die "не удалось положить $key"
    done
    cp "$BASE_DIR/docker-compose.new.yml" "$BASE_DIR/docker-compose.yml"
    log "Переключаю на $tag"
    if compose up -d && wait_healthy; then
        rm -f "$BASE_DIR/docker-compose.new.yml"
        log "Готово. Откат при необходимости: $0 rollback $BACKUP_DIR"
    else
        log "Новая версия не прошла проверку, откатываю"
        compose logs --tail 60 gml-web-api > "$BACKUP_DIR/failed-api.log" 2>&1 || true
        restore "$BACKUP_DIR"
        wait_healthy || die "после отката сервисы не отвечают, смотри docker compose ps"
        die "обновление отменено, журнал: $BACKUP_DIR/failed-api.log"
    fi
}

case "${1:-}" in
    check)    preconditions; check_disk; fetch_images "${2:-}"; rm -f "$BASE_DIR/docker-compose.new.yml"; log "Образы на месте, боевой не изменён" ;;
    update)   update "${2:-}" ;;
    backup)   preconditions; check_disk; backup ;;
    rollback) preconditions; [ -n "${2:-}" ] || die "укажи папку бэкапа"; restore "$2"; wait_healthy || die "сервисы не отвечают" ;;
    *)        echo "Использование: $0 check <тег> | update <тег> | backup | rollback <папка>"; exit 2 ;;
esac
