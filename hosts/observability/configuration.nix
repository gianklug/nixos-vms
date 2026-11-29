{
  config,
  modulesPath,
  pkgs,
  lib,
  ...
}:
{
  imports = [
    (modulesPath + "/virtualisation/proxmox-lxc.nix")
    ./alertmanager.nix
    ./prometheus.nix
    ./grafana.nix
    ./logs.nix
  ];
  nix.settings = {
    sandbox = false;
  };
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  proxmoxLXC = {
    manageNetwork = false;
    privileged = false;
  };
  services.fstrim.enable = false; # Let Proxmox host handle fstrim
  networking.firewall = {
    allowedTCPPorts = [
      9090
      9093
      3000
    ];
  };
  services.openssh = {
    enable = true;
    openFirewall = true;
    settings = {
      PermitRootLogin = "yes";
      PasswordAuthentication = true;
    };
  };
  # Cache DNS lookups to improve performance
  services.resolved.settings = {
    Resolve = {
      Cache=true;
      CacheFromLocalhost=true;
      Domains = [ "~." ];
      FallbackDNS = [
        "192.168.1.1"
      ];
    };
  };
  # Install basic system utilities
  environment.systemPackages = with pkgs; [
    vim-full
    htop
    git
    hyfetch
  ];
  # AGE
  age.secrets = {
    authentik-oauth-client-secret = {
      file = ./secrets/client-secret.age;
      owner = "grafana";
      group = "grafana";
      mode = "0400";
    };

    alertmanager-telegram-token = {
      file = ./secrets/telegram-token.age;
      mode = "0400";
    };

    grafana-secret-key = {
      file = ./secrets/grafana-secret-key.age;
      owner = "grafana";
      mode = "0400";
    };

    # bearer token for watchtower's /v1/metrics on docker.int.gk.wtf (also in /root/docker/watchtower/.env there)
    watchtower-token = {
      file = ./secrets/watchtower-token.age;
      owner = "prometheus";
      mode = "0400";
    };
  };
  # Comin
  services.comin = {
    enable = true;
    hostname = "observability";
    remotes = [{
      name = "origin";
      url = "https://github.com/gianklug/nixos-vms";
      branches.main.operation = "switch";
    }];
  };
  system.stateVersion = "25.10";
}
