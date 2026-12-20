# Gradient (github:wavelens/gradient): Nix CI with a web UI and a signed binary cache.
# It polls nixos-config and nixos-vms and builds every nixosConfiguration of each new
# commit on main (UI: per-host build status, durations, logs); update.nix verifies
# nightly flake.lock bumps through it before pushing. Laptops substitute from it via
# https://cache.gk.wtf (Caddy: basic auth -> /cache/homelab with the laptops token).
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

    # GET /metrics on 127.0.0.1:3000 only; the nginx vhost below forwards it to
    # Prometheus (observability) and adds the token, so Prometheus needs no secret.
    metrics.tokenFile = "${secrets}/metrics-token";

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
          # Private inputs (github:…burpsuitepro, gitlab:…gitlab-me-up) can't be fetched
          # by Gradient (its fetcher only has git credentials). The evaluator takes them
          # from this host's store instead: update.nix fetches them with the token and
          # GC-roots every input of the current lock.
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
        # Behind cache.nixos.org (40), like harmonia was: nixpkgs paths come from the CDN.
        priority = 50;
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
          {
            # llm-agents.nix (codex, claude-code, ...): compiling codex takes >6 GB.
            type = "external";
            display_name = "cache.numtide.com";
            url = "https://cache.numtide.com";
            public_key = "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=";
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

  services.postgresql.package = upstream.postgresql_19;

  systemd.services.gradient-bootstrap-secrets = {
    description = "Generate Gradient secrets on first boot";
    wantedBy = [ "multi-user.target" ];
    before = [
      "gradient-server.service"
      "nginx.service"
    ];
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
      [ -s metrics-token ] || openssl rand -hex 32 > metrics-token
      # nginx runs as user nginx, so its copy lives outside this root-only directory.
      install -d -m 0750 -g nginx /var/lib/gradient-metrics-nginx
      printf 'proxy_set_header Authorization "Bearer %s";\n' "$(cat metrics-token)" \
        > /var/lib/gradient-metrics-nginx/auth.conf
      chgrp nginx /var/lib/gradient-metrics-nginx/auth.conf
      chmod 0440 /var/lib/gradient-metrics-nginx/auth.conf
      rm -f metrics-auth.conf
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

  services.nginx.virtualHosts.gradient-metrics = {
    listen = [
      {
        addr = "0.0.0.0";
        port = 3001;
      }
    ];
    locations."= /metrics" = {
      proxyPass = "http://127.0.0.1:${toString config.services.gradient.port}";
      # Glob: nginx -t at build time runs without the generated file.
      extraConfig = ''
        allow 192.168.1.28; # observability (Prometheus)
        deny all;
        include /var/lib/gradient-metrics-nginx/auth*.conf;
      '';
    };
    locations."/".return = "404";
  };

  networking.firewall.allowedTCPPorts = [
    80
    3001 # Gradient metrics, nginx allows observability only
  ];
}
