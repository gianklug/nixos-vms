{ config, pkgs, ... }:
let
  telegram = disableNotifications: {
    send_resolved = true;
    bot_token_file = "/run/credentials/alertmanager.service/telegram-token";
    chat_id = 187668419;
    parse_mode = "HTML"; # values are escaped by html/template, see telegram.tmpl
    message = "{{ template \"telegram.message\" . }}";
    disable_notifications = disableNotifications;
  };
in
{
  systemd.services.alertmanager.serviceConfig.LoadCredential = [
    "telegram-token:${config.age.secrets.alertmanager-telegram-token.path}"
  ];

  services.prometheus.alertmanager = {
    enable = true;
    webExternalUrl = "https://alertmanager.gk.wtf";
    configuration = {
      global = { };
      route = {
        # One message per alert type, listing every affected instance.
        group_by = [ "alertname" ];
        group_wait = "30s";
        group_interval = "5m"; # new instances joining a group are sent at most every 5m
        repeat_interval = "24h"; # still-firing alerts are re-sent once a day

        routes = [
          {
            # Capacity recommendations remain visible in Prometheus/Alertmanager.
            matchers = [ "severity=\"info\"" ];
            receiver = "null";
          }
          {
            matchers = [
              "alertname=\"PrometheusAlertmanagerE2eDeadManSwitch\""
            ];
            receiver = "null";
          }
          {
            # Warnings arrive silently (no sound/vibration); critical alerts notify.
            matchers = [ "severity=\"warning\"" ];
            receiver = "telegram-silent";
          }
        ];

        receiver = "telegram"; # Default receiver (critical)
      };

      inhibit_rules = [
        {
          # A down host/exporter mutes everything else from that instance.
          source_matchers = [ "alertname=\"PrometheusTargetMissing\"" ];
          target_matchers = [ "alertname!=\"PrometheusTargetMissing\"" ];
          equal = [ "instance" ];
        }
        {
          source_matchers = [ "alertname=\"HostOutOfDiskSpace\"" ];
          target_matchers = [ "alertname=\"HostDiskMayFillIn24Hours\"" ];
          equal = [ "instance" "mountpoint" ];
        }
      ];

      receivers = [
        {
          name = "telegram";
          telegram_configs = [ (telegram false) ];
        }
        {
          name = "telegram-silent";
          telegram_configs = [ (telegram true) ];
        }
        {
          name = "null";
        }
      ];
      templates = [
        ./telegram.tmpl
      ];
    };
  };
}
