---
title: Sending logs to Loki
---

# Sending logs to Loki

This is optional.
Without it, logs stay on the server, where `docker logs` shows them until Docker rotates them away.

The `logging` role runs [Grafana Alloy](https://grafana.com/docs/alloy/latest/) on the server.
Alloy reads the logs of two containers and sends them to a [Loki](https://grafana.com/oss/loki/) server, where they can be searched in Grafana:

- the *datalab* API (`datalab-api-1`), with one line for every request and every error,
- NGINX (`datalab-nginx`), with one line for every request that reaches the server.
  With `manage_nginx: false` there is no such container, and only the API logs are sent.

The central *datalab* Grafana instance accepts logs from deployments that already send it metrics.
A self-hosted one can be deployed with [datalab-industries/datalab-grafana-deployment](https://github.com/datalab-industries/datalab-grafana-deployment).

## Setup

1. Set up [monitoring](monitoring.md) first, or have a username and password for the Loki server.
2. Add the push endpoint to the inventory:
   ```yaml
   loki_push_url: <e.g., https://grafana.example.org/loki/api/v1/push>
   ```
   Logs are sent with the same `prometheus_user` and `prometheus_password` as the metrics.
   To use other credentials, also set `loki_user` and `loki_password`.
3. Run the whole playbook with `make`, or only the parts that change:
   ```shell
   make deploy
   make nginx
   make logging
   ```
   `make deploy` switches the API to JSON logs (see below).
   `make nginx` is only needed once, to update NGINX to the JSON log format of this version of the playbooks.
   `make logging` starts Alloy.
4. In Grafana, check that logs arrive, e.g., with the query `{datalab="<datalab_prefix>"}`.

To stop sending logs, remove `loki_push_url` from the inventory and run `make deploy` and `make logging` again.
This removes the Alloy container and its config.

## What is sent

Each line is labelled with:

| Label | Value |
| --- | --- |
| `datalab` | `datalab_prefix`, or `app_url` if it is not set, as for the metrics |
| `instance` | `app_url` |
| `environment` | `production` |
| `service` | `api` or `nginx` |
| `level`, `kind` | API lines only: the log level, and `access` for the line written for each request or `app` for the rest |

Other fields, such as the request path, status, user ID and request ID, are inside each JSON line.
Query them with `| json` in Grafana.
The request ID is also attached to each line as structured metadata, so a single request can be followed from NGINX to the API.

Successful healthchecks are left out.

NGINX logs one JSON object per request on every deployment, whether or not Loki is set up.
It logs the path without the query string, as query strings can contain tokens.
NGINX's error log lines are plain text and include the request line, the upstream URL and the referrer.
Alloy replaces the query string in each of them with `REDACTED` and keeps the path.

## JSON logs from the API

When `loki_push_url` is set, `make deploy` adds `PYDATALAB_LOG_FORMAT=json` to the API's environment file on the server (`~/datalab/pydatalab/.env`).
The API then writes each log line as one JSON object, with any traceback inside it.
This makes `docker logs` harder to read by hand.
To keep the old format, set `PYDATALAB_LOG_FORMAT=pretty` in `ansible/vaults/datalab/.env_server`.
The playbook does not change a value that is already set there.

Older *datalab* versions do not have a JSON format and ignore this setting.
Their lines are sent as plain text, without the `level` and `kind` labels, and can still be searched as text.
Startup output from before logging is set up is also plain text.
This includes the traceback printed when the API fails to start, e.g., when it cannot reach the database.
Alloy joins the lines of such a traceback into one entry, which can be found with `|= "Traceback (most recent call last)"`.
To do so, it holds each API line until the next one arrives, or for at most one second, so lines reach Loki up to a second later.

The API should run with debug logs off, as they add many lines for each request.
Newer *datalab* versions turn them off by default.
For older versions, set `"DEBUG": false` in the API config (`ansible/vaults/datalab/prod_config.json`), or `PYDATALAB_DEBUG=false` in `ansible/vaults/datalab/.env_server`.

## How it works

Alloy runs as the `alloy` container, built from the image pinned in `ansible/images/alloy/Dockerfile`.
It reads the container logs through the Docker socket given by `docker_host`, so it works with both the system Docker daemon and a [rootless](managed-hosts.md) one.
The socket gives Alloy full control of that Docker daemon.
Under rootless Docker, that is no more than `docker_user` already has.

Its config is in `~/alloy/config.alloy` in the `docker_user`'s home directory, readable only by that user, as it holds the Loki password.
Alloy remembers how far it has read each container's log in the `alloy_data` volume, so a restart does not send everything again.

Alloy's own web interface is only reachable from inside the container, where the healthcheck uses it; no port is opened on the host.
