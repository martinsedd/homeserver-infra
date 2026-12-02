{
  config,
  lib,
  pkgs,
  ...
}:
let
  gitlabDomain = "gitlab.thegalilai.com";
  registryDomain = "registry.thegalilai.com";
  # Outside statePath on purpose: /var/gitlab/state is 0750 gitlab:gitlab, so the
  # docker-registry user cannot traverse into it even with readable files.
  authDir = "/var/lib/gitlab-registry-auth";
in
{
  # Sealed with sops (defaultSopsFile in default.nix). Values still need to be added to
  # secrets/homeserver.yaml before the first activation.
  sops.secrets =
    lib.genAttrs
      [
        "gitlab/db-password"
        "gitlab/root-password"
        "gitlab/secret"
        "gitlab/otp"
        "gitlab/db"
        "gitlab/jws"
        "gitlab/active-record-primary-key"
        "gitlab/active-record-deterministic-key"
        "gitlab/active-record-salt"
      ]
      (_: {
        owner = "gitlab";
        group = "gitlab";
        mode = "0400";
      });

  services.gitlab = {
    enable = true;
    host = gitlabDomain;
    # The public port, used to build absolute URLs. 443 keeps them port-free;
    # nginx still listens on 8080 locally.
    port = 443;
    # TLS terminates at Cloudflare; the origin speaks HTTP on 8080. This flag only
    # affects generated URLs, and it must be true or the registry token-auth realm is
    # advertised as http:// and clients cannot reach it through the tunnel.
    https = true;

    initialRootEmail = "ed@thegalilai.com";
    initialRootPasswordFile = config.sops.secrets."gitlab/root-password".path;
    databasePasswordFile = config.sops.secrets."gitlab/db-password".path;

    secrets = {
      secretFile = config.sops.secrets."gitlab/secret".path;
      otpFile = config.sops.secrets."gitlab/otp".path;
      dbFile = config.sops.secrets."gitlab/db".path;
      jwsFile = config.sops.secrets."gitlab/jws".path;
      activeRecordPrimaryKeyFile = config.sops.secrets."gitlab/active-record-primary-key".path;
      activeRecordDeterministicKeyFile =
        config.sops.secrets."gitlab/active-record-deterministic-key".path;
      activeRecordSaltFile = config.sops.secrets."gitlab/active-record-salt".path;
    };

    # Sized for a 24 GB host that also runs LGTM, k3s and Ollama.
    puma = {
      workers = 2;
      threadsMin = 4;
      threadsMax = 8;
    };
    sidekiq.concurrency = 5;

    registry = {
      enable = true;
      externalAddress = registryDomain;
      externalPort = 443;
      port = 5050;
      defaultForProjects = true;
      certFile = "${authDir}/auth.crt";
      keyFile = "${authDir}/auth.key";
    };

    # The module derives external_url from host/https/port, which would yield plain
    # http URLs behind the tunnel. Clients must see https, so the public URLs are set
    # explicitly while nginx keeps listening on unencrypted 8080.
    extraConfig = {
      external_url = "https://${gitlabDomain}";
      registry_external_url = "https://${registryDomain}";
      gitlab_rails = {
        time_zone = "UTC";
        # There is no `git` user on this host; the module runs everything as gitlab,
        # so clone URLs must name that user or every SSH remote fails to authenticate.
        gitlab_shell_ssh_user = "gitlab";
      };
    };

    extraDatabaseConfig = {
      shared_buffers = "512MB";
    };
  };

  # base.nix only opens 22. cloudflared runs in k3s and reaches the host over the LAN
  # address, so both ports must be accepted locally as well as from the workstation.
  networking.firewall.allowedTCPPorts = [ 8080 5050 ];

  # The registry binds this address (services.gitlab.registry.host is not the listener);
  # 127.0.0.1 would be unreachable from cloudflared in k3s.
  services.dockerRegistry.listenAddress = "0.0.0.0";

  # The module front-ends nothing itself: workhorse listens on a unix socket and expects
  # an external web server. nginx terminates TCP 8080, which the Cloudflare tunnel targets.
  services.nginx = {
    enable = true;
    recommendedProxySettings = true;
    recommendedOptimisation = true;
    recommendedTlsSettings = false;

    virtualHosts.${gitlabDomain} = {
      listen = [
        {
          addr = "0.0.0.0";
          port = 8080;
        }
      ];
      # GitLab accepts uploads of arbitrary size; the app enforces its own cap matrix.
      extraConfig = ''
        client_max_body_size 0;
        proxy_read_timeout 3600;
      '';
      locations."/" = {
        proxyPass = "http://unix:/run/gitlab/gitlab-workhorse.socket:";
        # Our nginx speaks plain HTTP to the origin, but clients arrive over HTTPS via
        # the tunnel. Without this override GitLab sees http and redirects in a loop.
        extraConfig = ''
          proxy_set_header X-Forwarded-Proto https;
          proxy_set_header X-Forwarded-Ssl on;
        '';
      };
    };
  };

  # GitLab and its registry share a self-signed certificate for the internal token-auth
  # handshake. Generated at activation rather than committed or stored in sops: it never
  # leaves the host and both ends read it from the same directory.
  systemd.services.gitlab-registry-auth-cert = {
    description = "Generate the internal GitLab registry token-auth certificate";
    wantedBy = [ "gitlab.service" ];
    before = [ "gitlab.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${pkgs.coreutils}/bin/install -d -m 0755 ${authDir}
      if [ ! -s ${authDir}/auth.crt ]; then
        ${pkgs.openssl}/bin/openssl req -newkey rsa:2048 -nodes \
          -keyout ${authDir}/auth.key -x509 -days 3650 \
          -subj "/CN=gitlab-registry" -out ${authDir}/auth.crt
      fi
      # Owned by root and readable by the Rails app and the registry, which run as
      # different users. The pair is self-signed, generated locally, and never leaves
      # the host; it only signs token-auth requests between them.
      ${pkgs.coreutils}/bin/chmod 0644 ${authDir}/auth.crt ${authDir}/auth.key
    '';
  };
}
