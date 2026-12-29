#!/usr/bin/env bash
set -Eeuo pipefail

die() {
  printf 'deploy-blog: %s\n' "$*" >&2
  exit 1
}

if [[ $# -ne 1 ]]; then
  die 'usage: deploy-blog.sh <ghcr-image-reference>'
fi

new_image=$1

: "${SSH_TARGET:?set SSH_TARGET to user@host}"
: "${REMOTE_INFRA_DIR:?set REMOTE_INFRA_DIR to the Infra directory on the VPS}"

[[ "$SSH_TARGET" =~ ^[A-Za-z0-9._@-]+$ ]] \
  || die 'SSH_TARGET contains unsupported characters'
[[ "$REMOTE_INFRA_DIR" =~ ^/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] \
  || die 'REMOTE_INFRA_DIR must be a specific absolute path with valid components'
[[ ! "$REMOTE_INFRA_DIR" =~ (^|/)\.\.?(/|$) ]] \
  || die 'REMOTE_INFRA_DIR cannot contain . or .. path components'
[[ "$new_image" =~ ^ghcr\.io/fernandesenzo/blog:sha-[0-9a-f]{40}$ ]] \
  || die 'image must be ghcr.io/fernandesenzo/blog:sha-<40-character-commit-sha>'

ssh "$SSH_TARGET" \
  "REMOTE_INFRA_DIR='$REMOTE_INFRA_DIR' NEW_BLOG_IMAGE='$new_image' bash -s" <<'REMOTE_SCRIPT'
set -Eeuo pipefail

die() {
  printf 'deploy-blog: %s\n' "$*" >&2
  exit 1
}

readonly image_repository='ghcr.io/fernandesenzo/blog'
readonly compose_file="$REMOTE_INFRA_DIR/compose/blog.yml"
readonly compose_env="$REMOTE_INFRA_DIR/config/compose.env"
readonly blog_env="$REMOTE_INFRA_DIR/config/blog.env"
readonly blog_data_dir="$REMOTE_INFRA_DIR/data/blog"
readonly backup_dir="$REMOTE_INFRA_DIR/backups/blog"
readonly project_name='infra'
readonly health_timeout_seconds=60
readonly health_poll_seconds=2

[[ -f "$compose_file" && ! -L "$compose_file" ]] || die "Compose file is missing or is a symlink: $compose_file"
[[ -f "$compose_env" && ! -L "$compose_env" ]] || die "Compose environment file is missing or is a symlink: $compose_env"
[[ -f "$blog_env" && ! -L "$blog_env" ]] || die "Blog environment file is missing or is a symlink: $blog_env"
[[ -d "$blog_data_dir" && ! -L "$blog_data_dir" ]] || die "Blog data directory is missing or is a symlink: $blog_data_dir"
[[ -w "$compose_env" ]] || die "Compose environment file is not writable: $compose_env"

compose() {
  local image_ref=$1
  shift

  BLOG_IMAGE="$image_ref" docker compose \
    --project-name "$project_name" \
    --project-directory "$REMOTE_INFRA_DIR/compose" \
    --file "$compose_file" \
    --env-file "$compose_env" \
    "$@"
}

blog_image_line_count=$(grep -c '^BLOG_IMAGE=' "$compose_env" || true)
(( blog_image_line_count <= 1 )) || die 'compose.env must not contain duplicate BLOG_IMAGE= lines'

old_image=$(sed -n 's/^BLOG_IMAGE=//p' "$compose_env")
if [[ -n "$old_image" && ! "$old_image" =~ ^ghcr\.io/fernandesenzo/blog:sha-[0-9a-f]{40}$ ]]; then
  die 'current BLOG_IMAGE must be empty or an immutable SHA-tagged Blog image'
fi

database_file="$blog_data_dir/file.db"
[[ ! -L "$database_file" ]] || die "refusing to use a symlink as the Blog database: $database_file"
[[ ! -e "$database_file" || -f "$database_file" ]] || die "Blog database path is not a regular file: $database_file"

set_blog_image() {
  local image_ref=$1
  local temporary_file

  temporary_file=$(mktemp "$compose_env.XXXXXX")
  if ! awk -v image_ref="$image_ref" '
    /^BLOG_IMAGE=/ {
      print "BLOG_IMAGE=" image_ref
      replaced++
      next
    }
    { print }
    END {
      if (replaced > 1) exit 1
      if (replaced == 0) print "BLOG_IMAGE=" image_ref
    }
  ' "$compose_env" > "$temporary_file"; then
    rm -f -- "$temporary_file"
    return 1
  fi

  if ! chmod --reference="$compose_env" "$temporary_file"; then
    rm -f -- "$temporary_file"
    return 1
  fi
  if ! mv -- "$temporary_file" "$compose_env"; then
    rm -f -- "$temporary_file"
    return 1
  fi
}

set_blog_data_owner() {
  local image_ref=$1
  docker run --rm --user 0:0 --volume "$blog_data_dir:/data" \
    --entrypoint /bin/chown "$image_ref" -R 10001:10001 /data
}

wait_for_blog_health() {
  local image_ref=$1
  local elapsed=0
  local container_id
  local health_status

  while (( elapsed < health_timeout_seconds )); do
    container_id=$(compose "$image_ref" ps --quiet blog)
    if [[ -n "$container_id" ]]; then
      health_status=$(docker inspect \
        --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}no-healthcheck{{end}}' \
        "$container_id")
      case "$health_status" in
        healthy) return 0 ;;
        unhealthy|no-healthcheck) return 1 ;;
      esac
    fi

    sleep "$health_poll_seconds"
    elapsed=$((elapsed + health_poll_seconds))
  done

  return 1
}

show_blog_logs() {
  local image_ref=$1
  compose "$image_ref" logs --no-color --tail 100 blog >&2 || true
}

prune_blog_images() {
  local keep_current=$1
  local keep_previous=${2:-}
  local local_image

  while IFS= read -r local_image; do
    [[ "$local_image" == "$image_repository":* ]] || continue
    [[ "$local_image" == "$keep_current" || "$local_image" == "$keep_previous" ]] && continue
    docker image rm "$local_image" >/dev/null || {
      printf 'deploy-blog: could not remove old local image %s\n' "$local_image" >&2
    }
  done < <(docker image ls "$image_repository" --format '{{.Repository}}:{{.Tag}}')
}

backup_database() {
  if [[ ! -f "$database_file" ]]; then
    return 0
  fi

  mkdir -p -- "$backup_dir" || return 1
  chmod 700 "$backup_dir" || return 1
  backup_file=$(mktemp "$backup_dir/file.db.XXXXXXXX") || return 1
  if ! cp -- "$database_file" "$backup_file"; then
    rm -f -- "$backup_file"
    backup_file=''
    return 1
  fi
  chmod 600 "$backup_file" || return 1
  printf 'Saved SQLite backup to %s\n' "$backup_file"
}

restore_database() {
  if [[ -n "$backup_file" ]]; then
    rm -f -- "$database_file" "$database_file-journal" "$database_file-wal" "$database_file-shm" || return 1
    cp -- "$backup_file" "$database_file" || return 1
    set_blog_data_owner "$NEW_BLOG_IMAGE" || return 1
  elif [[ "$database_existed_before_migration" == 'false' ]]; then
    rm -f -- "$database_file" "$database_file-journal" "$database_file-wal" "$database_file-shm" || return 1
  fi
}

restart_previous_blog() {
  if [[ -z "$old_image" ]]; then
    printf 'No previous Blog image is configured for rollback\n' >&2
    return 1
  fi

  if compose "$old_image" up --detach blog && wait_for_blog_health "$old_image"; then
    printf 'Previous Blog image is healthy again\n' >&2
    return 0
  fi

  printf 'Previous Blog image did not become healthy\n' >&2
  show_blog_logs "$old_image"
  return 1
}

rollback_blog() {
  compose "$NEW_BLOG_IMAGE" stop blog >/dev/null 2>&1 || true
  if ! restore_database; then
    printf 'Could not restore the previous SQLite database automatically. The previous API will remain stopped.\n' >&2
    return 1
  fi
  restart_previous_blog
}

backup_file=''
database_existed_before_migration=false

printf 'Pulling candidate image %s\n' "$NEW_BLOG_IMAGE"
compose "$NEW_BLOG_IMAGE" pull blog
compose "$NEW_BLOG_IMAGE" config --quiet

if [[ -n "$old_image" ]]; then
  old_container_id=$(compose "$old_image" ps --quiet blog)
  if [[ -n "$old_container_id" ]]; then
    compose "$old_image" stop blog
  fi
fi

if [[ -f "$database_file" ]]; then
  database_existed_before_migration=true
fi
if ! backup_database; then
  restart_previous_blog || true
  die 'could not create a pre-migration SQLite backup'
fi

if ! set_blog_data_owner "$NEW_BLOG_IMAGE"; then
  restart_previous_blog || true
  die 'could not set the Blog SQLite directory ownership to UID/GID 10001'
fi

printf 'Applying pending Blog database migrations\n'
if ! compose "$NEW_BLOG_IMAGE" run --rm --no-deps blog ./migrate; then
  printf 'Blog migrations failed\n' >&2
  rollback_blog || true
  exit 1
fi

printf 'Starting candidate Blog image\n'
if compose "$NEW_BLOG_IMAGE" up --detach blog && wait_for_blog_health "$NEW_BLOG_IMAGE"; then
  set_blog_image "$NEW_BLOG_IMAGE" \
    || die 'Blog is healthy, but could not record BLOG_IMAGE in compose.env'

  if [[ "$old_image" != "$NEW_BLOG_IMAGE" ]]; then
    prune_blog_images "$NEW_BLOG_IMAGE" "$old_image"
  fi
  printf 'Blog deployed and healthy: %s\n' "$NEW_BLOG_IMAGE"
  exit 0
fi

printf 'Candidate Blog image did not become healthy\n' >&2
show_blog_logs "$NEW_BLOG_IMAGE"
rollback_blog || true
exit 1
REMOTE_SCRIPT
