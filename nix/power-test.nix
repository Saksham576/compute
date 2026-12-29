{ pkgs, module }:
pkgs.testers.runNixOSTest {
  name = "compute-power";
  nodes.machine = {
    imports = [ module ];
    services.compute.worker = {
      enable = true;
      returnToSleep = {
        enable = true;
        sleep = 5;
        poweroff = 10;
      };
    };
    systemd.services.compute-return.environment.COMPUTE_RETURN_POLL = "1";
    services.journald.settings.Journal.Storage = "persistent";
    users.users.alice = {
      isNormalUser = true;
      initialPassword = "alice";
    };
    # virtiofs cannot suspend, so the guest gets a store image instead.
    virtualisation.useNixStoreImage = true;
    virtualisation.sharedDirectories = pkgs.lib.mkForce { };
    # SeaBIOS boots afresh when QEMU wakes a guest from S3, but UEFI
    # resumes it. The test's root shell stops before each sleep and
    # returns after it.
    virtualisation.useEFIBoot = true;
    powerManagement.powerDownCommands = "systemctl --no-block stop backdoor.service";
    powerManagement.resumeCommands = "systemctl --no-block restart backdoor.service";
  };

  testScript = ''
    queue = "/var/lib/compute-queue"
    record = "/var/lib/compute-power/last"


    def booted():
        return int(machine.succeed("awk '/^btime/ {print $2}' /proc/stat"))


    def confirm(first, last):
        # What the scheduler sends once a worker it woke answers.
        machine.succeed(f"runuser -u compute-worker -- compute queue-woken {first} {last}")


    def said(text):
        machine.wait_until_succeeds(
            f"journalctl -b -u compute-return.service | grep -qF {text!r}", timeout=60
        )


    def alarm(seconds):
        machine.succeed(
            "echo 0 > /sys/class/rtc/rtc0/wakealarm",
            f"echo +{seconds} > /sys/class/rtc/rtc0/wakealarm",
        )


    def reconnect():
        # The backdoor stops before a sleep and starts again after it.
        machine.connected = False
        machine.connect()


    def suspended():
        return int(machine.succeed("cat /sys/power/suspend_stats/success"))


    def fields():
        return dict(f.split("=") for f in machine.succeed(f"cat {record}").split())


    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("compute-return.path")

    with subtest("a wake without a record of the earlier state changes nothing"):
        confirm(booted() - 10, booted())
        said("No record of the state this machine left")
        machine.wait_until_fails(f"test -e {queue}/woken", timeout=30)

    with subtest("a shutdown records whether the machine powers off"):
        machine.systemctl("restart compute-power-record.service")
        machine.fail(f"test -e {record}")
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        t.assertEqual("poweroff", fields()["operation"])

    with subtest("a wake long before the boot is not compute's"):
        confirm(booted() - 7200, booted() - 7000)
        said("not after compute's wake packets")
        machine.wait_until_fails(f"test -e {queue}/woken", timeout=30)

    with subtest("someone logging in keeps a woken machine up"):
        confirm(booted() - 30, booted())
        said("compute woke this machine from poweroff")
        machine.wait_until_tty_matches("1", "login: ")
        machine.send_chars("alice\n")
        machine.wait_until_tty_matches("1", "Password: ")
        machine.send_chars("alice\n")
        said("alice logged in, so this machine stays up")
        machine.wait_until_fails(f"test -e {queue}/woken", timeout=30)
        machine.succeed("pkill -KILL -u alice || true")
        machine.wait_until_fails("loginctl list-sessions --no-legend | grep -q alice", timeout=30)

    with subtest("compute powers off a machine it woke once its job ends and it cools down"):
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        job = machine.succeed(
            "runuser -u compute-worker -- compute worker submit --no-checkpoint -- sleep 15"
        ).strip()
        machine.wait_until_succeeds(f"test -e {queue}/{job}/started", timeout=30)
        confirm(booted() - 30, booted())
        said("Staying up: compute-")
        machine.wait_for_shutdown()
        # QEMU resets the guest to wake it from S3, which -no-reboot forbids.
        machine.start(allow_reboot=True)
        machine.wait_for_unit("multi-user.target")
        machine.succeed(f"grep -qx completed {queue}/{job}/result")
        journal = machine.succeed("journalctl -u compute-return.service")
        t.assertIn("Returning this machine with poweroff", journal)
        t.assertEqual("poweroff", fields()["operation"])

    with subtest("compute suspends a machine it woke from suspension"):
        before = suspended()
        alarm(10)
        machine.execute("systemctl suspend >&2 &", check_return=False)
        reconnect()
        t.assertEqual(before + 1, suspended())
        first = fields()
        t.assertEqual(("suspend", "suspend"), (first["operation"], first["phase"]))
        resumed = int(first["resumed"])
        alarm(40)
        confirm(resumed - 5, resumed)
        reconnect()
        t.assertEqual(before + 2, suspended())
        journal = machine.succeed("journalctl -b -u compute-return.service")
        t.assertIn("compute woke this machine from suspend", journal)
        t.assertIn("Returning this machine with suspend", journal)
        second = fields()
        t.assertGreater(int(second["left"]), resumed)
        t.assertGreater(int(second["resumed"]), int(second["left"]))

    with subtest("another user's blocking inhibitor holds the return until it ends"):
        resumed = int(fields()["resumed"])
        before = suspended()
        machine.succeed(
            "systemd-run --unit=hold systemd-inhibit --what=sleep --mode=block "
            "${pkgs.coreutils}/bin/sleep infinity"
        )
        machine.wait_until_succeeds("systemd-inhibit --list --no-legend | grep -q block")
        # Should the inhibitor fail to hold, the guest still wakes to fail the test.
        alarm(20)
        confirm(resumed - 5, resumed)
        said("perhaps inhibited")
        t.assertEqual(before, suspended())
        # The return tries again a minute after the refusal.
        alarm(90)
        machine.systemctl("stop hold.service")
        reconnect()
        t.assertEqual(before + 1, suspended())
        journal = machine.succeed("journalctl -b -u compute-return.service")
        latest = journal[journal.rfind("compute woke this machine from suspend") :]
        t.assertEqual(2, latest.count("Returning this machine with suspend"))
        t.assertEqual(1, latest.count("perhaps inhibited"))

    with subtest("a desktop session lets the machine return while idle, but not once used"):
        # A graphical session, whose idle and lock hints its desktop sets.
        machine.succeed(
            "systemd-run --unit=desk -p PAMName=login -p User=alice "
            "-E XDG_SESSION_TYPE=wayland -E XDG_SESSION_CLASS=user "
            "${pkgs.coreutils}/bin/sleep infinity"
        )
        # alice's service manager has a session of its own.
        machine.wait_until_succeeds("loginctl list-sessions --no-legend | grep -q 'alice.* user '")
        rows = [r.split() for r in machine.succeed("loginctl list-sessions --no-legend").splitlines()]
        session = next(r[0] for r in rows if "alice" in r and "user" in r)
        path = machine.succeed(
            "busctl call org.freedesktop.login1 /org/freedesktop/login1 "
            f"org.freedesktop.login1.Manager GetSession s {session}"
        ).split('"')[1]

        def hint(name, value):
            machine.succeed(
                f"busctl call org.freedesktop.login1 {path} "
                f"org.freedesktop.login1.Session Set{name}Hint b {value}"
            )

        before = suspended()
        alarm(10)
        machine.execute("systemctl suspend >&2 &", check_return=False)
        reconnect()
        resumed = int(fields()["resumed"])
        confirm(resumed - 5, resumed)
        said("Staying up: alice's session is neither idle nor locked")
        # Someone at the lock screen holds the return past its cooldown,
        # until they leave. The alarm wakes a guest that sleeps anyway.
        alarm(30)
        hint("Idle", "true")
        hint("Locked", "true")
        hint("Idle", "false")
        said("Staying up: alice is at the lock screen")
        machine.sleep(8)
        t.assertEqual(before + 1, suspended())
        alarm(30)
        hint("Idle", "true")
        reconnect()
        t.assertEqual(before + 2, suspended())

        # Unlocking after the wake is use, though a job kept it up anyway.
        resumed = int(fields()["resumed"])
        job = machine.succeed(
            "runuser -u compute-worker -- compute worker submit --no-checkpoint -- sleep 60"
        ).strip()
        machine.wait_until_succeeds(f"test -e {queue}/{job}/started", timeout=30)
        confirm(resumed - 5, resumed)
        said("Staying up: compute-")
        hint("Locked", "false")
        said("alice unlocked their session, so this machine stays up")
        machine.succeed(f"runuser -u compute-worker -- compute worker cancel {job}")
        machine.wait_until_succeeds(f"grep -qx cancelled {queue}/{job}/result", timeout=30)

        # So is any activity after the wake, as at an idle daemon's resume.
        alarm(10)
        machine.execute("systemctl suspend >&2 &", check_return=False)
        reconnect()
        resumed = int(fields()["resumed"])
        hint("Idle", "false")
        confirm(resumed - 5, resumed)
        said("alice became active, so this machine stays up")
        t.assertEqual(before + 3, suspended())
        machine.systemctl("stop desk.service")

    with subtest("a reboot comes back by itself, so a wake after one changes nothing"):
        machine.reboot()
        machine.wait_for_unit("multi-user.target")
        t.assertEqual("reboot", fields()["operation"])
        confirm(booted() - 30, booted())
        said("compute did not wake this machine from reboot")
  '';
}
