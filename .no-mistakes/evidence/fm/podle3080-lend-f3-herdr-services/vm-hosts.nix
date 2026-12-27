{ declared ? false, port }:
let
  herdr = builtins.storePath /nix/store/n4fsjxkynb3r11yypfmz5hwnrhfqgrf2-herdr-0.8.2;
  key = "<throwaway ssh public key>";
  sys = import <nixpkgs/nixos> { configuration = { pkgs, lib, modulesPath, ... }: {
    imports = [ (modulesPath + "/virtualisation/qemu-vm.nix") ];
    virtualisation = { graphics = false; memorySize = 3072; cores = 4; diskSize = 4096;
      forwardPorts = [ { from = "host"; host.address = "127.0.0.1"; host.port = port; guest.port = 22; } ]; };
    # NixOS-WSL (the target host) links /bin/bash through wsl.extraBin.
    systemd.tmpfiles.rules = [ "L+ /bin/bash - - - - ${pkgs.bashInteractive}/bin/bash" ];
    networking.hostName = if declared then "fmdeclared" else "fmuser";
    services.openssh.enable = true;
    users.users.mate = { isNormalUser = true; openssh.authorizedKeys.keys = [ key ]; };
    users.users.root.openssh.authorizedKeys.keys = [ key ];
    environment.systemPackages = [ herdr pkgs.git pkgs.jq pkgs.nodejs pkgs.python3 pkgs.perl ];
    system.stateVersion = "26.05";
    security.sudo.extraRules = lib.mkIf declared [ { users = [ "mate" ]; commands =
      lib.concatMap (u: map (v: { command = "/run/current-system/sw/bin/systemctl ${v} ${u}"; options = [ "NOPASSWD" ]; }) [ "start" "restart" "stop" ])
        [ "firstmate-remote-job.service" "firstmate-herdr-fm-remote.service" ]; } ];
    # Declared twin: the worker is wantedBy multi-user (enabled); the Herdr unit is
    # pulled in by a target (linked) and wraps its program without exec.
    systemd.services = lib.mkIf declared {
      firstmate-remote-job = { wantedBy = [ "multi-user.target" ];
        unitConfig.ConditionPathExists = "!/var/lib/fm-not-lent";
        path = [ "/run/current-system/sw" ];
        environment.FM_ROOT_OVERRIDE = "~/firstmate";
        serviceConfig = { User = "mate"; ExecStart = "~/firstmate/bin/fm-remote-job-worker.sh";
          Restart = "on-failure"; RestartSec = 10; KillMode = "mixed"; }; };
      firstmate-herdr-fm-remote = { unitConfig.ConditionPathExists = "!/var/lib/fm-not-lent";
        path = [ "/run/current-system/sw" ];
        script = "/run/current-system/sw/bin/herdr server --session fm-remote";
        serviceConfig = { User = "mate"; Restart = "on-failure"; RestartSec = 10; }; };
    };
    systemd.targets = lib.mkIf declared { firstmate = { wantedBy = [ "multi-user.target" ];
      wants = [ "firstmate-herdr-fm-remote.service" ]; }; };
  }; };
in sys.config.system.build.vm
