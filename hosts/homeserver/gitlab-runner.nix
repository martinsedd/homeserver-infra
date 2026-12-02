{ config, ... }:
{
  # Runner authentication token, created in GitLab under Settings -> CI/CD -> Runners.
  #
  # The runner service uses systemd's DynamicUser, so there is no static gitlab-runner
  # account to own this file. It must be readable by whatever transient UID systemd
  # allocates, which means world-readable on a single-tenant host. The token registers
  # one runner against one private project.
  sops.secrets."gitlab-runner/token" = {
    owner = "root";
    group = "root";
    mode = "0444";
  };

  # The docker executor needs a daemon on the host; k3s runs its own containerd.
  virtualisation.docker.enable = true;

  services.gitlab-runner = {
    enable = true;
    # One job at a time: each one starts a Dagger engine beside GitLab, LGTM and k3s.
    settings.concurrent = 1;

    services.galilai = {
      authenticationTokenConfigFile = config.sops.secrets."gitlab-runner/token".path;
      description = "galilai";
      executor = "docker";
      dockerImage = "docker:27.5.1-cli";
      # Dagger starts its own containers, so the job needs the daemon's socket and
      # privileged mode. The repository is private and this runner is not shared.
      dockerPrivileged = true;
      dockerVolumes = [ "/var/run/docker.sock:/var/run/docker.sock" ];
      # Tags and timeout live on the runner in GitLab: with an authentication token the
      # module cannot set them, and setting them here would be silently ignored.
      limit = 1;
      environmentVariables = {
        DAGGER_NO_NAG = "1";
      };
    };
  };
}
