# Gradient (github:wavelens/gradient): Nix CI with a web UI and a signed binary cache.
# Trial next to update.nix + harmonia: it polls nixos-config and nixos-vms and builds
# every nixosConfiguration of each new commit on main, so the UI shows per-host build
# status, durations and logs.
#
# Network: nginx serves plain HTTP on :80; Caddy (caddy.int.gk.wtf) terminates TLS for
# https://${domain}. Expose only /cache/* publicly, the UI/API stay LAN/NetBird-only.
# Storage: /var/lib/gradient (NARs, logs) should be its own volume (pct mp1 on TrueNAS
# iSCSI), not the 20G rootfs.
#
# Secrets are generated once on first boot in /var/lib/gradient-secrets (persistent CT
# rootfs, like harmonia's key):
#   UI login:         Authentik (OIDC, akadmin) -> Gradient user "giank"
#   laptop netrc:     machine ${domain} password <laptops-token.txt>   (readStore only)
#   cache public key: shown on the cache's page in the UI
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  domain = "nixhub.gk.wtf";
  system = pkgs.stdenv.hostPlatform.system;
  # Gradient needs Nix 2.36 and PostgreSQL 19, which nixos-26.05 doesn't have, so its
  # overlay can't build on our nixpkgs. Use the packages its flake builds on its own
  # nixpkgs (unstable) instead.
  gp = inputs.gradient.packages.${system};
  upstream = inputs.gradient.inputs.nixpkgs.legacyPackages.${system};
  secrets = "/var/lib/gradient-secrets";
  accessTokens = "/run/gradient-nix-access-tokens.conf";

  pollMain = [
    {
      type = "polling";
      config = {
        interval_secs = 300;
        branch = "main";
      };
    }
  ];
  hostsWildcard = [ "nixosConfigurations.*.config.system.build.toplevel" ];
