# homelab-ansible-role-docker

Ansible role for installing and configuring Docker on Ubuntu/Debian systems.

## Requirements

- Ansible >= 2.15
- Target: Ubuntu (focal, jammy, noble) or Debian (bullseye, bookworm)

## Role Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `docker_users` | `["noxious"]` | List of users to add to the docker group (requires uncommenting tasks) |
| `docker_containerd_root` | `""` | Directory containerd keeps image layers and container filesystems in. Empty leaves containerd's configuration alone |

## What Gets Installed

- Docker CE (Community Edition)
- Docker CLI
- containerd.io
- Docker Buildx plugin
- Docker Compose plugin
- Docker daemon configured with syslog logging

## Moving containerd's data

Docker keeps image layers and container filesystems in containerd's root, `/var/lib/containerd`, not in `/var/lib/docker`. Set `docker_containerd_root` to keep them elsewhere, such as on a volume mounted at `/var/lib/docker`:

```yaml
docker_containerd_root: /var/lib/docker/containerd
```

The path must be absolute and new or empty. It cannot be a mount point itself, so use a directory below one. containerd must read its configuration from `/etc/containerd/config.toml`.

When containerd is configured with another root, the role moves the data:

1. It checks the new path, its free space and the running containerd tasks, and fails with nothing stopped when the data does not fit, a task runs outside Docker, or containers run while Docker itself does not.
2. It stops the units that require or want Docker, then Docker, every container and containerd. **All containers on the host are down while the data is copied**, so the downtime grows with the size of the old directory.
3. It copies the data, sets `root` in `/etc/containerd/config.toml`, and starts the units and containers that were running before.

Containers started with `--rm` are gone after the stop unless a unit starts them again. A unit whose stop command removes its containers, such as `docker compose down`, loses what they wrote outside volumes, as at every stop of that unit. Named volumes are not touched.

The role cannot start containerd tasks again that Docker does not manage, such as those started with `ctr`. It refuses to move while a containerd namespace other than Docker's own `moby` and `plugins.moby` has a task, so stop those first. It also refuses while Docker is stopped but its containers still run, as `live-restore` allows, because only a running Docker can list them to start them again. Start Docker first.

If a step fails after the stop, the role stops everything again, puts the old configuration back, starts everything on the old directory and fails the play. If containers had already been started on the new directory, that copy is kept, because it is the only place that has what they wrote to their own filesystems in between. The error names it, and the role refuses to use that path again until you move the copy away.

If the configuration was already switched and the role cannot stop everything again, or cannot put the old configuration back, containerd stays on the new directory. The role starts what was running there and fails the play. The error says which directory containerd is configured to use, and `/var/lib/ansible-role-docker-containerd-root-move` keeps the previous `config.toml` until the next run.

The move carries on when Ansible loses its connection. If the move itself is killed, by a reboot for example, run the playbook again: it starts what was left stopped and, unless the configuration was already switched, copies from scratch. Once the configuration was switched, a rerun that cannot start everything fails without going back, because the host may have been running on the new directory since.

**The old directory is never deleted.** Remove it yourself once the host runs well on the new one, because until then it still uses its space. Clearing the variable later leaves containerd on the new directory.

## Usage

### Install via requirements.yml

```yaml
- src: git@github.com:iamrobertyoung/homelab-ansible-role-docker.git
  scm: git
  version: main
  name: docker
```

```bash
ansible-galaxy install -r requirements.yml
```

### Example Playbook

```yaml
- hosts: servers
  roles:
    - role: docker
```

## License

MIT
