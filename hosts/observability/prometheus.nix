{ config, pkgs, ... }:
{
  services.prometheus = {
    enable = true;
    webExternalUrl = "https://prometheus.gk.wtf";
    # syntax-only: the full check stats credentials_file (agenix, exists only at runtime)
    checkConfig = "syntax-only";
    globalConfig = {
      scrape_interval = "10s";
      evaluation_interval = "10s";
    };
    extraFlags = [
      "--web.enable-admin-api"
    ];

    alertmanagers = [
      {
        scheme = "http";
        static_configs = [
          {
            targets = [
              "localhost:${toString config.services.prometheus.alertmanager.port}"
            ];
          }
        ];
      }
    ];

    scrapeConfigs = [
      {
        job_name = "prometheus";
        static_configs = [
          {
            targets = [
              "localhost:${toString config.services.prometheus.port}"
            ];
          }
        ];
      }
      {
        job_name = "alertmanager";
        static_configs = [
          {
            targets = [
              "localhost:${toString config.services.prometheus.alertmanager.port}"
            ];
          }
        ];
      }
      {
        job_name = "node_exporter";
        # `kind` drives alerting (prometheus-rules/node-exporter.yml): LXCs see the
        # Proxmox host's CPU/disk/vmstat, so host-wide alerts skip kind="lxc".
        static_configs = [
          {
            labels.kind = "pve";
            targets = [ "pve.int.gk.wtf:9100" ];
          }
          {
            labels.kind = "vm";
            targets = [
              "docker.int.gk.wtf:9100"
              "t.int.gk.wtf:9100"
            ];
          }
          {
            labels.kind = "lxc";
            targets = [
              "web.int.gk.wtf:9100"
              "mastodon.int.gk.wtf:9100"
              "blog.int.gk.wtf:9100"
              "jellyfin.int.gk.wtf:9100"
              "cloud.int.gk.wtf:9100"
              "caddy.int.gk.wtf:9100"
              "nixhub.int.gk.wtf:9100"
            ];
          }
        ];
        metric_relabel_configs = [
          {
            source_labels = [
              "__name__"
              "state"
            ];
            separator = "_";
            regex = "node_systemd_unit_state_[^f].*";
            action = "drop";
          }
        ];
      }
      {
        job_name = "caddy";
        scrape_interval = "30s";
        static_configs = [
          {
            targets = [
              "caddy.int.gk.wtf:2019"
            ];
          }
        ];
      }
      {
        job_name = "watchtower";
        scrape_interval = "60s";
        metrics_path = "/v1/metrics";
        authorization.credentials_file = config.age.secrets.watchtower-token.path;
        static_configs = [
          {
            targets = [ "docker.int.gk.wtf:9180" ];
          }
        ];
      }
      {
        # Falco on the Proxmox host: rule match counters, event drops, own CPU/RSS
        job_name = "falco";
        scrape_interval = "30s";
        static_configs = [
          {
            labels.kind = "pve";
            targets = [ "pve.int.gk.wtf:8765" ];
          }
        ];
      }
      {
        # Gradient CI/cache on nixhub; nginx there adds the token and allows only this host
        job_name = "gradient";
        scrape_interval = "30s";
        static_configs = [
          {
            targets = [ "nixhub.int.gk.wtf:3001" ];
          }
        ];
      }
      {
        job_name = "cadvisor";
        static_configs = [
          {
            targets = [
              "t.int.gk.wtf:8080"
              "docker.int.gk.wtf:8080"
            ];
          }
        ];
      }
    ];

    ruleFiles = [
      ./prometheus-rules/embedded-exporter.yml
      ./prometheus-rules/node-exporter.yml
      ./prometheus-rules/nixhub.yml
      ./prometheus-rules/google-cadvisor.yml
      ./prometheus-rules/caddy.yml
      ./prometheus-rules/docker.yml
      ./prometheus-rules/falco.yml
    ];
  };
}