in
{
  imports = [ inputs.gradient.nixosModules.default ];

  services.gradient = {
    enable = true;
    inherit domain;
    packages = {
      server = gp.gradient;
      frontend = gp.gradient-frontend;
    };
    # https:// URLs and Secure cookies; Caddy does the TLS.
    useTls = true;
    reverseProxy.nginx.manageTls = false;
    http.trustedProxies = [
      "127.0.0.1/8"
      "::1/128"
      "192.168.1.27/32" # caddy.int.gk.wtf
    ];

    secrets = {
      jwtFile = "${secrets}/jwt";
      cryptFile = "${secrets}/crypt";
    };

    # Sign-in only through Authentik (idp.gk.wtf, app "gradient", akadmin only). The
    # client secret is set in Authentik and copied by hand to oidc-client-secret.
    oidc = {
      enable = true;
      required = true;
      discoveryUrl = "https://idp.gk.wtf/application/o/gradient/";
      clientId = "gradient";
      clientSecretFile = "${secrets}/oidc-client-secret";
    };

    postgres = {
      enable = true;
      sharedBuffers = "256MB"; # 6 GB CT, shared with builds
    };

    worker = {
      enable = true;
      packages.gradient = gp.gradient;
      # Same limits as nix.settings (max-jobs/cores) in configuration.nix.
      build = {
        maxConcurrent = 2;
        maxCores = 3;
      };
    };

    state = {
      # OIDC-only: claimed on the first Authentik sign-in via the verified email of
      # akadmin (Authentik app "gradient" has a verified-email scope mapping).
      users.giank = {
        email = "admin@gk.wtf";
        email_verified = true;
        superuser = true;
      };

      projects.homelab = {
        created_by = "giank";
        display_name = "Homelab";
        # SSH key for git+ssh clones; unused (HTTPS + token), but required.
        private_key_file = "${secrets}/project-homelab-key";
        # The local worker (team "server") builds this project's jobs.
        teams = [
          {
            team = "server";
            users = false;
            workers = true;
          }
        ];
        # nixos-config is private; same fine-grained token as update.nix.
        git_https_credentials = [
          {
            host = "github.com";
            username = "x-access-token";
            password_file = config.age.secrets.github-token.path;
          }
        ];
      };

      tasks = {
        nixos-config = {
          project = "homelab";
          created_by = "giank";
          repository = "https://github.com/gianklug/nixos-config";
          wildcard = hostsWildcard;
          triggers = pollMain;
        };
        nixos-vms = {
          project = "homelab";
          created_by = "giank";
          repository = "https://github.com/gianklug/nixos-vms";
          # Not nixhub itself: compiling Gradient needs more than its 8 GB, so its
          # system is built elsewhere (desktop) and copied over (nix copy).
          wildcard = hostsWildcard ++ [ "!nixosConfigurations.nixhub.config.system.build.toplevel" ];
          triggers = pollMain;
        };
      };

      caches.homelab = {
        created_by = "giank";
        signing_key_file = "${secrets}/cache-key";
        projects = [ "homelab" ];
        # Private: contains the gated Binary Ninja/Burp builds.
        public = false;
        # Serve only what we built; clients fetch the rest straight from upstream instead
        # of through the home uplink.
        pull_through = false;
        max_storage_gb = 80;
        upstream_caches = [
          {
            type = "external";
            display_name = "cache.nixos.org";
            url = "https://cache.nixos.org";
            public_key = "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=";
          }
          {
            type = "external";
            display_name = "hyprland.cachix.org";
            url = "https://hyprland.cachix.org";
            public_key = "hyprland.cachix.org-1:a7pgxzMz7+chwVL3/pzj6jIBMioiJM7ypFP8PwtkuGc=";
          }
        ];
      };

      # CLI/automation: view, trigger and abort evaluations of the homelab project.
      api_keys.ops = {
        key_file = "${secrets}/ops-token.sha256";
        owned_by = "giank";
        project = "homelab";
        permissions = [
          "viewProject"
          "triggerEvaluation"
        ];
      };

      api_keys.laptops = {
        key_file = "${secrets}/laptops-token.sha256";
        owned_by = "giank";
        cache_permissions = [ "readStore" ];
      };
    };
  };

  # The worker sets nix.package to Gradient's Nix fork with mkDefault; the overlay's
  # pkgs.gradient-nix doesn't build on 26.05, so take the flake's.
  nix.package = gp.gradient-nix;
  # Private github: flake inputs (nix-flake-burpsuitepro) during evaluation.
  nix.extraOptions = ''
    !include ${accessTokens}
  '';

  services.postgresql.package = upstream.postgresql_19;

  systemd.services.gradient-bootstrap-secrets = {
    description = "Generate Gradient secrets on first boot";
    wantedBy = [ "multi-user.target" ];
    before = [ "gradient-server.service" ];
    requiredBy = [ "gradient-server.service" ];
    path = [
      pkgs.openssl
      pkgs.coreutils
      pkgs.openssh
      config.nix.package
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      UMask = "0077";
    };
    script = ''
      install -d -m 0700 ${secrets}
      cd ${secrets}
      [ -s jwt ] || openssl rand -base64 48 > jwt
      [ -s crypt ] || openssl rand -base64 48 > crypt
      [ -s project-homelab-key ] || ssh-keygen -q -t ed25519 -N "" -C gradient-homelab -f project-homelab-key
      if [ ! -s cache-key ]; then
        nix-store --generate-binary-cache-key ${domain}-homelab cache-key.full cache-key.pub
        cut -d: -f2- cache-key.full > cache-key   # Gradient wants the key without "name:"
        rm cache-key.full
      fi
      if [ ! -s ops-token.sha256 ]; then
        tok=$(openssl rand -hex 32)
        printf 'GRAD%s' "$tok" > ops-token.txt
        printf %s "$tok" | sha256sum | cut -d' ' -f1 > ops-token.sha256
      fi
      if [ ! -s laptops-token.sha256 ]; then
        tok=$(openssl rand -hex 32)
        printf 'GRAD%s' "$tok" > laptops-token.txt
        printf %s "$tok" | sha256sum | cut -d' ' -f1 > laptops-token.sha256
      fi
    '';
  };

  # Rendered on every boot from the agenix token, readable by root and the worker only.
  systemd.services.gradient-nix-access-tokens = {
    description = "Write Nix access-tokens for private GitHub flake inputs";
    wantedBy = [ "multi-user.target" ];
    before = [
      "gradient-worker.service"
      "nix-daemon.service"
    ];
    requiredBy = [ "gradient-worker.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      UMask = "0077";
    };
    script = ''
      printf 'access-tokens = github.com=%s\n' "$(cat ${config.age.secrets.github-token.path})" > ${accessTokens}.tmp
      chgrp gradient-worker ${accessTokens}.tmp
      chmod 0440 ${accessTokens}.tmp
      mv ${accessTokens}.tmp ${accessTokens}
    '';
  };

  networking.firewall.allowedTCPPorts = [ 80 ];
}
