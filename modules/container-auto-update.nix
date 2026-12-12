{ config, lib, pkgs, ... }:

let
  cfg = config.services.container-auto-update;
  dockerBin = "${config.virtualisation.docker.package}/bin/docker";
  curlBin = "${pkgs.curl}/bin/curl";
  systemctlBin = "${pkgs.systemd}/bin/systemctl";

  containerSubmodule = lib.types.submodule {
    options = {
      name = lib.mkOption {
        type = lib.types.str;
        description = "Container name matching virtualisation.oci-containers.containers.<name>.";
      };

      healthCheckUrl = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional local HTTP/HTTPS URL probed after restarting the container.";
      };

      healthCheckRequire2xx = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Require a 2xx HTTP status when probing healthCheckUrl (set false if any HTTP response proves readiness).";
      };

      healthTimeout = lib.mkOption {
        type = lib.types.ints.positive;
        default = 60;
        description = "Maximum seconds to wait for container running state and healthCheckUrl after restart.";
      };
    };
  };

  preCheckBlock = lib.concatMapStringsSep "\n" (url: ''
    if ! "${curlBin}" -sfk --max-time 10 -o /dev/null ${lib.escapeShellArg url}; then
      echo "ERROR: Pre-update health check failed for ${url}; aborting container updates." >&2
      exit 1
    fi
    echo "Pre-update check passed: ${url}"
  '') cfg.preCheckUrls;

  updateCalls = lib.concatMapStringsSep "\n" (c:
    let
      image = config.virtualisation.oci-containers.containers.${c.name}.image;
      healthUrl = if c.healthCheckUrl == null then "" else c.healthCheckUrl;
      require2xx = lib.boolToString c.healthCheckRequire2xx;
    in ''
      update_container \
        ${lib.escapeShellArg c.name} \
        ${lib.escapeShellArg image} \
        ${lib.escapeShellArg healthUrl} \
        ${lib.escapeShellArg require2xx} \
        ${toString c.healthTimeout}
    ''
  ) cfg.containers;

  updateScript = pkgs.writeShellScript "container-auto-update" ''
    set -u
    export PATH="${lib.makeBinPath [ pkgs.coreutils ]}:$PATH"

    DOCKER="${dockerBin}"
    CURL="${curlBin}"
    SYSTEMCTL="${systemctlBin}"

    ${preCheckBlock}

    OVERALL_RC=0
    OLD_IMAGES_TO_CLEAN=()

    probe_container() {
      local name="$1"
      local health_url="$2"
      local require_2xx="$3"

      local running
      running=$("$DOCKER" inspect --format '{{.State.Running}}' "$name" 2>/dev/null || true)
      if [ "$running" != "true" ]; then
        return 1
      fi

      if [ -n "$health_url" ]; then
        local curl_flags="-sk"
        if [ "$require_2xx" = "true" ]; then
          curl_flags="-sfk"
        fi
        if ! "$CURL" "$curl_flags" --max-time 5 -o /dev/null "$health_url"; then
          return 1
        fi
      fi

      return 0
    }

    update_container() {
      local name="$1"
      local image="$2"
      local health_url="$3"
      local require_2xx="$4"
      local timeout="$5"

      echo "=== Checking $name ($image) ==="
      local running_id
      running_id=$("$DOCKER" inspect --format '{{.Image}}' "$name" 2>/dev/null || true)

      if ! "$DOCKER" pull "$image"; then
        echo "ERROR: Failed to pull $image for $name." >&2
        OVERALL_RC=1
        return 0
      fi

      local pulled_id
      pulled_id=$("$DOCKER" image inspect --format '{{.Id}}' "$image" 2>/dev/null || true)
      if [ -z "$pulled_id" ]; then
        echo "ERROR: Could not resolve pulled image ID for $image." >&2
        OVERALL_RC=1
        return 0
      fi

      if [ -n "$running_id" ] && [ "$running_id" = "$pulled_id" ]; then
        echo "$name is already up to date ($pulled_id)."
        return 0
      fi

      local rollback_tag="rollback/''${name}:prev"
      local has_rollback=false
      if [ -n "$running_id" ]; then
        if "$DOCKER" tag "$running_id" "$rollback_tag"; then
          has_rollback=true
        else
          echo "WARNING: Could not tag previous image $running_id for rollback." >&2
        fi
      fi

      echo "Restarting docker-''${name}.service with new image $pulled_id..."
      local restart_ok=true
      if ! "$SYSTEMCTL" restart "docker-''${name}.service"; then
        restart_ok=false
      fi

      local healthy=false
      if [ "$restart_ok" = "true" ]; then
        local deadline
        deadline=$(($(date +%s) + timeout))
        while [ "$(date +%s)" -le "$deadline" ]; do
          if probe_container "$name" "$health_url" "$require_2xx"; then
            # Confirm container does not crash immediately after initial readiness
            sleep 3
            if probe_container "$name" "$health_url" "$require_2xx"; then
              healthy=true
              break
            fi
          fi
          sleep 2
        done
      fi

      if [ "$healthy" = "true" ]; then
        echo "$name updated successfully: ''${running_id:-none} -> $pulled_id"
        if [ "$has_rollback" = "true" ]; then
          "$DOCKER" rmi "$rollback_tag" >/dev/null 2>&1 || true
          OLD_IMAGES_TO_CLEAN+=("$running_id")
        fi
      else
        echo "ERROR: $name failed health verification after update!" >&2
        if [ "$has_rollback" = "true" ]; then
          echo "Rolling back $name ($image) to $running_id..." >&2
          if "$DOCKER" tag "$rollback_tag" "$image"; then
            "$SYSTEMCTL" restart "docker-''${name}.service" || true
          fi
          "$DOCKER" rmi "$rollback_tag" >/dev/null 2>&1 || true
        fi
        OVERALL_RC=1
      fi
    }

    ${updateCalls}

    # Remove superseded image IDs only after all containers on this host have updated
    if [ "''${#OLD_IMAGES_TO_CLEAN[@]}" -gt 0 ]; then
      for old_id in $(printf '%s\n' "''${OLD_IMAGES_TO_CLEAN[@]}" | sort -u); do
        echo "Removing superseded image $old_id..."
        "$DOCKER" rmi "$old_id" >/dev/null 2>&1 || echo "Note: $old_id still referenced; skipped removal."
      done
    fi

    exit "$OVERALL_RC"
  '';
