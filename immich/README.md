# Immich

Snap package for [Immich](https://immich.app).

* This is an unofficial snap and not officially supported or released by Immich.*

[![Get it from the Snap Store](https://snapcraft.io/en/dark/install.svg)](https://snapcraft.io/dilyn-immich)

[![dilyn-immich](https://snapcraft.io/dilyn-immich/badge.svg)](https://snapcraft.io/dilyn-immich)
[![dilyn-immich](https://snapcraft.io/dilyn-immich/trending.svg?name=0)](https://snapcraft.io/dilyn-immich)

## Interfaces

This snap declares the [removable-media](https://snapcraft.io/docs/removable-media-interface)
so that media stored in `/media` can be discovered. This interface is not
(currently) auto-connecting; please connect it if you keep your media there.

The [network](https://snapcraft.io/docs/network-interface) and [network-bind](https://snapcraft.io/docs/network-bind-interface)
are required for communicating with PostgreSQL and Valkey, which
can be provided by either a system package or a snap. This snap uses [dilyn-postgresql](../postgresql)
and [dilyn-valkey](../valkey) out of the box, and one could give [caddy](https://snapcraft.io/caddy)
a try to make immich viewable on the broader network :)

Unlike dilyn-postgresql, dilyn-valkey is reached over the network rather than
through an interface, so it is not installed automatically: install it (or
another Valkey or Redis) yourself, or uploads and background jobs will fail.

The [graphics-core22](https://canonical.com/mir/docs/the-graphics-core22-snap-interface)
is meant for some provider snap to provide access to the relevant binaries,
specifically for things like machine learning and transcoding. These features
are still not heavily tested (especially on a broad range of hardware), but you
are welcome to try and use them and report issues if you have any!

Hardware acceleration support has been tested with at least the following:

 * Radeon RX 7800XT (VA-API)

Connecting [mount-observe](https://snapcraft.io/docs/mount-observe-interface)
may prove useful, but you may not require it.

The postgresql interface is intended for use with a snap providing the relevant
postgresql tooling, such as [dilyn-postgresql](../postgresql). It should be
possible to use this snap with a host-installed postgresql however.

## Usage

The web UI will be available at the default Immich address <http://localhost:3001>.

There are many configuration options for this snap. Every option is set to its
default the first time the snap runs (see [defaults.sh](src/defaults.sh)), so `snap
get dilyn-immich` shows the current configuration.

| Option                | Default                              | Notes |
|-----------------------|--------------------------------------|-------|
| `host`                | `0.0.0.0`                            | Address the web UI and API listen on |
| `port`                | `3001`                               | The port for the web UI |
| `location.upload`     | `${SNAP_COMMON}/upload`              | Where uploaded files go |
| `location.media`      | `${SNAP_COMMON}/media`               | The media location; you probably shouldn't change this |
| `ml.enabled`          | `false`                              | Starts or stops the machine learning service |
| `ml.cache`            | `${SNAP_COMMON}/cache`               | Where models are downloaded |
| `redis.hostname`      | `127.0.0.1`                          | Redis or valkey host address |
| `redis.port`          | `6379`                               | Redis or valkey host port |
| `postgresql.hostname` | `127.0.0.1`                          | Anything other than `{127.0.0.1,localhost,::1}` means no local cluster is created |
| `postgresql.port`     | `5433`                               | Postgresql host port |
| `postgresql.username` | `postgres`                           | Fixed once the database is created |
| `postgresql.password` | `postgres`                           | Fixed once the database is created |
| `postgresql.dbname`   | `immich`                             | Fixed once the database is created |
| `postgresql.data`     | `${SNAP_COMMON}/postgresql/database` | Fixed once the database is created |

The options marked fixed are only used when the cluster and database are
first created, which happens as soon as the snap is installed. Changing them
afterwards is refused, as it would point immich at a role, password, database
or directory that does not exist; set them through a gadget instead. What they
were set to is kept under `postgresql.initialized`, which cannot be changed
either; an attempt to is refused with a warning that the configuration may have
been tampered with.

A custom `postgresql.data` must be a directory the snap can create as its
`_daemon_` user: its parent must exist and be writable by `_daemon_`, as the
default location's is.

`ml.enabled` takes effect immediately. Other changes take effect when the
relevant service restarts, e.g. `snap restart dilyn-immich`.

Options can be set in two ways.

* On the command line

```bash
  snap set dilyn-immich redis.port=6380
```


* In a gadget snap's `gadget.yaml`

```yaml
defaults:
  ISHUD4ohMh9Ih45FXcYkLYkRvKpkfNRl:
    redis:
      port: 6380
    postgresql:
      username: immich
      password: a-better-password
```
