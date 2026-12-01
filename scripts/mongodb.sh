#!/usr/bin/env bash
set -euo pipefail
umask 077

project_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
version=8.0.34
tools_directory="$project_root/tools/mongodb"
install_directory="$tools_directory/$version"
executable="$install_directory/bin/mongod"
data_directory="$project_root/.local/mongodb-data"
log_directory="$project_root/.local/mongodb-logs"
runtime_directory="$project_root/.local/mongodb-runtime"
pid_file="$runtime_directory/mongod.pid"
mongod_args=(
  --dbpath "$data_directory"
  --logpath "$log_directory/mongod.log" --logappend
  --bind_ip 127.0.0.1 --port 27018 --nounixsocket
  --replSet rs0 --wiredTigerCacheSizeGB 0.25
  --fork --pidfilepath "$pid_file"
)

fail() {
  printf 'MongoDB: %s\n' "$*" >&2
  exit 1
}

install_mongodb() {
  local ubuntu_release architecture checksum archive
  # shellcheck source=/etc/os-release
  . /etc/os-release
  [[ ${ID:-} == ubuntu ]] || fail 'The bundled installer requires Ubuntu.'
  case ${VERSION_ID:-} in
    22.04) ubuntu_release=2204 ;;
    24.04|26.04) ubuntu_release=2404 ;;
    *) fail 'The bundled installer supports Ubuntu 22.04, 24.04, and 26.04 LTS.' ;;
  esac
  architecture=$(uname -m)
  case "$architecture-$ubuntu_release" in
    x86_64-2204) checksum=8eef2a821651ac20f732b6636731a51b407675674ced8d7f1f1578ebc7aced43 ;;
    x86_64-2404) checksum=3e55cdcf7013fbc805d29d8195230df4b23c7688733ee15ad58ac6bc2a416611 ;;
    aarch64-2204) checksum=fe918ca853000d5b48fcd3b2bc6119c72f4aab9e2b04a9a10e42923cb3aef6a4 ;;
    aarch64-2404) checksum=52655dd90adf0dbcbb87011075233285f44e262048ea30a9a48ad2a834c67736 ;;
    *) fail 'The bundled installer requires x86_64 or aarch64.' ;;
  esac

  if [[ -x $executable ]]; then
    printf 'Existing project installation retained: %s\n' "$executable"
    "$executable" --version
    return
  fi
  [[ ! -e $install_directory && ! -L $install_directory ]] ||
    fail "Partial installation at $install_directory. Inspect it before retrying."

  archive="mongodb-linux-$architecture-ubuntu$ubuntu_release-$version.tgz"
  mkdir -p -- "$tools_directory"
  staging_directory=$(mktemp -d "$tools_directory/.install.XXXXXX")
  # Clean up the unpublished download and extraction on success or failure.
  trap 'rm -rf -- "$staging_directory"' EXIT
  printf 'Downloading %s\n' "$archive"
  curl --fail --silent --show-error --location --connect-timeout 15 --max-time 600 --retry 2 \
    --output "$staging_directory/$archive" "https://fastdl.mongodb.org/linux/$archive"
  (cd -- "$staging_directory" && printf '%s  %s\n' "$checksum" "$archive" | sha256sum --check -)
  mkdir -- "$staging_directory/extracted"
  tar -xzf "$staging_directory/$archive" -C "$staging_directory/extracted" --strip-components=1
  [[ -x $staging_directory/extracted/bin/mongod ]] || fail 'Unexpected MongoDB archive layout.'
  "$staging_directory/extracted/bin/mongod" --version || fail 'MongoDB could not run. Check the Ubuntu runtime libraries and CPU requirements.'
  mv -T -- "$staging_directory/extracted" "$install_directory"
  printf 'Verified and installed MongoDB %s at %s\n' "$version" "$install_directory"
}

read_process_start() {
  local stat
  local -a fields
  IFS= read -r stat 2>/dev/null < "/proc/$1/stat" || return 1
  # The parenthesized command name may contain spaces. Field 22 is the start time.
  read -r -a fields <<< "${stat##*) }"
  [[ ${fields[0]} != Z && ${fields[0]} != X ]] || return 1
  process_start=${fields[19]}
}

read_owned_process() {
  local candidate= initial_start
  pid=
  [[ -e $pid_file ]] || return 0
  read -r candidate < "$pid_file" || [[ -n $candidate ]] || fail "Empty PID file at $pid_file."
  [[ $candidate =~ ^[1-9][0-9]*$ ]] || fail "Invalid PID in $pid_file."
  read_process_start "$candidate" || return 0
  initial_start=$process_start

  [[ $(readlink -- "/proc/$candidate/exe") == "$executable" ]] &&
    cmp -s "/proc/$candidate/cmdline" <(printf '%s\0' "$executable" "${mongod_args[@]}") ||
    fail "Cannot verify ownership of PID $candidate from $pid_file."
  if read_process_start "$candidate" && [[ $process_start == "$initial_start" ]]; then
    pid=$candidate
    owner_start=$initial_start
  fi
}

run_admin() {
  node "$project_root/scripts/mongodb-admin.js" "$1" "$pid"
}

action=${1:-status}
case "$action" in
  install|start|status|stop|smoke) ;;
  *) fail 'Usage: bash scripts/mongodb.sh {install|start|status|stop|smoke}' ;;
esac

mkdir -p -- "$runtime_directory"
exec 9>> "$runtime_directory/management.lock"
flock -n 9 || fail 'Another MongoDB management command is running.'

if [[ $action == install ]]; then
  # A subshell keeps the installer cleanup trap and its temporary path together.
  (install_mongodb)
  exit 0
fi

read_owned_process
case "$action" in
  start)
    if [[ -n $pid ]]; then
      run_admin init
      printf 'Project MongoDB was already running.\n'
      exit 0
    fi
    [[ -x $executable ]] || fail 'Project-local mongod is missing. Run npm run mongodb:install.'
    mkdir -p -- "$data_directory" "$log_directory"
    # The background server must release its copy of the management lock.
    "$executable" "${mongod_args[@]}" 9>&- ||
      fail "Startup failed. Check port 27018 and $log_directory/mongod.log."
    read_owned_process
    [[ -n $pid ]] || fail "The started process could not be verified. Inspect $log_directory/mongod.log."
    run_admin init
    ;;
  stop)
    if [[ -z $pid ]]; then
      printf 'Project MongoDB is already stopped.\n'
      exit 0
    fi
    run_admin stop
    deadline=$((SECONDS + 30))
    while read_process_start "$pid" && [[ $process_start == "$owner_start" ]]; do
      (( SECONDS < deadline )) || fail "Shutdown timed out. Inspect $log_directory/mongod.log."
      sleep 0.2
    done
    if [[ -f $pid_file && $(< "$pid_file") == "$pid" ]]; then
      rm -- "$pid_file"
    fi
    printf 'Project MongoDB stopped.\n'
    ;;
  status|smoke)
    [[ -n $pid ]] || fail 'Project MongoDB is stopped. Run npm run mongodb:start.'
    run_admin "$action"
    ;;
esac