in
{
  options.services.container-auto-update = {
    enable = lib.mkEnableOption "Weekly automated Docker container image updates with health-check rollback";

    onCalendar = lib.mkOption {
      type = lib.types.str;
      default = "Sun *-*-* 04:00:00";
      description = "Systemd OnCalendar schedule for checking and applying container updates.";
    };

    preCheckUrls = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "URLs that must return HTTP 2xx before any container update runs on this host.";
    };

    containers = lib.mkOption {
      type = lib.types.listOf containerSubmodule;
      default = [ ];
      description = "Ordered list of oci-containers managed on this host to keep updated.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = map (c: {
      assertion = builtins.hasAttr c.name config.virtualisation.oci-containers.containers;
      message = "services.container-auto-update: container '${c.name}' is not defined in virtualisation.oci-containers.containers.";
    }) cfg.containers;

    systemd.services.container-auto-update = {
      description = "Weekly Docker container image updater with health-check rollback";
      after = [ "network-online.target" ]
        ++ lib.optional config.virtualisation.docker.enable "docker.service"
        ++ lib.optional config.boot.isContainer "systemd-tmpfiles-setup.service";
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${updateScript}";
        Nice = 19;
        IOSchedulingClass = "idle";
        IOSchedulingPriority = 7;
      };
    };

    systemd.timers.container-auto-update = {
      description = "Weekly schedule for Docker container security updates";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.onCalendar;
        Persistent = true;
      };
    };
  };
}
