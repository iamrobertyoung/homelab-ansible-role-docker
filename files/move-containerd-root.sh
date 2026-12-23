#!/bin/bash
set -euo pipefail

new=$1
partial=$new.partial
marker=.copied-by-ansible-role-docker
state=/var/lib/ansible-role-docker-containerd-root-move
conf=$(realpath -m /etc/containerd/config.toml)
candidate=$conf.ansible-role-docker
base=(containerd.service docker.socket docker.service)
docker_namespaces=(moby plugins.moby)

die() {
  echo "$*" >&2
  exit 1
}

configured_root() {
  containerd "$@" config dump 2>/dev/null | sed -n "s/^root = ['\"]\(.*\)['\"]\$/\1/p"
}

overlap() {
  local a b
  a=$(realpath -m "$1")
  b=$(realpath -m "$2")
  [[ "$a/" == "$b/"* || "$b/" == "$a/"* ]]
}

discard_copies() {
  local dir
  for dir in "$new" "$partial"; do
    [ -e "$dir/$marker" ] || continue
    # the marker goes last, so an interrupted removal is still recognised as this role's copy
    find "$dir" -mindepth 1 -maxdepth 1 ! -name "$marker" -exec rm -rf {} +
    rm -rf "$dir"
  done
}

record_running() {
  local units=("${base[@]}") unit dependents wanted_by active_state i
  for ((i = 0; i < ${#units[@]}; i++)); do
    dependents=$(systemctl show -p RequiredBy -p RequisiteOf -p BoundBy -p ConsistsOf --value "${units[i]}")
    if ((i < ${#base[@]})); then
      # a unit that only wants docker still loses its containers, but targets such as multi-user.target do not stop
      wanted_by=$(systemctl show -p WantedBy --value "${units[i]}")
      dependents+=" $(tr ' ' '\n' <<<"$wanted_by" | grep -v '\.target$' || true)"
    fi
    for unit in $dependents; do
      [[ " ${units[*]} " == *" $unit "* ]] || units+=("$unit")
    done
  done

  : >"$state/containers"
  if systemctl is-active --quiet docker.service; then
    docker ps --quiet --no-trunc >"$state/containers"
  fi
  for unit in "${units[@]}"; do
    active_state=$(systemctl show -p ActiveState --value "$unit")
    case $active_state in
      active | activating | reloading) echo "$unit" ;;
    esac
  done >"$state/units.new"
  sync "$state/containers" "$state/units.new"
  mv "$state/units.new" "$state/units"
}

stop_tasks() {
  local namespace task
  for namespace in "${docker_namespaces[@]}"; do
    for task in $(ctr -n "$namespace" tasks ls --quiet); do
      ctr -n "$namespace" tasks kill "$task" || true
      timeout 10 sh -c 'while ctr -n "$1" tasks ls | grep -q "^$2 .*RUNNING"; do sleep 1; done' - \
        "$namespace" "$task" || true
      ctr -n "$namespace" tasks rm --force "$task" || true
    done
  done
}

assert_stopped() {
  local unit shims='containerd-shim.* -address /run/containerd/containerd.sock' i
  for unit in "${base[@]}"; do
    ! systemctl is-active --quiet "$unit" || die "$unit is running although it was stopped for the move"
  done
  for ((i = 0; i < 10; i++)); do
    pgrep -f "$shims" >/dev/null || return 0
    sleep 1
  done
  die "a container is still running although it was stopped for the move"
}

stop_all() {
  local root dependents mounts mount
  root=$(configured_root)
  mapfile -t dependents < <(grep -vxF "$(printf '%s\n' "${base[@]}")" "$state/units")
  [ ${#dependents[@]} -eq 0 ] || systemctl stop "${dependents[@]}"
  systemctl stop docker.socket docker.service
  # KillMode=process and live-restore both leave containers running without docker
  if systemctl is-active --quiet containerd.service; then
    stop_tasks
  fi
  systemctl stop containerd.service
  # a timer or a unit that wants docker would otherwise start it in the middle of the copy
  systemctl mask --runtime --quiet "${base[@]}"
  assert_stopped
  # the root filesystem is skipped because inside a container it can name the outer host's containerd root
  mounts=$(awk -v root="$root/" '$2 != "/" && (index($4, "=" root) || index($4, ":" root)) { print $2 }' /proc/mounts)
  for mount in $mounts; do
    umount "$mount"
  done
}

start_recorded() {
  local root units containers unit container existing='' failed=0
  root=$(configured_root) || return 1
  # once containerd runs on the copy it is live data that no later run may discard
  rm -f "$root/$marker" || return 1
  mapfile -t units <"$state/units"
  mapfile -t containers <"$state/containers"
  systemctl unmask --runtime --quiet "${base[@]}"
  for unit in "${units[@]}"; do
    # docker.service allows three starts a minute, which a move and its rollback can use up
    systemctl reset-failed "$unit" 2>/dev/null || true
    systemctl start "$unit" || failed=1
  done
  if [ ${#containers[@]} -gt 0 ]; then
    existing=$(docker ps --all --quiet --no-trunc) || return 1
  fi
  for container in "${containers[@]}"; do
    # a unit's own stop command, or --rm, may have removed the container
    [[ "$existing" == *"$container"* ]] || continue
    docker start "$container" >/dev/null || failed=1
  done
  return "$failed"
}

roll_back() {
  local stopped configured
  trap - EXIT
  set +e
  echo "The move to $new failed" >&2
  # a subshell, so that a failure in it does not end the rollback
  (
    set -e
    stop_all
  )
  stopped=$?
  # whatever did not stop may still be writing to the new root
  if [ "$stopped" -eq 0 ] && [ "$(configured_root)" != "$old" ]; then
    cp -p "$state/config.toml" "$candidate" && mv "$candidate" "$conf"
  fi
  rm -f "$candidate"
  configured=$(configured_root)
  echo "containerd is configured to use $configured" >&2

  if ! start_recorded; then
    echo "Not everything that was running could be started again" >&2
  elif [ "$configured" = "$old" ]; then
    rm -rf "$state/units" "$state"
  fi
  if [ "$configured" != "$old" ]; then
    echo "It could not go back to $old, $state keeps the previous configuration and what was running" >&2
  elif [ "$stopped" -eq 0 ]; then
    discard_copies
    [ -z "$(ls -A "$new" 2>/dev/null)" ] ||
      echo "$new is kept for recovery, because containers may have written to it" >&2
  fi
  exit 1
}

preflight() {
  local real_old found namespace tasks dir need free total
  [ -f "$conf" ] || die "$conf does not exist"
  [ -d "$old" ] || die "$old, the root containerd is configured to use, does not exist"
  real_old=$(realpath "$old")
  ! overlap "$new" "$old" || die "$new and $old overlap"
  ! mountpoint --quiet "$new" || die "$new is a mount point, use a directory below it"

  if systemctl is-active --quiet containerd.service; then
    found=$(ctr namespaces ls --quiet)
    for namespace in $found; do
      tasks=$(ctr -n "$namespace" tasks ls --quiet)
      [ -n "$tasks" ] || continue
      [[ " ${docker_namespaces[*]} " == *" $namespace "* ]] ||
        die "containerd namespace $namespace has tasks that docker cannot start again, stop them first"
      systemctl is-active --quiet docker.service ||
        die "docker is not running but containerd namespace $namespace still has its containers, start docker first"
    done
  fi

  discard_copies
  for dir in "$new" "$partial"; do
    if [ -L "$dir" ] || { [ -e "$dir" ] && [ -n "$(ls -A "$dir")" ]; }; then
      die "$dir already exists and is not an unused copy of this role, move it away first"
    fi
  done

  cp -p "$conf" "$state/config.toml"
  cp -p "$conf" "$candidate"
  { echo "root = \"$new\"" && sed '1,/^[[:space:]]*\[/{/^[[:space:]]*root[[:space:]]*=/d}' "$conf"; } >"$candidate"
  [ "$(configured_root --config "$candidate")" = "$new" ] || die "containerd does not take $new as its root from $conf"

  mkdir -p "$(dirname "$new")"
  # files may vanish under du while containers run; a tenth is spare for growth and a different block size
  need=$(du -sB1 "$real_old" 2>/dev/null | cut -f1 || true)
  free=$(df -B1 --output=avail "$(dirname "$new")" | tail -n1)
  ((free > need + need / 10)) || die "$new needs $need bytes and a tenth spare, but only $free are free"
  need=$(du -s --inodes "$real_old" 2>/dev/null | cut -f1 || true)
  free=$(df --output=iavail "$(dirname "$new")" | tail -n1 | tr -d ' ')
  total=$(df --output=itotal "$(dirname "$new")" | tail -n1 | tr -d ' ')
  # btrfs has no fixed number of inodes and reports 0 or -
  [[ "$total" == [0-] ]] || ((free > need + need / 10)) || die "$new needs $need inodes, but only $free are free"
}

main() {
  # held by a copy that outlives a killed run too, so a rerun waits for it
  exec 9>/run/containerd-root-move.lock
  flock 9

  if [ -e "$state/units" ]; then
    # no rollback here: since the interruption the host may have been running on the new root
    start_recorded
    rm "$state/units"
  fi

  old=$(configured_root)
  [ -n "$old" ] || die "containerd reports no root"
  # the state directory is deleted at the end
  ! overlap "$new" "$state" || die "$new and $state overlap"
  ! overlap "$old" "$state" || die "$old and $state overlap"
  if [ "$old" != "$new" ]; then
    trap 'rm -f "$candidate"; rm -rf "$state"' EXIT
    mkdir -p "$state"
    preflight
    record_running
    trap roll_back EXIT
    trap 'exit 1' HUP INT TERM
    stop_all

    mkdir -p "$partial"
    touch "$partial/$marker"
    # -a alone ignores extended attributes it cannot copy, and overlay layers depend on them
    cp -a --preserve=xattr "$old/." "$partial/"
    sync --file-system "$partial"
    assert_stopped
    mv -T "$partial" "$new"
    sync --file-system "$new"
    mv "$candidate" "$conf"
    sync --file-system "$conf"

    start_recorded
    trap - EXIT
  fi
  # the list goes first, so an interrupted removal does not look like an interrupted move
  rm -rf "$state/units" "$state"
}

main "$@"
