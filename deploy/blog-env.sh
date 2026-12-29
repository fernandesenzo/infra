#!/usr/bin/env bash
set -Eeuo pipefail

die() {
  printf 'blog-env: %s\n' "$*" >&2
  exit 1
}

if [[ $# -ne 1 ]]; then
  die 'usage: blog-env.sh <remote-infra-directory> (application values are read from stdin)'
fi

infra_dir=$1

[[ "$infra_dir" =~ ^/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] \
  || die 'Infra directory must be a specific absolute path with valid components'
[[ ! "$infra_dir" =~ (^|/)\.\.?(/|$) ]] \
  || die 'Infra directory cannot contain . or .. path components'

config_dir="$infra_dir/config"
[[ -d "$config_dir" && ! -L "$config_dir" ]] \
  || die 'config directory is missing or is not a real directory; run infra setup first'

input_keys=('APP_ENV' 'SERVER_PORT' 'ALLOWED_ORIGINS' 'ADMIN_PASSWORD' 'SECURE_COOKIE' 'SESSION_TTL')
input_values=('' '' '' '' '' '')
input_seen=(0 0 0 0 0 0)

while IFS= read -r line || [[ -n "$line" ]]; do
  [[ "$line" == *=* ]] || die 'expected KEY=value lines on stdin'

  key=${line%%=*}
  value=${line#*=}
  [[ "$value" != *$'\r'* ]] || die "$key must be a single-line value"

  matched=0
  for index in 0 1 2 3 4 5; do
    if [[ "$key" == "${input_keys[$index]}" ]]; then
      (( input_seen[$index] == 0 )) || die "duplicate $key input"
      input_values[$index]=$value
      input_seen[$index]=1
      matched=1
      break
    fi
  done

  (( matched == 1 )) || die "unsupported Blog environment key: $key"
done

for index in 0 1 2 3 4 5; do
  (( input_seen[$index] == 1 )) || die "${input_keys[$index]} was not provided"
done

app_env=${input_values[0]}
server_port=${input_values[1]}
allowed_origins=${input_values[2]}
admin_password=${input_values[3]}
secure_cookie=${input_values[4]}
session_ttl=${input_values[5]}

[[ -n "$app_env" ]] || die 'APP_ENV cannot be empty'
[[ "$server_port" =~ ^[0-9]{1,5}$ ]] || die 'SERVER_PORT must be a number between 1 and 65535'
port_number=$((10#$server_port))
(( port_number > 0 && port_number <= 65535 )) \
  || die 'SERVER_PORT must be a number between 1 and 65535'
[[ -n "$allowed_origins" ]] || die 'ALLOWED_ORIGINS cannot be empty'
[[ "$allowed_origins" != *'*'* ]] || die 'ALLOWED_ORIGINS cannot contain a wildcard'
[[ -n "$admin_password" ]] || die 'ADMIN_PASSWORD cannot be empty'
[[ "$secure_cookie" == 'true' || "$secure_cookie" == 'false' ]] \
  || die 'SECURE_COOKIE must be true or false'
[[ -n "$session_ttl" ]] || die 'SESSION_TTL cannot be empty'

keys=('APP_ENV' 'SERVER_PORT' 'DATABASE_PATH' 'ALLOWED_ORIGINS' 'ADMIN_PASSWORD' 'SECURE_COOKIE' 'SESSION_TTL')
values=("$app_env" "$server_port" '/data/file.db' "$allowed_origins" "$admin_password" "$secure_cookie" "$session_ttl")
counts=(0 0 0 0 0 0 0)
target_file="$config_dir/blog.env"

[[ ! -L "$target_file" ]] || die "refusing to update symlink: $target_file"
[[ ! -e "$target_file" || -f "$target_file" ]] \
  || die "environment path is not a regular file: $target_file"

umask 077
temporary_file=$(mktemp "$config_dir/.blog-env.XXXXXX") \
  || die "could not create a temporary file in $config_dir"
trap 'rm -f -- "$temporary_file"' EXIT
chmod 600 "$temporary_file"

write_assignment() {
  local key=$1
  local value=$2
  printf '%s=%s\n' "$key" "$value" >> "$temporary_file"
}

if [[ -f "$target_file" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    matched=0

    for index in 0 1 2 3 4 5 6; do
      key=${keys[$index]}
      pattern="^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*="

      if [[ "$line" =~ $pattern ]]; then
        counts[$index]=$((counts[$index] + 1))
        (( counts[$index] == 1 )) \
          || die "duplicate $key entries in $target_file; resolve duplicates before retrying"
        write_assignment "$key" "${values[$index]}"
        matched=1
        break
      fi
    done

    if (( matched == 0 )); then
      printf '%s\n' "$line" >> "$temporary_file"
    fi
  done < "$target_file"
fi

for index in 0 1 2 3 4 5 6; do
  if (( counts[$index] == 0 )); then
    write_assignment "${keys[$index]}" "${values[$index]}"
  fi
done

mv -f -- "$temporary_file" "$target_file" \
  || die "could not atomically replace $target_file"

printf 'Updated Blog application settings in %s (password omitted)\n' "$target_file"
