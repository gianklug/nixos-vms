# Logs: Loki (storage on the 200G iSCSI volume at /var/lib/loki, Proxmox mp0)
# plus Vector as a tiny receiver for Caddy's access log, which Caddy streams
# as JSON lines over TCP (`output net`), so nothing runs on the caddy CT itself.
{ config, ... }:
let
  lokiPort = 3100;
  caddyLogPort = 9514;
  agentPort = 6000; # Vector agents on other hosts (docker container logs)
  falcoPort = 6001; # Falco http_output (pve)
in
{
  services.loki = {
    enable = true;
    configuration = {
      auth_enabled = false;
      analytics.reporting_enabled = false;

      server = {
        http_listen_address = "127.0.0.1";
        http_listen_port = lokiPort;
        grpc_listen_address = "127.0.0.1";
        grpc_listen_port = 9096;
        log_level = "warn";
      };

      common = {
        path_prefix = config.services.loki.dataDir;
        replication_factor = 1;
        instance_addr = "127.0.0.1";
        ring.kvstore.store = "inmemory";
        storage.filesystem = {
          chunks_directory = "${config.services.loki.dataDir}/chunks";
          rules_directory = "${config.services.loki.dataDir}/rules";
        };
      };

      schema_config.configs = [
        {
          from = "2026-11-01";
          store = "tsdb";
          object_store = "filesystem";
          schema = "v13";
          index = {
            prefix = "index_";
            period = "24h";
          };
        }
      ];

      limits_config = {
        retention_period = "90d";
        volume_enabled = true; # Grafana Logs Drilldown
        max_query_series = 5000; # default 500 is too low for topk over host+path
      };
      pattern_ingester.enabled = true; # Grafana Logs Drilldown

      compactor = {
        working_directory = "${config.services.loki.dataDir}/compactor";
        retention_enabled = true;
        delete_request_store = "filesystem";
      };
    };
  };

  # /var/lib/loki is a mount point owned by root; the module only creates it if missing
  systemd.tmpfiles.rules = [
    "d ${config.services.loki.dataDir} 0750 ${config.services.loki.user} ${config.services.loki.group} -"
  ];

  services.vector = {
    enable = true;
    settings = {
      sources.caddy = {
        type = "socket";
        mode = "tcp";
        address = "0.0.0.0:${toString caddyLogPort}";
        framing.method = "newline_delimited";
        decoding.codec = "bytes";
      };
      sinks.loki = {
        type = "loki";
        inputs = [ "caddy" ];
        endpoint = "http://127.0.0.1:${toString lokiPort}";
        encoding.codec = "text"; # forward Caddy's JSON line untouched
        labels.job = "caddy";
        healthcheck.enabled = false; # Loki may still be starting
        # Never apply backpressure: Caddy's net log writer has no write timeout,
        # so a stalled socket would block requests. Drop logs instead.
        buffer = {
          type = "memory";
          max_events = 50000;
          when_full = "drop_newest";
        };
      };

      # Vector agents (docker.int.gk.wtf: /root/docker/vector) ship container logs here.
      sources.agents = {
        type = "vector";
        address = "0.0.0.0:${toString agentPort}";
      };
      sinks.loki_docker = {
        type = "loki";
        inputs = [ "agents" ];
        endpoint = "http://127.0.0.1:${toString lokiPort}";
        encoding.codec = "text"; # just the log line; metadata goes into labels
        labels = {
          job = "docker";
          host = "{{ host }}";
          project = "{{ project }}";
          container = "{{ container }}";
          stream = "{{ stream }}";
        };
        healthcheck.enabled = false;
      };

      # Falco on pve posts each event as JSON (/etc/falco/config.d/50-homelab.yaml there).
      sources.falco = {
        type = "http_server";
        address = "0.0.0.0:${toString falcoPort}";
        decoding.codec = "json";
      };
      sinks.loki_falco = {
        type = "loki";
        inputs = [ "falco" ];
        endpoint = "http://127.0.0.1:${toString lokiPort}";
        encoding.codec = "json"; # whole event: rule, priority, output, output_fields, tags
        labels = {
          job = "falco";
          host = "{{ hostname }}";
          priority = "{{ priority }}";
          rule = "{{ rule }}";
        };
        healthcheck.enabled = false;
      };
    };
  };

  networking.firewall.allowedTCPPorts = [
    caddyLogPort
    agentPort
    falcoPort
  ];

  services.grafana.provision.datasources.settings.datasources = [
    {
      name = "Loki";
      type = "loki";
      url = "http://127.0.0.1:${toString lokiPort}";
      editable = false;
    }
  ];
}
