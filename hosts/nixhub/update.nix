# Nightly: bump nixos-config's flake.lock, let Gradient build every host of the bumped
# lock (`gradient build`, shows up as a build request in the UI), and push the lock to
# main only if all of them build. Gradient then builds main itself and the laptops'
# autoUpgrade substitutes everything from its cache (https://cache.gk.wtf).
#
# Private inputs: Gradient's fetcher can't authenticate github:/gitlab: tarballs, so
# this job fetches every input here (GitHub token) and GC-roots the sources of the
# current lock; Gradient's evaluator on this host takes them from the store.
# gitlab-me-up (git.adfinis.com) has no token here: it is not bumped, and a new lock of
# it must come with its source (nix copy --to ssh-ng://root@nixhub.int.gk.wtf <path>).
#
# Logs: journalctl -u nixos-config-update   Run now: systemctl start nixos-config-update
{
  config,
  inputs,
  pkgs,
  ...
}:
let
  repo = "gianklug/nixos-config";
  stateDir = "/var/lib/nixos-config-update";
  # Inputs not bumped here (no credentials on this host).
  frozenInputs = [ "gitlab-me-up" ];
  gradientCli = inputs.gradient.packages.${pkgs.stdenv.hostPlatform.system}.gradient-cli;
  prom = "/var/lib/node-exporter-textfile/nixos_config_update.prom";
in
{
  age.secrets.github-token = {
    # fine-grained token: nixos-config contents read/write, nix-flake-burpsuitepro read
    file = ./secrets/github-token.age;
    mode = "0400";
  };

  systemd.services.nixos-config-update = {
    description = "Bump nixos-config flake.lock, build all hosts on Gradient, push if green";
    after = [
      "network-online.target"
      "gradient-server.service"
    ];
    wants = [ "network-online.target" ];
    path = with pkgs; [
      config.nix.package
      git
      jq
      coreutils
      gradientCli
    ];
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "nixos-config-update";
      WorkingDirectory = stateDir;
      Nice = 10;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "6h";
    };
    script = ''
      set -euo pipefail
      started=$(date +%s)
      metric() { # name value help
        printf '# HELP %s %s\n# TYPE %s gauge\n%s %s\n' "$1" "$3" "$1" "$1" "$2"
      }
      write_metrics() { # success (1/0)
        [ "$1" = 1 ] && echo "$started" > ${stateDir}/last-success
        {
          metric nixos_config_update_last_run_timestamp_seconds "$started" "Start of the last nixos-config-update run."
          metric nixos_config_update_last_run_success "$1" "1 if the last run succeeded."
          metric nixos_config_update_last_success_timestamp_seconds "$(cat ${stateDir}/last-success 2>/dev/null || echo 0)" "Start of the last successful run."
        } > ${prom}.tmp && mv ${prom}.tmp ${prom}
      }
      trap 'write_metrics 0' ERR

      token=$(cat ${config.age.secrets.github-token.path})
      export NIX_CONFIG="access-tokens = github.com=$token"
      auth="Authorization: Basic $(printf 'x-access-token:%s' "$token" | base64 -w0)"
      gitauth() { git -c http.extraHeader="$auth" "$@"; }
      export GRADIENT_SERVER="http://127.0.0.1:${toString config.services.gradient.port}"
      GRADIENT_TOKEN=$(cat /var/lib/gradient-secrets/ops-token.txt)
      export GRADIENT_TOKEN

      if [ ! -d checkout/.git ]; then
        gitauth clone https://github.com/${repo} checkout
      fi
      cd checkout
      gitauth fetch origin main
      git checkout -B main origin/main
      git reset --hard origin/main
      git clean -fdx

      mapfile -t bump < <(jq -r --argjson frozen '${builtins.toJSON frozenInputs}' \
        '.nodes.root.inputs | keys[] | select(. as $i | $frozen | index($i) | not)' flake.lock)
      nix flake update "''${bump[@]}"

      # Keep every input source of this lock in the store for Gradient's evaluator.
      rm -rf ../gcroots && mkdir -p ../gcroots/inputs
      nix flake archive --json | jq -r '.. | objects | .path? // empty' | sort -u \
        | while read -r p; do
            nix-store --realise "$p" --add-root "../gcroots/inputs/''${p#/nix/store/}" >/dev/null
          done

      if git diff --quiet flake.lock; then
        echo "flake.lock unchanged"
      else
        git diff --stat flake.lock
        echo ">>> building every host on Gradient"
        # In the background (-b): a foreground build request is dropped when its client
        # disconnects, e.g. on a Gradient restart. `wait` survives those by retrying.
        ev=$(gradient --project homelab build -b 'nixosConfigurations.*.config.system.build.toplevel' \
          | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | tail -1)
        echo "build request: https://${config.services.gradient.domain}/project/homelab/log/$ev"
        result=""
        for attempt in $(seq 1 60); do
          if out=$(gradient evaluation wait "$ev" 2>&1); then result=Completed; break; fi
          result=$(printf '%s\n' "$out" | grep -oE '(Completed|Failed|Aborted)$' | tail -1 || true)
          [ -n "$result" ] && break
          echo "wait interrupted (attempt $attempt): $(printf '%s\n' "$out" | tail -1)"
          sleep 60
        done
        echo "build request: ''${result:-unknown}"
        if [ "$result" != Completed ]; then
          gradient evaluation summary "$ev" || true
          false
        fi
        git add flake.lock
        git -c user.name=nixhub -c user.email=nixhub@gk.wtf \
          commit -m "chore: update flake.lock (all hosts build on Gradient)"
        gitauth push origin main
      fi

      write_metrics 1
    '';
  };

  systemd.timers.nixos-config-update = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 02:00:00";
      Persistent = true;
      RandomizedDelaySec = "30min";
    };
  };
}
